local magpie = {
  model = "codex/gpt-6-luna",
  effort = "low",
}

local requestNumber = 0
local function encode(value)
  local escaped = value:gsub("([^A-Za-z0-9_.~-])", function(char)
    return string.format("%%%02X", string.byte(char))
  end)
  return escaped
end

function magpie.settings()
  local url = host.config.get("magpieUrl")
  local key = host.config.get("magpieKey")
  if type(url) ~= "string" then return nil, "请在宿主设置中填写 Magpie 地址" end
  url = url:match("^%s*(.-)%s*$"):gsub("/+$", ""):gsub("/v1$", "")
  local authority = url:match("^https?://([%w%.%-%[%]:]+)$")
  local address = authority and (authority:match("^(.-):%d+$") or authority)
  if not authority or (not url:match("^https://") and address ~= "127.0.0.1"
    and address ~= "localhost" and address ~= "[::1]") then
    return nil, "请填写本机 HTTP 或 HTTPS 网关地址"
  end
  if type(key) ~= "string" or key == "" or key:find("[%c%s]") then
    return nil, "请在宿主设置中填写有效的 Magpie 密钥"
  end
  return { url = url, key = key }
end

function magpie.request(settings, path, options, done)
  requestNumber = requestNumber + 1
  local file = string.format("%s/.magpie-response-%d", host.dataDir, requestNumber)
  local args = {
    "-q", "--silent", "--show-error", "--noproxy", "*", "--globoff",
    "--connect-timeout", "4", "--max-time", options.timeout or "12",
    "--max-filesize", "1048576", "--output", file,
    "--write-out", "%{stderr}\n%{http_code}",
    "--variable", "%MAGPIE_SCHEDULER_KEY",
    "--expand-header", "Authorization: Bearer {{MAGPIE_SCHEDULER_KEY}}",
  }
  if options.method then
    args[#args + 1] = "--request"
    args[#args + 1] = options.method
  end
  for name, value in pairs(options.headers or {}) do
    args[#args + 1] = "--header"
    args[#args + 1] = name .. ": " .. value
  end
  if options.body then
    args[#args + 1] = "--json"
    args[#args + 1] = host.json.encode(options.body)
  end
  args[#args + 1] = settings.url .. path
  os.remove(file)
  local pid = host.process.start("curl", args, function(result)
    local response = io.open(file, "rb")
    local body
    if response then
      body = response:read(1048577)
      response:close()
    end
    os.remove(file)
    local status = tonumber((result.stderr or ""):match("(%d%d%d)%s*$"))
    if result.exitCode == 28 then
      return done(nil, "Magpie 请求超时", status, "timeout")
    end
    if result.exitCode ~= 0 then
      return done(nil, "Magpie 连接或响应读取失败", status, "transport")
    end
    if not status or status < 200 or status >= 300 then
      return done(nil, "Magpie 返回 HTTP " .. tostring(status or "未知"), status, "http")
    end
    if type(body) ~= "string" or #body > 1048576 then
      return done(nil, "Magpie 响应为空或超出大小限制", status, "response")
    end
    local ok, data = pcall(host.json.decode, body)
    if not ok or type(data) ~= "table" then
      return done(nil, "Magpie 响应格式异常", status, "response")
    end
    done(data, nil, status)
  end, { MAGPIE_SCHEDULER_KEY = settings.key })
  if not pid then done(nil, "无法启动 curl，请检查宿主环境", nil, "start") end
end

function magpie.accounts(settings, done)
  magpie.request(settings, "/v1/magpie/accounts?provider=codex", {}, function(data, err)
    if not data then return done(nil, err) end
    if type(data.data) ~= "table" then return done(nil, "Magpie 账号列表格式异常") end
    local accounts = {}
    for _, row in ipairs(data.data) do
      if type(row) == "table" and row.provider == "codex" and row.kind == "account"
        and row.on == true and type(row.pin) == "string" and row.pin:match("^codex/.+$")
        and #row.pin <= 256 and not row.pin:find("%c") then
        accounts[#accounts + 1] = {
          pin = row.pin,
          user = type(row.user) == "string" and row.user or "",
          label = tostring(row.label or row.user or row.pin),
        }
      end
    end
    done(accounts)
  end)
end

function magpie.quotas(settings, done)
  magpie.request(settings, "/v1/magpie/quotas", {}, function(data, err)
    if not data then return done(nil, err) end
    if type(data.data) ~= "table" then return done(nil, "Magpie 额度列表格式异常") end
    done(data.data)
  end)
end

-- Convert the RFC 3339 date using UTC civil days, independent of host DST.
function magpie.timestamp(value)
  if type(value) ~= "string" then return nil end
  local year, month, day, hour, minute, second, zone =
    value:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)(.*)$")
  if not year then return nil end
  year, month, day = tonumber(year), tonumber(month), tonumber(day)
  hour, minute, second = tonumber(hour), tonumber(minute), tonumber(second)
  if month < 1 or month > 12 or day < 1 or day > 31 or hour > 23 or minute > 59 or second > 59 then
    return nil
  end
  local fraction = zone:match("^(%.%d+)")
  if fraction then zone = zone:sub(#fraction + 1) end
  local offset = 0
  if zone ~= "Z" then
    local sign, hours, minutes = zone:match("^([+-])(%d%d):(%d%d)$")
    if not sign or tonumber(hours) > 23 or tonumber(minutes) > 59 then return nil end
    offset = (tonumber(hours) * 60 + tonumber(minutes)) * 60 * (sign == "+" and 1 or -1)
  end
  if month < 3 then year = year - 1 end
  local era = math.floor(year / 400)
  local y = year - era * 400
  local m = month + (month > 2 and -3 or 9)
  local days = era * 146097 + y * 365 + math.floor(y / 4) - math.floor(y / 100)
    + math.floor((153 * m + 2) / 5) + day - 1 - 719468
  return days * 86400 + hour * 3600 + minute * 60 + second - offset + (tonumber(fraction) or 0)
end

function magpie.window(quotas, account, now, period)
  local name = period or "5 hours"
  local label = name == "7 days" and "7 天" or "5 小时"
  if account.user == "" then return nil, "Magpie 账号未提供额度匹配标识" end
  local card
  for _, row in ipairs(quotas) do
    if type(row) == "table" and row.provider == "codex" and row.kind == "subscription"
      and row.user == account.user then
      if card then return nil, "存在多张同名账号额度卡，无法确认目标窗口" end
      card = row
    end
  end
  if not card or type(card.windows) ~= "table" then return nil, "找不到该账号的额度卡" end
  local readAt = magpie.timestamp(card.readAt)
  if card.error or card.readError or card.readDeferred or card.asOf or not readAt
    or readAt < now - 90 or readAt > now + 5 then
    return nil, "该账号的额度读数过期或暂不可用"
  end
  local window
  for _, row in ipairs(card.windows) do
    if type(row) == "table" and row.name == name and not row.pool and not row.lane then
      if window then return nil, "该账号返回多个 " .. label .. "窗口" end
      window = row
    end
  end
  if not window or window.text or window.unlimited or type(window.used) ~= "number"
    or window.used < 0 or window.used > 100 then
    return nil, "该账号没有可用的 " .. label .. "窗口读数"
  end
  -- Codex can report a moving reset time at 100% remaining, before any use.
  if window.used == 0 then
    return { state = "idle", used = 0, readAt = readAt }
  end

  local reset = window.resetsAt
  if not magpie.timestamp(reset) then reset = nil end
  if reset == nil and type(window.resetSecs) == "number" and window.resetSecs > 0 then
    reset = os.date("!%Y-%m-%dT%H:%M:%SZ", math.floor(readAt + window.resetSecs))
  end
  return { state = "active", used = window.used, readAt = readAt, reset = reset }
end

function magpie.readWindow(settings, account, afterSend, done)
  magpie.quotas(settings, function(quotas, err)
    local reading
    if quotas then reading, err = magpie.window(quotas, account, os.time()) end
    if reading and (not afterSend or (reading.state == "active" and reading.readAt >= afterSend)) then
      return done(reading)
    end
    if account.user == "" then return done(nil, err) end

    local path = "/v1/magpie/quotas/refresh?provider=codex&user=" .. encode(account.user)
    magpie.request(settings, path, { method = "POST" }, function(data, refreshError)
      if not data or type(data.data) ~= "table" then
        return done(reading, err or refreshError or "Magpie 额度刷新响应格式异常")
      end
      local fresh, readError = magpie.window(data.data, account, os.time())
      done(fresh, readError)
    end)
  end)
end

local function tokenCount(value)
  if type(value) == "number" and value >= 0 and value % 1 == 0 then return value end
end

function magpie.tokenUsage(answer)
  if type(answer.usage) ~= "table" then return nil end
  local usage = answer.usage
  local input = tokenCount(usage.prompt_tokens)
  local output = tokenCount(usage.completion_tokens)
  local total = tokenCount(usage.total_tokens)
  if total == nil and input ~= nil and output ~= nil then total = input + output end
  if input == nil and output == nil and total == nil then return nil end
  return { input = input, output = output, total = total }
end

function magpie.send(settings, account, session, done)
  magpie.request(settings, "/v1/chat/completions", {
    timeout = "35",
    headers = { ["X-Magpie-Account"] = encode(account.pin), ["X-Magpie-Session"] = session },
    body = {
      model = magpie.model,
      reasoning_effort = magpie.effort,
      messages = {{ role = "user", content = "只回复 OK" }},
      stream = false,
    },
  }, done)
end

return magpie
