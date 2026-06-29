-- scripts/test_proxy_utils.lua
-- Unit tests for conf/proxy_utils.lua

-- Add conf/ to lua path so require("proxy_utils") works
package.path = package.path .. ";/root/project/simple_openresty/conf/?.lua"

-- Mock ngx.shared since resty -e doesn't support lua_shared_dict declarations
do
  local metrics_data = {}
  ngx.shared = {
    metrics_store = {
      set = function(_, k, v) metrics_data[k] = v end,
      get = function(_, k) return metrics_data[k] end,
      incr = function(_, k, n, init)
        metrics_data[k] = (metrics_data[k] or init or 0) + (n or 1)
        return metrics_data[k]
      end,
      get_keys = function(_)
        local t = {}
        for k in pairs(metrics_data) do table.insert(t, k) end
        return t
      end,
      flush_all = function() metrics_data = {} end,
    },
    config_store = {
      set = function(_, k, v) end,
      get = function(_, k) return nil end,
    }
  }
end

local cjson = require "cjson"
local proxy_utils = require("proxy_utils")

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
-- Test: extract_request_length
-- ============================================================
print("\n--- extract_request_length ---")

do
  -- Normal body
  local body = '{"messages":[{"role":"user","content":"hello"}]}'
  local len = proxy_utils.extract_request_length(body)
  check("normal body returns #body", len == #body, "expected " .. #body .. ", got " .. tostring(len))

  -- Empty string
  local len2 = proxy_utils.extract_request_length("")
  check("empty string returns 0", len2 == 0, "expected 0, got " .. tostring(len2))

  -- nil body
  local len3 = proxy_utils.extract_request_length(nil)
  check("nil body returns 0", len3 == 0, "expected 0, got " .. tostring(len3))
end

-- ============================================================
-- Test: get_config default values
-- ============================================================
print("\n--- get_config default values ---")

do
  local interval = proxy_utils.get_config("persist_interval_sec")
  check("persist_interval_sec defaults to 60", interval == 60,
    "expected 60, got " .. tostring(interval))

  local dir = proxy_utils.get_config("stats_dir")
  check("stats_dir defaults to /var/lib/openresty/stats", dir == "/var/lib/openresty/stats",
    "expected /var/lib/openresty/stats, got " .. tostring(dir))

  -- custom default override
  local val = proxy_utils.get_config("nonexistent_key", 999)
  check("get_config with explicit default returns default", val == 999,
    "expected 999, got " .. tostring(val))

  -- key not in defaults and no default given
  local val2 = proxy_utils.get_config("nonexistent_key")
  check("get_config missing key with no default returns nil", val2 == nil,
    "expected nil, got " .. tostring(val2))
end

-- ============================================================
-- Test: CONFIG_DEFAULTS table
-- ============================================================
print("\n--- CONFIG_DEFAULTS ---")

do
  local cd = proxy_utils.CONFIG_DEFAULTS
  check("CONFIG_DEFAULTS is a table", type(cd) == "table")
  check("CONFIG_DEFAULTS.persist_interval_sec == 60", cd.persist_interval_sec == 60)
  check("CONFIG_DEFAULTS.stats_dir is set", cd.stats_dir == "/var/lib/openresty/stats")
end

-- ============================================================
-- Test: collect_snapshot with preset metrics_store data
-- ============================================================
print("\n--- collect_snapshot ---")

do
  -- Flush any prior data and set up fresh metrics
  ngx.shared.metrics_store:flush_all()

  -- Global counters
  ngx.shared.metrics_store:set("req_count", 10)
  ngx.shared.metrics_store:set("req_length_sum", 5000)

  -- IP 10.0.0.1: 7 requests, 3500 total chars
  ngx.shared.metrics_store:set("ip_requests:10.0.0.1", 7)
  ngx.shared.metrics_store:set("req_length_sum:10.0.0.1", 3500)
  ngx.shared.metrics_store:set("ip_seen:10.0.0.1", 1)

  -- IP 10.0.0.2: 3 requests, 1500 total chars
  ngx.shared.metrics_store:set("ip_requests:10.0.0.2", 3)
  ngx.shared.metrics_store:set("req_length_sum:10.0.0.2", 1500)
  ngx.shared.metrics_store:set("ip_seen:10.0.0.2", 1)

  local snapshot = proxy_utils.collect_snapshot()

  check("total_requests == 10", snapshot.total_requests == 10,
    "got " .. tostring(snapshot.total_requests))
  check("avg_request_length_chars == 500.0", snapshot.avg_request_length_chars == 500.0,
    "got " .. tostring(snapshot.avg_request_length_chars))
  check("per_ip_requests[10.0.0.1] == 7", snapshot.per_ip_requests["10.0.0.1"] == 7,
    "got " .. tostring(snapshot.per_ip_requests["10.0.0.1"]))
  check("per_ip_requests[10.0.0.2] == 3", snapshot.per_ip_requests["10.0.0.2"] == 3,
    "got " .. tostring(snapshot.per_ip_requests["10.0.0.2"]))
  check("per_ip_avg_length_chars[10.0.0.1] == 500.0", snapshot.per_ip_avg_length_chars["10.0.0.1"] == 500.0,
    "got " .. tostring(snapshot.per_ip_avg_length_chars["10.0.0.1"]))
  check("per_ip_avg_length_chars[10.0.0.2] == 500.0", snapshot.per_ip_avg_length_chars["10.0.0.2"] == 500.0,
    "got " .. tostring(snapshot.per_ip_avg_length_chars["10.0.0.2"]))
end

-- Test collect_snapshot with zero requests
do
  ngx.shared.metrics_store:flush_all()
  ngx.shared.metrics_store:set("req_count", 0)

  local snapshot = proxy_utils.collect_snapshot()
  check("zero requests: total_requests == 0", snapshot.total_requests == 0)
  check("zero requests: avg_request_length_chars == 0", snapshot.avg_request_length_chars == 0,
    "got " .. tostring(snapshot.avg_request_length_chars))
end

-- ============================================================
-- Test: persist_snapshot atomic write
-- ============================================================
print("\n--- persist_snapshot ---")

do
  local snapshot = {
    total_requests = 1,
    avg_request_length_chars = 100.0,
    per_ip_requests = { ["10.0.0.1"] = 1 },
    per_ip_avg_length_chars = { ["10.0.0.1"] = 100.0 },
  }
  local stats_dir = "/tmp/test_openresty_stats_proxy_utils"
  os.execute("rm -rf " .. stats_dir)
  os.execute("mkdir -p " .. stats_dir)

  local ok = proxy_utils.persist_snapshot(snapshot, stats_dir)
  check("persist_snapshot returns true on success", ok == true,
    "got " .. tostring(ok))

  -- Verify file exists and content is valid JSON
  local date_str = os.date("%Y-%m-%d")
  local filepath = stats_dir .. "/stats_" .. date_str .. ".json"
  local f = io.open(filepath, "r")
  check("persisted file exists", f ~= nil, "file not found at " .. filepath)

  if f then
    local content = f:read("*a")
    f:close()

    local decoded = cjson.decode(content)
    check("JSON has since_start field", decoded.since_start ~= nil)
    check("since_start.total_requests == 1", decoded.since_start.total_requests == 1,
      "got " .. tostring(decoded.since_start and decoded.since_start.total_requests))
    check("JSON has date field", decoded.date ~= nil)
    check("date matches YYYY-MM-DD", decoded.date == date_str,
      "expected " .. date_str .. ", got " .. tostring(decoded.date))
    check("JSON has config field", decoded.config ~= nil)
    check("config.persist_interval_sec == 60", decoded.config.persist_interval_sec == 60)
    check("config.stats_dir matches", decoded.config.stats_dir == "/var/lib/openresty/stats")
    check("JSON has collected_at field", decoded.collected_at ~= nil)
    check("collected_at looks like ISO8601", decoded.collected_at:match("^%d%d%d%d%-%d%d%-%d%dT") ~= nil,
      "got " .. tostring(decoded.collected_at))
  end

  -- Verify no .tmp file left behind
  local tmp_f = io.open(stats_dir .. "/stats_" .. date_str .. ".json.tmp", "r")
  check("no .tmp file left behind (atomic rename worked)", tmp_f == nil)
  if tmp_f then tmp_f:close() end

  -- Clean up
  os.execute("rm -rf " .. stats_dir)
end

-- Test persist_snapshot returns false on bad directory
do
  local snapshot = { total_requests = 1, avg_request_length_chars = 1.0,
    per_ip_requests = {}, per_ip_avg_length_chars = {} }
  local ok = proxy_utils.persist_snapshot(snapshot, "/nonexistent/path/that/does/not/exist")
  check("persist_snapshot returns false on bad directory", ok == false,
    "expected false, got " .. tostring(ok))
end

-- ============================================================
-- Summary
-- ============================================================
print("\n===============================")
print("Passed: " .. passed .. "  Failed: " .. failed)
if failed == 0 then
  print("=== ALL proxy_utils TESTS PASSED ===")
else
  print("=== SOME TESTS FAILED ===")
  os.exit(1)
end
