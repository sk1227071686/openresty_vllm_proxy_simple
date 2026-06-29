-- scripts/test_init_worker.lua
-- Unit tests for init_worker_by_lua.lua (Task 4)

-- Track log calls
local log_calls = {}

-- Track timer.every calls
local timer_calls = {}

-- Track os.execute calls (for mkdir)
local exec_calls = {}
local orig_execute = os.execute

-- Setup mock ngx with pre-populated metrics_store data
local _metrics_data = {
  req_count = 5,
  req_length_sum = 1000,
  ["ip_seen:192.168.1.1"] = 1,
  ["ip_requests:192.168.1.1"] = 5,
  ["req_length_sum:192.168.1.1"] = 1000,
}

ngx = {
  var = {},
  shared = {
    metrics_store = {
      set = function(_, k, v) _metrics_data[k] = v end,
      get = function(_, k) return _metrics_data[k] end,
      incr = function(_, k, n, i) _metrics_data[k] = (_metrics_data[k] or i or 0) + (n or 1); return _metrics_data[k] end,
      get_keys = function(_) local t={} for k in pairs(_metrics_data) do table.insert(t, k) end; return t end,
      flush_all = function() _metrics_data = {} end,
    },
    config_store = {
      set = function(_, k, v) end,
      get = function(_, k) return nil end,
    }
  },
  log = function(level, ...)
    table.insert(log_calls, {...})
  end,
  ctx = {},
  now = function() return 1700000000.0 end,
  worker = { id = function() return 0 end },
  timer = {
    every = function(interval, fn)
      table.insert(timer_calls, { interval = interval, fn = fn })
    end,
  },
  req = { read_body = function() end, get_body_data = function() return "" end, get_headers = function() return {} end },
  INFO = "INFO",
  ERR = "ERR",
}

-- Mock os.execute to track directory creation AND actually create dirs
os.execute = function(cmd)
  table.insert(exec_calls, cmd)
  -- Actually execute mkdir commands so persist_snapshot can write files
  if cmd:match("^mkdir %-p ") then
    return orig_execute(cmd)
  end
  return 0, 0, 0
end

-- Pre-load proxy_utils into package.loaded (simulating init_by_lua having run)
package.path = package.path .. ";/root/project/simple_openresty/conf/?.lua"
package.loaded["proxy_utils"] = require("proxy_utils")

local cjson = require "cjson"

local passed = 0
local failed = 0

local function check(name, condition, msg)
  if condition then
    print("  PASS: " .. name)
    passed = passed + 1
  else
    print("  FAIL: " .. name .. " -- " .. (msg or "assertion failed"))
    failed = failed + 1
  end
end

-- Use a temp dir for stats output
local temp_stats_dir = "/tmp/test_openresty_stats_init_worker"
os.execute("rm -rf " .. temp_stats_dir)

-- Override config_store to return our temp dir
ngx.shared.config_store = {
  set = function(_, k, v) end,
  get = function(_, k)
    if k == "stats_dir" then return temp_stats_dir end
    if k == "persist_interval_sec" then return 60 end
    return nil
  end,
}

-- ============================================================
-- Test: Run init_worker_by_lua.lua via dofile
-- ============================================================
print("\n--- Running init_worker_by_lua.lua ---")

dofile("/root/project/simple_openresty/conf/init_worker_by_lua.lua")

-- ============================================================
-- Test: stats_dir was ensured
-- ============================================================
print("\n--- stats_dir creation ---")
local found_stats_dir = false
for _, cmd in ipairs(exec_calls) do
  if cmd:match(temp_stats_dir) then found_stats_dir = true end
end
check("stats_dir mkdir command executed", found_stats_dir,
  "no mkdir command found for " .. temp_stats_dir)

-- ============================================================
-- Test: collect_snapshot returns correct values
-- ============================================================
print("\n--- collect_snapshot results ---")
-- The init script called persist_stats() once immediately on worker 0,
-- which called collect_snapshot. Verify the persisted file reflects the data.
local date_str = os.date("%Y-%m-%d")
local filepath = temp_stats_dir .. "/stats_" .. date_str .. ".json"
local f = io.open(filepath, "r")
check("persisted file exists after immediate persist", f ~= nil,
  "file not found at " .. filepath)

local persisted_content = nil
if f then
  persisted_content = f:read("*a")
  f:close()
