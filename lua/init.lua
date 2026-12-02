local magpie = require("magpie")
local storage = host.storage
local inFlight = {}
local connection = { state = "unchecked" }
local connectionSettings
local windowSeconds = 5 * 60 * 60
local minuteSeconds = 60
local onceScheduleReady
local localMinuteFormat = "%Y-%m-%dT%H:%M"

local function json(status, data)
  return {
    status = status,
    headers = { ["content-type"] = "application/json; charset=utf-8", ["cache-control"] = "no-store" },
    body = host.json.encode(data),
  }
end

local function at(time)
  return os.date("!%Y-%m-%dT%H:%M:%SZ", time)
end

local function localTime(time)
  if time then return os.date("%Y-%m-%d %H:%M:%S", math.floor(time)) end
end

local function taskById(id)
  return storage.query("SELECT * FROM tasks WHERE id = ?", { id })[1]
end

local function scheduleName(id)
  return "task-" .. tostring(id)
end

local function findAccount(accounts, pin)
  for _, account in ipairs(accounts) do
    if account.pin == pin then return account end
  end
end

local function run(task, trigger)
  local manual = trigger == "manual"
  local started = os.time()
  local slot = started - started % minuteSeconds
  if task.type == "once" and task.planned_at ~= slot then return end
  local overlap = inFlight[task.pin] ~= nil or storage.query([[
    SELECT id FROM runs WHERE pin = ? AND started >= ? AND started < ? AND state != 'overlap' LIMIT 1
  ]], { task.pin, slot, slot + minuteSeconds })[1] ~= nil
  if overlap and manual then return nil, "此账号已有执行中的任务，或本分钟已触发" end
  local state = overlap and "overlap" or "checking"
  -- Claim a one-time task on disk before making a gateway request, including overlap skips.
  local inserted = storage.exec([[
    INSERT INTO runs(task_id, name, pin, account_label, started, state, detail, trigger_source)
    SELECT ?, ?, ?, ?, ?, ?, ?, ?
    WHERE ? = 'weekly' OR NOT EXISTS (SELECT 1 FROM runs WHERE task_id = ?)
  ]], { task.id, task.name, task.pin, task.account_label, started, state,
    overlap and "此账号已有同一时段的任务" or "正在检查账号窗口", trigger, task.type, task.id })
  if inserted == 0 or overlap then return end
  local id = storage.query("SELECT id FROM runs ORDER BY id DESC LIMIT 1")[1].id
  inFlight[task.pin] = id
  local function finish(status, detail, reset, actual, http)
    inFlight[task.pin] = nil
    storage.exec([[
      UPDATE runs SET state = ?, detail = ?, reset = COALESCE(NULLIF(?, ''), reset),
        actual = ?, http = ?, finished = ? WHERE id = ?
    ]], { status, detail, reset or "", actual or "", http or 0, os.time(), id })
    return id
  end
  local settings, configError = magpie.settings()
  if not settings then return finish("failed", configError) end

  magpie.accounts(settings, function(accounts, accountError)
    if not accounts then return finish("failed", accountError) end
    local account = findAccount(accounts, task.pin)
    if not account then return finish("failed", "目标 Codex 账号已下线或不可用") end

    magpie.readWindow(settings, account, nil, function(before, readError)
      if not before then return finish("failed", readError) end
      if before.state == "active" then
        return finish("skipped", "5 小时窗口仍在运行", before.reset)
      end

      local current = taskById(task.id)
      local currentSettings = magpie.settings()
      if not current or (not manual and current.enabled ~= 1) or current.revision ~= task.revision
        or not currentSettings or currentSettings.url ~= settings.url or currentSettings.key ~= settings.key then
        return finish("cancelled", "任务或网关配置已变更")
      end

      local sentAt = os.time()
      if not manual and (sentAt < slot or sentAt >= slot + minuteSeconds) then
        return finish("cancelled", "检查超出本次计划分钟")
      end
      local session = string.format("ext-magpie-window-scheduler-%d-%d", started, id)
      storage.exec("UPDATE runs SET state = 'sending', detail = ?, session = ? WHERE id = ?",
        { "正在向锁定账号发送", session, id })
      magpie.send(settings, account, session, function(answer, sendError, http, cause)
        if not answer then
          local uncertain = cause == "timeout" or cause == "transport" or cause == "response"
            or (cause == "http" and http and (http == 408 or http >= 500))
          return finish(uncertain and "uncertain" or "failed", sendError, nil, nil, http)
        end
        local usage = magpie.tokenUsage(answer)
        if usage then
          storage.exec("UPDATE runs SET token_usage = ? WHERE id = ?", { host.json.encode(usage), id })
        end
        local firstChoice = type(answer.choices) == "table" and answer.choices[1]
        if type(firstChoice) ~= "table" or type(firstChoice.message) ~= "table" then
          return finish("uncertain", "网关返回成功状态，但回复格式异常", nil, nil, http)
        end

        -- A successful pinned response can only have been served by this account.
        storage.exec("UPDATE runs SET state = 'verifying', detail = ?, actual = ?, http = ? WHERE id = ?",
          { "对话已发送，正在检查新窗口", account.label, http, id })
        magpie.readWindow(settings, account, sentAt, function(after, errorText)
          if not after then return finish("pending", errorText, nil, account.label, http) end
          if after.state == "active" and after.readAt >= sentAt then
            return finish("confirmed", "调用后观察到 5 小时额度开始消耗", after.reset, account.label, http)
          end
          return finish("pending", "额度读数尚未确认本次调用开启了新窗口", after.reset, account.label, http)
        end)
      end)
    end)
  end)
  return id
