local magpie = require("magpie")
local storage = host.storage
local inFlight = {}
local connection = { state = "unchecked" }
local connectionSettings
local windowSeconds = 5 * 60 * 60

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
  local slot = started - started % 60
  local overlap = inFlight[task.pin] ~= nil or storage.query([[
    SELECT id FROM runs WHERE pin = ? AND started >= ? AND started < ? AND state != 'overlap' LIMIT 1
  ]], { task.pin, slot, slot + 60 })[1] ~= nil
  if overlap and manual then return nil, "此账号已有执行中的任务，或本分钟已触发" end
  local state = overlap and "overlap" or "checking"
  storage.exec([[
    INSERT INTO runs(task_id, name, pin, account_label, started, state, detail, trigger_source)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
  ]], { task.id, task.name, task.pin, task.account_label, started, state,
    overlap and "此账号已有同一时段的任务" or "正在检查账号窗口", trigger })
  if overlap then return end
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
      if not manual and sentAt >= slot + 60 then return finish("cancelled", "检查超出本次计划分钟") end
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

host.app.on("start", function()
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
      revision INTEGER NOT NULL DEFAULT 1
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
  local columns = {}
  for _, column in ipairs(storage.query("PRAGMA table_info(runs)")) do
    columns[column.name] = true
  end
  if not columns.trigger_source then
    storage.exec("ALTER TABLE runs ADD COLUMN trigger_source TEXT NOT NULL DEFAULT 'scheduled'")
  end
  if not columns.token_usage then
    storage.exec("ALTER TABLE runs ADD COLUMN token_usage TEXT")
  end
  storage.exec("CREATE INDEX IF NOT EXISTS runs_pin_started ON runs(pin, started)")
  storage.exec([[
    UPDATE runs SET state = CASE state WHEN 'verifying' THEN 'pending'
      WHEN 'sending' THEN 'uncertain' ELSE 'cancelled' END,
      detail = '宿主停止，执行已中断', finished = ?
    WHERE state IN ('checking', 'sending', 'verifying')
  ]], { os.time() })
  for _, task in ipairs(storage.query("SELECT * FROM tasks WHERE enabled = 1 ORDER BY id")) do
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
  local tasks = storage.query([[
    SELECT tasks.*, runs.state AS last_state, runs.started AS last_started FROM tasks
    LEFT JOIN runs ON runs.id = (SELECT id FROM runs WHERE task_id = tasks.id ORDER BY id DESC LIMIT 1)
    ORDER BY clock, id
  ]])
  local now = os.time()
  local offset = os.date("%z", now)
  for _, task in ipairs(tasks) do
    task.next_at = host.schedule.next(scheduleName(task.id))
    task.next_local = localTime(magpie.timestamp(task.next_at))
    task.enabled = task.enabled == 1
    task.cron, task.revision = nil, nil
  end
  local runs = storage.query("SELECT * FROM runs ORDER BY id DESC LIMIT 100")
  for _, entry in ipairs(runs) do runView(entry) end
  local settings, configError = magpie.settings()
  return json(200, {
    tasks = tasks, runs = runs,
    timezone = os.getenv("TZ") or os.date("%Z", now),
    offset = offset:sub(1, 3) .. ":" .. offset:sub(4, 5),
    configurationError = configError,
    gateway = settings and settings.url,
    model = magpie.model, effort = magpie.effort,
  })
end)

local function taskInput(data, previous)
  local name = type(data.name) == "string" and data.name:match("^%s*(.-)%s*$") or ""
  if name == "" or #name > 240 or name:find("%c") then return nil, "请输入 1–80 字的任务名称" end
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

  local account
  if connection.accounts and (connection.state == "ready" or connection.state == "checking") then
    local settings = magpie.settings()
    if settings and connectionSettings and settings.url == connectionSettings.url
      and settings.key == connectionSettings.key then
      account = findAccount(connection.accounts, data.pin)
    end
  end
  local sameAccount = previous and previous.pin == data.pin
  if not account and (not sameAccount or (data.enabled and previous.enabled ~= 1)) then
    return nil, "请先检查连接并选择可用的 Codex 账号"
  end
  return {
    name = name, pin = account and account.pin or previous.pin,
    label = account and account.label or previous.account_label,
    clock = data.clock, days = table.concat(days, ","), cron = cron, enabled = data.enabled and 1 or 0,
  }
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
  local task, err = taskInput(data, previous)
  if not task then return json(400, { error = err }) end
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
  if not id or storage.exec("DELETE FROM tasks WHERE id = ?", { id }) == 0 then
    return json(404, { error = "找不到该任务" })
  end
  host.schedule.unregister(scheduleName(id))
  return json(200, { deleted = true })
end)