end

if persisted_content then
  local decoded = cjson.decode(persisted_content)
  check("persisted JSON is valid", decoded ~= nil)
  check("since_start.total_requests == 5", decoded.since_start.total_requests == 5,
    "got " .. tostring(decoded.since_start.total_requests))
  check("since_start.avg_request_length_chars == 200.0", decoded.since_start.avg_request_length_chars == 200.0,
    "got " .. tostring(decoded.since_start.avg_request_length_chars))
  check("per_ip_requests[192.168.1.1] == 5", decoded.since_start.per_ip_requests["192.168.1.1"] == 5,
    "got " .. tostring(decoded.since_start.per_ip_requests["192.168.1.1"]))
  check("per_ip_avg_length_chars[192.168.1.1] == 200.0", decoded.since_start.per_ip_avg_length_chars["192.168.1.1"] == 200.0,
    "got " .. tostring(decoded.since_start.per_ip_avg_length_chars["192.168.1.1"]))
  check("JSON has date field", decoded.date ~= nil)
  check("date matches YYYY-MM-DD", decoded.date == date_str)
  check("JSON has config field", decoded.config ~= nil)
  check("JSON has collected_at field", decoded.collected_at ~= nil)
  check("collected_at looks like ISO8601", decoded.collected_at:match("^%d%d%d%d%-%d%d%-%d%dT") ~= nil,
    "got " .. tostring(decoded.collected_at))
else
  check("persisted JSON is valid", false, "could not read file")
end

-- ============================================================
-- Test: timer.every was set up on worker 0
-- ============================================================
print("\n--- timer setup ---")
check("timer.every was called once", #timer_calls == 1,
  "expected 1 timer call, got " .. tostring(#timer_calls))
check("timer interval is 60 seconds", timer_calls[1] and timer_calls[1].interval == 60,
  "got " .. tostring(timer_calls[1] and timer_calls[1].interval))
check("timer callback is a function", timer_calls[1] and type(timer_calls[1].fn) == "function",
  "got " .. tostring(timer_calls[1] and type(timer_calls[1].fn)))

-- ============================================================
-- Test: timer callback works (call it manually)
-- ============================================================
print("\n--- timer callback execution ---")
if timer_calls[1] and type(timer_calls[1].fn) == "function" then
  -- Add more data to metrics_store to verify the timer callback picks it up
  ngx.shared.metrics_store:incr("req_count", 3)
  ngx.shared.metrics_store:incr("req_length_sum", 600)

  -- Call the timer function
  timer_calls[1].fn()

  -- Verify new file was written with updated data
  local f2 = io.open(filepath, "r")
  check("file updated after timer callback", f2 ~= nil)
  if f2 then
    local content2 = f2:read("*a")
    f2:close()
    local decoded2 = cjson.decode(content2)
    check("updated total_requests == 8", decoded2.since_start.total_requests == 8,
      "got " .. tostring(decoded2.since_start.total_requests))
    check("updated avg_request_length_chars == 200.0", decoded2.since_start.avg_request_length_chars == 200.0,
      "got " .. tostring(decoded2.since_start.avg_request_length_chars))
  end
end

-- ============================================================
-- Test: file content round-trips correctly
-- ============================================================
print("\n--- JSON round-trip ---")
if persisted_content then
  local decoded = cjson.decode(persisted_content)
  local re_encoded = cjson.encode(decoded)
  local re_decoded = cjson.decode(re_encoded)
  check("round-trip preserves total_requests", re_decoded.since_start.total_requests == 5)
  check("round-trip preserves avg_request_length_chars", re_decoded.since_start.avg_request_length_chars == 200.0)
  check("round-trip preserves per_ip_requests", re_decoded.since_start.per_ip_requests["192.168.1.1"] == 5)
  check("round-trip preserves date", re_decoded.date == date_str)
  check("round-trip preserves config", re_decoded.config.persist_interval_sec == 60)
end

-- Clean up
os.execute("rm -rf " .. temp_stats_dir)

-- ============================================================
-- Summary
-- ============================================================
print("\n===============================")
print("Passed: " .. passed .. "  Failed: " .. failed)
if failed == 0 then
  print("=== ALL init_worker_by_lua TESTS PASSED ===")
else
  print("=== SOME TESTS FAILED ===")
  os.exit(1)
end