end

local function register(task)
  local key = scheduleName(task.id)
  if task.enabled ~= 1 then
    host.schedule.unregister(key)
    return true
  end
  return host.schedule.register(key, task.cron, function()
    local current = taskById(task.id)
    if current and current.enabled == 1 and current.revision == task.revision then run(current, "scheduled") end
  end)
end

local function markMissed(cutoff)
  storage.exec([[
    UPDATE tasks SET once_state = 'missed', enabled = 0
    WHERE type = 'once' AND enabled = 1 AND planned_at <= ?
      AND NOT EXISTS (SELECT 1 FROM runs WHERE task_id = tasks.id)
  ]], { cutoff })
end

local function tickOnce()
  local now = os.time()
  local slot = now - now % minuteSeconds
  for _, task in ipairs(storage.query([[
    SELECT * FROM tasks WHERE type = 'once' AND enabled = 1 AND planned_at = ?
      AND NOT EXISTS (SELECT 1 FROM runs WHERE task_id = tasks.id)
    ORDER BY id
  ]], { slot })) do
    run(task, "scheduled")
  end
  markMissed(os.time() - minuteSeconds)
end

local function migrate(tableName, definitions)
  local columns = {}
  for _, column in ipairs(storage.query("PRAGMA table_info(" .. tableName .. ")")) do
    columns[column.name] = true
  end
  for name, definition in pairs(definitions) do
    if not columns[name] then
      storage.exec("ALTER TABLE " .. tableName .. " ADD COLUMN " .. name .. " " .. definition)
    end
  end
end

host.app.on("start", function()
  local started = os.time()
  storage.exec([[
    CREATE TABLE IF NOT EXISTS tasks (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      name TEXT NOT NULL,
      pin TEXT NOT NULL,
      account_label TEXT NOT NULL,
      clock TEXT NOT NULL,
      days TEXT NOT NULL,
      cron TEXT NOT NULL,
      enabled INTEGER NOT NULL,
      revision INTEGER NOT NULL DEFAULT 1,
      type TEXT NOT NULL DEFAULT 'weekly',
      planned_at INTEGER,
      planned_local TEXT,
      once_state TEXT
    )
  ]])
  storage.exec([[
    CREATE TABLE IF NOT EXISTS runs (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      task_id INTEGER NOT NULL,
      name TEXT NOT NULL,
      pin TEXT NOT NULL,
      account_label TEXT NOT NULL,
      started INTEGER NOT NULL,
      finished INTEGER,
      state TEXT NOT NULL,
      detail TEXT NOT NULL,
      reset TEXT,
      actual TEXT,
      http INTEGER,
      session TEXT,
      trigger_source TEXT NOT NULL DEFAULT 'scheduled',
      token_usage TEXT
    )
  ]])
  migrate("tasks", {
    type = "TEXT NOT NULL DEFAULT 'weekly'", planned_at = "INTEGER", planned_local = "TEXT", once_state = "TEXT",
  })
  migrate("runs", { trigger_source = "TEXT NOT NULL DEFAULT 'scheduled'", token_usage = "TEXT" })
  storage.exec("CREATE INDEX IF NOT EXISTS runs_pin_started ON runs(pin, started)")
  storage.exec("CREATE INDEX IF NOT EXISTS runs_task_id ON runs(task_id)")
  storage.exec("CREATE INDEX IF NOT EXISTS tasks_once_planned ON tasks(planned_at) WHERE type = 'once' AND enabled = 1")
  storage.exec([[
    UPDATE runs SET state = CASE state WHEN 'verifying' THEN 'pending'
      WHEN 'sending' THEN 'uncertain' ELSE 'cancelled' END,
      detail = '宿主停止，执行已中断', finished = ?
    WHERE state IN ('checking', 'sending', 'verifying')
  ]], { started })
  markMissed(started)
  local err
  onceScheduleReady, err = host.schedule.register("once-per-minute", "* * * * *", tickOnce)
  if not onceScheduleReady then print("无法恢复一次性任务: " .. tostring(err)) end
  for _, task in ipairs(storage.query("SELECT * FROM tasks WHERE type = 'weekly' AND enabled = 1 ORDER BY id")) do
    local ok, err = register(task)
    if not ok then print("无法恢复任务 " .. task.id .. ": " .. tostring(err)) end
  end
end)

