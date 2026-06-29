-- scripts/test_init_by_lua.lua
-- Unit tests for init_by_lua.lua (Task 3)

-- Track log calls
local log_calls = {}

-- Track os.execute calls (for mkdir)
local exec_calls = {}

-- Setup mock ngx
local _metrics_data = {}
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
  timer = { every = function(interval, fn) end },
  req = { read_body = function() end, get_body_data = function() return "" end, get_headers = function() return {} end },
  INFO = "INFO",
  ERR = "ERR",
}

-- Mock os.execute to track directory creation
local orig_execute = os.execute
os.execute = function(cmd)
  table.insert(exec_calls, cmd)
  return 0, 0, 0
end

-- Mock require so we can inject proxy_utils
-- First remove proxy_utils from package.loaded if present (clean state)
package.loaded["proxy_utils"] = nil

package.path = package.path .. ";/root/project/simple_openresty/conf/?.lua"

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

-- ============================================================
-- Test: Run init_by_lua.lua via dofile
-- ============================================================
print("\n--- Running init_by_lua.lua ---")

-- Verify clean state: proxy_utils not in package.loaded before
check("proxy_utils not in package.loaded before init", package.loaded["proxy_utils"] == nil)

-- Do a dofile to run the init script
dofile("/root/project/simple_openresty/conf/init_by_lua.lua")

-- ============================================================
-- Test: proxy_utils registered in package.loaded
-- ============================================================
print("\n--- proxy_utils registration ---")
check("proxy_utils is in package.loaded after init", package.loaded["proxy_utils"] ~= nil)
check("proxy_utils has get_config function", type(package.loaded["proxy_utils"].get_config) == "function")
check("proxy_utils has collect_snapshot function", type(package.loaded["proxy_utils"].collect_snapshot) == "function")
check("proxy_utils has persist_snapshot function", type(package.loaded["proxy_utils"].persist_snapshot) == "function")

-- ============================================================
-- Test: CONFIG_DEFAULTS is correct
-- ============================================================
print("\n--- CONFIG_DEFAULTS ---")
local cd = package.loaded["proxy_utils"].CONFIG_DEFAULTS
check("CONFIG_DEFAULTS is a table", type(cd) == "table")
check("CONFIG_DEFAULTS.persist_interval_sec == 60", cd.persist_interval_sec == 60,
  "got " .. tostring(cd.persist_interval_sec))
check("CONFIG_DEFAULTS.stats_dir == /var/lib/openresty/stats", cd.stats_dir == "/var/lib/openresty/stats",
  "got " .. tostring(cd.stats_dir))

-- ============================================================
-- Test: metrics_store is flushed and reinitialized
-- ============================================================
print("\n--- metrics_store state ---")
-- Set some data first to test flush works
ngx.shared.metrics_store:set("req_count", 42)
ngx.shared.metrics_store:set("req_length_sum", 999)
check("metrics_store has test data set", ngx.shared.metrics_store:get("req_count") == 42)

-- Re-run init to test flush and reinit
dofile("/root/project/simple_openresty/conf/init_by_lua.lua")

check("metrics_store req_count reset to 0", ngx.shared.metrics_store:get("req_count") == 0,
  "got " .. tostring(ngx.shared.metrics_store:get("req_count")))
check("metrics_store req_length_sum reset to 0", ngx.shared.metrics_store:get("req_length_sum") == 0,
  "got " .. tostring(ngx.shared.metrics_store:get("req_length_sum")))

-- ============================================================
-- Test: Directories were ensured
-- ============================================================
print("\n--- directory creation ---")
local found_stats_dir = false
local found_log_dir = false
for _, cmd in ipairs(exec_calls) do
  if cmd:match("/var/lib/openresty/stats") then found_stats_dir = true end
  if cmd:match("/var/log/openresty") then found_log_dir = true end
end
check("stats dir creation command executed", found_stats_dir,
  "no mkdir command found for /var/lib/openresty/stats")
check("log dir creation command executed", found_log_dir,
  "no mkdir command found for /var/log/openresty")
check("commands use mkdir -p", exec_calls[1] == "mkdir -p /var/lib/openresty/stats" and exec_calls[2] == "mkdir -p /var/log/openresty",
  "commands: " .. table.concat(exec_calls, "; "))

-- ============================================================
-- Test: Logging via ngx.log(ngx.INFO, ...)
-- ============================================================
print("\n--- logging ---")
check("at least one INFO log call was made", #log_calls > 0,
  "expected log_calls > 0, got " .. tostring(#log_calls))

-- ============================================================
-- Summary
-- ============================================================
print("\n===============================")
print("Passed: " .. passed .. "  Failed: " .. failed)
if failed == 0 then
  print("=== ALL init_by_lua TESTS PASSED ===")
else
  print("=== SOME TESTS FAILED ===")
  os.exit(1)
end
