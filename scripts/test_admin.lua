-- scripts/test_admin.lua
-- Tests for conf/admin_locations.lua

local cjson = require "cjson"

local _mdata = {}
local _output = nil

ngx = {
  var = { uri = "/stats.json", request_method = "GET" },
  header = {},
  status = 200,
  say = function(s) _output = s end,
  exit = function() error("__exit_called__") end,
  shared = {
    metrics_store = {
      set = function(_, k, v) _mdata[k] = v end,
      get = function(_, k) return _mdata[k] end,
      incr = function(_, k, n, i) _mdata[k] = (_mdata[k] or i or 0) + (n or 1); return _mdata[k] end,
      get_keys = function(_) local t={} for k in pairs(_mdata) do table.insert(t, k) end return t end,
      flush_all = function() _mdata = {} end,
    },
    config_store = { get = function() return nil end },
  },
  ctx = {},
  now = function() return 0 end,
  req = { read_body = function() end, get_body_data = function() return "" end, get_headers = function() return {} end },
  log = function() end,
}

package.path = package.path .. ";/root/project/simple_openresty/conf/?.lua"

-- =============================================================================
-- Test 1: GET /stats.json returns correct snapshot
-- =============================================================================
print("=== Test 1: GET /stats.json ===")

-- Reset state
_mdata = {}
_output = nil

-- Preset data: req_count=42, req_length_sum=8400, two IPs
_mdata["req_count"] = 42
_mdata["req_length_sum"] = 8400
_mdata["ip_seen:192.168.1.1"] = true
_mdata["ip_requests:192.168.1.1"] = 30
_mdata["req_length_sum:192.168.1.1"] = 6000
_mdata["ip_seen:10.0.0.5"] = true
_mdata["ip_requests:10.0.0.5"] = 12
_mdata["req_length_sum:10.0.0.5"] = 2400

ngx.var.uri = "/stats.json"

local ok, err = pcall(dofile, "/root/project/simple_openresty/conf/admin_locations.lua")

if err ~= nil and err:find("__exit_called__") then
  -- Expected: ngx.exit was called after ngx.say
elseif not ok then
  print("FAIL - unexpected error: " .. tostring(err))
  os.exit(1)
end

if _output == nil then
  print("FAIL - no output captured from ngx.say")
  os.exit(1)
end

local snapshot = cjson.decode(_output)

assert(snapshot.total_requests == 42,
  string.format("FAIL - total_requests expected 42, got %s", tostring(snapshot.total_requests)))
assert(snapshot.avg_request_length_chars == 200.0,
  string.format("FAIL - avg_request_length_chars expected 200.0, got %s", tostring(snapshot.avg_request_length_chars)))
assert(snapshot.per_ip_requests["192.168.1.1"] == 30,
  string.format("FAIL - per_ip_requests[192.168.1.1] expected 30, got %s", tostring(snapshot.per_ip_requests["192.168.1.1"])))
assert(snapshot.per_ip_requests["10.0.0.5"] == 12,
  string.format("FAIL - per_ip_requests[10.0.0.5] expected 12, got %s", tostring(snapshot.per_ip_requests["10.0.0.5"])))
assert(snapshot.per_ip_avg_length_chars["192.168.1.1"] == 200.0,
  string.format("FAIL - per_ip_avg_length_chars[192.168.1.1] expected 200.0, got %s", tostring(snapshot.per_ip_avg_length_chars["192.168.1.1"])))
assert(snapshot.per_ip_avg_length_chars["10.0.0.5"] == 200.0,
  string.format("FAIL - per_ip_avg_length_chars[10.0.0.5] expected 200.0, got %s", tostring(snapshot.per_ip_avg_length_chars["10.0.0.5"])))
assert(ngx.header["Content-Type"] == "application/json",
  string.format("FAIL - Content-Type expected application/json, got %s", tostring(ngx.header["Content-Type"])))

print("PASS - all stats.json assertions passed")

-- =============================================================================
-- Test 2: GET /unknown returns 404 error
-- =============================================================================
print("")
print("=== Test 2: GET /unknown ===")

-- Reset state
_mdata = {}
_output = nil
ngx.header = {}
ngx.var.uri = "/unknown"

ok, err = pcall(dofile, "/root/project/simple_openresty/conf/admin_locations.lua")

if err ~= nil and err:find("__exit_called__") then
  -- Expected: ngx.exit was called
elseif not ok then
  print("FAIL - unexpected error: " .. tostring(err))
  os.exit(1)
end

if _output == nil then
  print("FAIL - no output captured from ngx.say")
  os.exit(1)
end

local error_resp = cjson.decode(_output)

assert(error_resp.error ~= nil, "FAIL - error field is nil")
assert(error_resp.error:find("/unknown") ~= nil,
  string.format("FAIL - error message should contain '/unknown', got: %s", error_resp.error))

print("PASS - unknown endpoint returns correct error")

-- =============================================================================
-- Test 3: GET /metrics returns Prometheus text format
-- =============================================================================
print("")
print("=== Test 3: GET /metrics (Prometheus format) ===")

-- Reset state
_mdata = {}
_output = nil
ngx.header = {}
ngx.var.uri = "/metrics"

-- Preset data
_mdata["req_count"] = 100
_mdata["req_length_sum"] = 5000
_mdata["ip_seen:10.0.0.1"] = true
_mdata["ip_requests:10.0.0.1"] = 60
_mdata["req_length_sum:10.0.0.1"] = 3000
_mdata["ip_seen:10.0.0.2"] = true
_mdata["ip_requests:10.0.0.2"] = 40
_mdata["req_length_sum:10.0.0.2"] = 2000

ok, err = pcall(dofile, "/root/project/simple_openresty/conf/admin_locations.lua")

if err ~= nil and err:find("__exit_called__") then
  -- Expected
elseif not ok then
  print("FAIL - unexpected error: " .. tostring(err))
  os.exit(1)
end

if _output == nil then
  print("FAIL - no output captured from ngx.say")
  os.exit(1)
end

local metrics = _output

-- 验证 Prometheus 格式关键行
assert(metrics:find("# HELP proxy_requests_total"), "FAIL - missing HELP for proxy_requests_total")
assert(metrics:find("# TYPE proxy_requests_total counter"), "FAIL - missing TYPE for proxy_requests_total")
assert(metrics:find("proxy_requests_total 100"), "FAIL - missing counter value 100")
assert(metrics:find("# HELP proxy_request_length_chars_avg"), "FAIL - missing HELP for avg length gauge")
assert(metrics:find("proxy_request_length_chars_avg 50.000"), "FAIL - missing avg length value 50.000")
assert(metrics:find('# TYPE proxy_ip_requests_total counter'), "FAIL - missing TYPE for per-IP counter")
assert(metrics:find('proxy_ip_requests_total{ip="10.0.0.1"} 60'), "FAIL - missing per-IP counter for 10.0.0.1")
assert(metrics:find('proxy_ip_requests_total{ip="10.0.0.2"} 40'), "FAIL - missing per-IP counter for 10.0.0.2")
assert(metrics:find('proxy_ip_request_length_chars_avg{ip="10.0.0.1"} 50.000'), "FAIL - missing per-IP avg for 10.0.0.1")
assert(ngx.header["Content-Type"] == "text/plain; version=0.0.4",
  string.format("FAIL - Content-Type expected text/plain; version=0.0.4, got %s", tostring(ngx.header["Content-Type"])))

print("PASS - all Prometheus format assertions passed")
print("")
print("=== ALL TESTS PASSED ===")