local function updateConnection()
  local settings, err = magpie.settings()
  if not settings then
    connection = { state = "error", detail = err }
    connectionSettings = nil
    return
  end
  local previousAccounts
  if connectionSettings and settings.url == connectionSettings.url and settings.key == connectionSettings.key
    and connection.state == "ready" then
    previousAccounts = connection.accounts
  end
  connectionSettings = settings
  connection = { state = "checking", url = settings.url, accounts = previousAccounts }
  magpie.accounts(settings, function(accounts, accountError)
    if not accounts then
      connection = { state = "error", url = settings.url, detail = accountError }
      return
    end
    magpie.quotas(settings, function(quotas, quotaError)
      for _, account in ipairs(accounts) do
        account.windows = {}
        for _, period in ipairs({ "5 hours", "7 days" }) do
          local reading, readError
          if quotas then reading, readError = magpie.window(quotas, account, os.time(), period) end
          if reading then
            account.windows[period] = {
              state = reading.state,
              remaining = 100 - reading.used,
              resetLocal = localTime(magpie.timestamp(reading.reset)),
            }
          else
            account.windows[period] = { error = readError or quotaError }
          end
        end
      end
      local checked = quotas and os.time() or nil
      connection = {
        state = quotas and "ready" or "error",
        url = settings.url,
        detail = quotaError,
        checkedAt = checked and at(checked),
        checkedLocal = checked and localTime(checked),
        accounts = accounts,
      }
    end)
  end)
end

host.app.route("GET", "/connection", function()
  return json(200, connection)
end)

host.app.route("POST", "/connection", function(request)
  if request.headers["content-type"] ~= "application/json" then
    return json(415, { error = "请使用 JSON 请求" })
  end
  if connection.state ~= "checking" then updateConnection() end
  return json(200, connection)
end)

local function runView(entry)
  entry.start_local = localTime(entry.started)
  if entry.reset then
    local resets = magpie.timestamp(entry.reset)
    if resets then
      entry.reset_local = localTime(resets)
      local windowStart = resets - windowSeconds
      if entry.state == "confirmed" and entry.finished
        and windowStart >= entry.started - 5 and windowStart <= entry.finished + 5 then
        entry.window_start = localTime(windowStart)
      end
    end
  end
  if entry.token_usage then entry.tokens = host.json.decode(entry.token_usage) end
  entry.token_usage = nil
  return entry
end

host.app.route("GET", "/overview", function()
  local now = os.time()
  local tasks = storage.query([[
    SELECT tasks.*, runs.state AS last_state, runs.started AS last_started FROM tasks
    LEFT JOIN runs ON runs.id = (SELECT id FROM runs WHERE task_id = tasks.id ORDER BY id DESC LIMIT 1)
    ORDER BY tasks.type DESC, CASE WHEN tasks.type = 'weekly' THEN clock END, planned_at, tasks.id
  ]])
  local offset = os.date("%z", now)
  for _, task in ipairs(tasks) do
    task.enabled = task.enabled == 1
    if task.type == "once" then
      local state = task.last_state
      local running = state == "checking" or state == "sending" or state == "verifying"
      task.status = task.once_state or (running and "running" or (state and "finished" or "waiting"))
      task.enabled = task.status == "waiting" or task.status == "running"
    else
      task.next_at = host.schedule.next(scheduleName(task.id))
      task.next_local = localTime(magpie.timestamp(task.next_at))
    end
    task.cron, task.revision, task.once_state = nil, nil, nil
  end
  local runs = storage.query("SELECT * FROM runs ORDER BY id DESC LIMIT 100")
  for _, entry in ipairs(runs) do runView(entry) end
  local settings, configError = magpie.settings()
  return json(200, {
    tasks = tasks, runs = runs,
    timezone = os.getenv("TZ") or os.date("%Z", now),
    offset = offset:sub(1, 3) .. ":" .. offset:sub(4, 5),
    min_planned_local = os.date(localMinuteFormat, now - now % minuteSeconds + minuteSeconds),
    configurationError = configError,
    gateway = settings and settings.url,
    model = magpie.model, effort = magpie.effort,
  })
end)

