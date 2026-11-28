local magpie = dofile("lua/magpie.lua")
local account = { user = "fixture@example.test" }
local cases = {
  { "20:03 moving reset", "20:03:03", "01:03:03", 0, "idle", 4 },
  { "20:08 moving reset", "20:07:49", "01:07:49", 0, "idle", 11 },
  { "recent real usage", "20:09:22", "01:09:22", 1, "active" },
  { "zero usage with a shorter clock", "20:09:22", "00:32:00", 0, "idle" },
  { "zero usage with no clock", "20:09:22", nil, 0, "idle" },
  { "stale zero usage", "20:09:22", "01:09:22", 0, nil, 91 },
  { "cached zero usage", "20:09:22", "01:09:22", 0, nil, 0, true },
  { "relative moving reset", "20:09:22", nil, 0, "idle", 0, false, 18000 },
  { "relative reset with usage", "20:09:22", nil, 1, "active", 0, false, 3600 },
  { "positive usage with no clock", "20:09:22", nil, 1, "active" },
}

for _, case in ipairs(cases) do
  local name, clock, resetClock, used, expected = case[1], case[2], case[3], case[4], case[5]
  local delay, cached, resetSecs = case[6], case[7], case[8]
  local readAt = "2026-11-25T" .. clock .. ".123+08:00"
  local resetsAt = resetClock and "2026-11-26T" .. resetClock .. "+08:00"
  local now = math.floor(magpie.timestamp(readAt)) + (delay or 0)
  local data = {{
    provider = "codex",
    kind = "subscription",
    user = account.user,
    readAt = readAt,
    asOf = cached and readAt or nil,
    windows = {{ name = "5 hours", used = used, remaining = 100 - used, resetsAt = resetsAt, resetSecs = resetSecs }},
  }}
  local reading = magpie.window(data, account, now)
  assert((reading and reading.state) == expected,
    name .. ": expected " .. tostring(expected) .. ", got " .. tostring(reading and reading.state))
  if expected == "idle" then
    assert(reading.reset == nil and reading.resets == nil, name .. ": exposed a placeholder reset")
  end
end

local readAt = "2026-11-25T20:09:22+08:00"
local sample = {
  provider = "codex",
  kind = "subscription",
  user = account.user,
  readAt = readAt,
  windows = {{ name = "5 hours", used = 0, resetsAt = "2026-11-26T01:09:22+08:00" }},
}
sample.windows[2] = { name = "7 days", used = 86, resetsAt = "2026-11-29T15:02:11+08:00" }
local now = magpie.timestamp(readAt)
local weekly = assert(magpie.window({ sample }, account, now, "7 days"))
assert(weekly.used == 86 and weekly.reset == sample.windows[2].resetsAt, "weekly reading or reset missing")
assert(magpie.window({ sample }, account, now).state == "idle", "weekly usage must not affect the five-hour window")

local sent = magpie.timestamp(readAt)
local refreshed = 0
local nextUsed = 0
local realTime = os.time
os.time = function() return sent end
magpie.quotas = function(_, done)
  done({ sample })
end
magpie.request = function(_, path, options, done)
  assert(path:find("/v1/magpie/quotas/refresh?", 1, true) == 1 and options.method == "POST")
  refreshed = refreshed + 1
  local reread = {
    provider = sample.provider, kind = sample.kind, user = sample.user, readAt = sample.readAt,
    windows = {{ name = "5 hours", used = nextUsed }},
  }
  done({ data = { reread } })
end
magpie.readWindow({}, account, nil, function(reading)
  assert(reading.state == "idle" and refreshed == 0, "zero usage should allow the scheduled send")
end)
magpie.readWindow({}, account, sent, function(reading)
  assert(reading.state == "idle" and refreshed == 1, "a moving clock alone cannot confirm the send")
end)
nextUsed = 1
magpie.readWindow({}, account, sent, function(reading)
  assert(reading.state == "active" and refreshed == 2, "positive usage should confirm without a clock")
end)
os.time = realTime

print("Window classification regression cases passed")