local function weeklyInput(data)
  local hour, minute
  if type(data.clock) == "string" then hour, minute = data.clock:match("^(%d%d):(%d%d)$") end
  if not hour or tonumber(hour) > 23 or tonumber(minute) > 59 then return nil, "请选择有效的执行时间" end
  if type(data.enabled) ~= "boolean" then return nil, "启用状态无效" end
  if type(data.days) ~= "table" or #data.days == 0 then return nil, "请至少选择一天" end
  local seen, days = {}, {}
  for _, day in ipairs(data.days) do
    if type(day) ~= "number" or day % 1 ~= 0 or day < 0 or day > 6 then return nil, "星期无效" end
    seen[day] = true
  end
  for day = 0, 6 do if seen[day] then days[#days + 1] = day end end
  local week = #days == 7 and "*" or table.concat(days, ",")
  local cron = string.format("%d %d * * %s", tonumber(minute), tonumber(hour), week)
  local valid = host.schedule.validate(cron)
  if not valid then return nil, "计划时间无效" end
  return { clock = data.clock, days = table.concat(days, ","), cron = cron, enabled = data.enabled and 1 or 0 }
end

local function onceInput(value)
  if type(value) ~= "string" or not value:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d$") then
    return nil, "请选择有效的宿主日期和时间"
  end
  local civil = magpie.timestamp(value .. ":00Z")
  if not civil or value:sub(1, 4) == "0000" or os.date("!" .. localMinuteFormat, civil) ~= value then
    return nil, "请选择有效的宿主日期和时间"
  end

  -- Try the offsets on both sides of a possible clock change and round-trip each candidate.
  local planned
  for _, delta in ipairs({ -86400, 0, 86400 }) do
    local sign, hour, minute = os.date("%z", civil + delta):match("^([+-])(%d%d)(%d%d)$")
    local offset = (tonumber(hour) * 60 + tonumber(minute)) * minuteSeconds * (sign == "-" and -1 or 1)
    local candidate = civil - offset
    if os.date(localMinuteFormat, candidate) == value then
      if planned and planned ~= candidate then return nil, "该宿主时间在时钟切换时重复，请选择其他时间" end
      planned = candidate
    end
  end
  if not planned then return nil, "该宿主时间在时钟切换时不存在，请选择其他时间" end
  if planned <= os.time() then return nil, "执行时间最早为宿主时间的下一分钟" end
  return { clock = value:sub(12), days = "", cron = "", enabled = 1, planned_at = planned, planned_local = value }
end

local function taskInput(data, previous, kind)
  local name = type(data.name) == "string" and data.name:match("^%s*(.-)%s*$") or ""
  if name == "" or #name > 240 or name:find("%c") then return nil, "请输入 1–80 字的任务名称" end
  local task, err
  if kind == "once" then task, err = onceInput(data.planned_local) else task, err = weeklyInput(data) end
  if not task then return nil, err end

  local account
  if connection.accounts and (connection.state == "ready" or connection.state == "checking") then
    local settings = magpie.settings()
    if settings and connectionSettings and settings.url == connectionSettings.url
      and settings.key == connectionSettings.key then
      account = findAccount(connection.accounts, data.pin)
    end
  end
  local sameAccount = previous and previous.pin == data.pin
  if not account and (not sameAccount or (task.enabled == 1 and previous.enabled ~= 1)) then
    return nil, "请先检查连接并选择可用的 Codex 账号"
  end
  task.name = name
  task.pin = account and account.pin or previous.pin
  task.label = account and account.label or previous.account_label
  return task
end

local function idFromQuery(request)
  local raw = request.query.id
  if type(raw) == "string" and raw:match("^%d+$") then return tonumber(raw) end
end

host.app.route("POST", "/runs", function(request)
  if request.headers["content-type"] ~= "application/json" then
    return json(415, { error = "请使用 JSON 请求" })
  end
  local id = idFromQuery(request)
  local task = id and taskById(id)
  if not task then return json(404, { error = "找不到该任务" }) end
  if task.type == "once" then return json(409, { error = "一次性任务只在计划时间触发" }) end
  local runId, detail = run(task, "manual")
  if not runId then return json(409, { error = detail }) end
  return json(202, { id = runId })
end)

host.app.route("GET", "/runs", function(request)
  local id = idFromQuery(request)
  local entry = id and storage.query("SELECT * FROM runs WHERE id = ?", { id })[1]
  if not entry then return json(404, { error = "找不到该运行记录" }) end
  return json(200, runView(entry))
end)

host.app.route("POST", "/tasks", function(request)
  if request.headers["content-type"] ~= "application/json" then
    return json(415, { error = "请使用 JSON 请求" })
  end
  local ok, data = pcall(host.json.decode, request.body)
  if not ok or type(data) ~= "table" then return json(400, { error = "任务格式无效" }) end
  local id = idFromQuery(request)
  local previous = id and taskById(id)
  if request.query.id and not previous then return json(404, { error = "找不到该任务" }) end
  local kind = data.type
  if kind == nil then kind = "weekly" end
  if kind ~= "weekly" and kind ~= "once" then return json(400, { error = "任务类型无效" }) end
  if previous and previous.type ~= kind then return json(409, { error = "任务类型创建后无法更改" }) end

  if kind == "once" and previous then
    markMissed(os.time() - minuteSeconds)
    if taskById(id).enabled ~= 1 or storage.query("SELECT id FROM runs WHERE task_id = ? LIMIT 1", { id })[1] then
      return json(409, { error = "只有待执行的一次性任务可以改期或取消" })
    end
    if data.action == "cancel" then
      storage.exec("UPDATE tasks SET enabled = 0, once_state = 'cancelled' WHERE id = ?", { id })
      return json(200, { id = id })
    end
  end
  if data.action ~= nil then return json(400, { error = "任务操作无效" }) end
  if kind == "once" and not onceScheduleReady then
    return json(503, { error = "宿主未能注册一次性任务调度" })
  end

  local task, err = taskInput(data, previous, kind)
  if not task then return json(400, { error = err }) end
  if kind == "once" then
    if previous then
      storage.exec([[
        UPDATE tasks SET name = ?, pin = ?, account_label = ?, clock = ?, planned_at = ?, planned_local = ?,
          revision = revision + 1 WHERE id = ?
      ]], { task.name, task.pin, task.label, task.clock, task.planned_at, task.planned_local, id })
    else
      storage.exec([[
        INSERT INTO tasks(name, pin, account_label, clock, days, cron, enabled, type, planned_at, planned_local)
        VALUES (?, ?, ?, ?, '', '', 1, 'once', ?, ?)
      ]], { task.name, task.pin, task.label, task.clock, task.planned_at, task.planned_local })
      id = storage.query("SELECT id FROM tasks ORDER BY id DESC LIMIT 1")[1].id
    end
    return json(previous and 200 or 201, { id = id })
  end

  local args = { task.name, task.pin, task.label, task.clock, task.days, task.cron, task.enabled }
  if id then
    args[#args + 1] = id
    storage.exec([[
      UPDATE tasks SET name = ?, pin = ?, account_label = ?, clock = ?, days = ?, cron = ?,
        enabled = ?, revision = revision + 1 WHERE id = ?
    ]], args)
  else
    storage.exec([[
      INSERT INTO tasks(name, pin, account_label, clock, days, cron, enabled) VALUES (?, ?, ?, ?, ?, ?, ?)
    ]], args)
    id = storage.query("SELECT id FROM tasks ORDER BY id DESC LIMIT 1")[1].id
  end
  local registered = register(taskById(id))
  if not registered then
    storage.exec("UPDATE tasks SET enabled = 0 WHERE id = ?", { id })
    host.schedule.unregister(scheduleName(id))
    return json(500, { error = "任务已保存并停用，宿主无法注册该时间" })
  end
  return json(previous and 200 or 201, { id = id })
end)

host.app.route("DELETE", "/tasks", function(request)
  if request.headers["content-type"] ~= "application/json" then
    return json(415, { error = "请使用 JSON 请求" })
  end
  local id = idFromQuery(request)
  local task = id and taskById(id)
  if not task then
    return json(404, { error = "找不到该任务" })
  end
  if task.type == "once" then
    markMissed(os.time() - minuteSeconds)
    local deleted = storage.exec([[
      DELETE FROM tasks WHERE id = ? AND (enabled = 0 OR EXISTS (
        SELECT 1 FROM runs WHERE task_id = tasks.id AND state NOT IN ('checking', 'sending', 'verifying')
      ))
    ]], { id })
    if deleted == 0 then return json(409, { error = "只有已结束的一次性任务可以删除" }) end
  else
    storage.exec("DELETE FROM tasks WHERE id = ?", { id })
    host.schedule.unregister(scheduleName(id))
  end
  return json(200, { deleted = true })
end)
