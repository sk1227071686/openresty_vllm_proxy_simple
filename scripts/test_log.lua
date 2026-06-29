-- scripts/test_log.lua
-- Unit tests for conf/log_by_lua.lua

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

-- Add conf/ to lua path
package.path = package.path .. ";/root/project/simple_openresty/conf/?.lua"

-- ============================================================
-- Test 1: Normal request — ip="10.0.0.1", input_chars=250
-- ============================================================
print("\n--- log_by_lua: normal request ---")

do
  -- Set up metrics mock with tracking data store
  local _mdata = {}
  local metrics_mock = {
    set = function(_, k, v) _mdata[k] = v end,
    get = function(_, k) return _mdata[k] end,
    incr = function(_, k, n, i) _mdata[k] = (_mdata[k] or i or 0) + (n or 1); return _mdata[k] end,
    get_keys = function(_) local t={} for k in pairs(_mdata) do table.insert(t, k) end return t end,
    flush_all = function() _mdata = {} end,
  }
  local config_mock = {
    set = function(_, k, v) end,
    get = function(_, k) return nil end,
  }

  ngx = {
    ctx = {
      request_meta = {
        ip = "10.0.0.1",
        input_chars = 250,
        request_start = 1700000000.0,
      }
    },
    shared = { metrics_store = metrics_mock, config_store = config_mock },
    log = function() end,
    var = { http_x_forwarded_for = "", remote_addr = "10.0.0.1" },
    req = { get_headers = function() return {} end },
    now = function() return 1700000001.0 end,
  }

  -- Clear proxy_utils from package.loaded so it picks up the new ngx mock
  package.loaded["proxy_utils"] = nil

  -- Run log_by_lua.lua
  dofile("/root/project/simple_openresty/conf/log_by_lua.lua")

  check("req_count == 1", _mdata["req_count"] == 1,
    "expected 1, got " .. tostring(_mdata["req_count"]))
  check("ip_requests:10.0.0.1 == 1", _mdata["ip_requests:10.0.0.1"] == 1,
    "expected 1, got " .. tostring(_mdata["ip_requests:10.0.0.1"]))
  check("req_length_sum == 250", _mdata["req_length_sum"] == 250,
    "expected 250, got " .. tostring(_mdata["req_length_sum"]))
  check("req_length_sum:10.0.0.1 == 250", _mdata["req_length_sum:10.0.0.1"] == 250,
    "expected 250, got " .. tostring(_mdata["req_length_sum:10.0.0.1"]))
  check("ip_seen:10.0.0.1 == 1", _mdata["ip_seen:10.0.0.1"] == 1,
    "expected 1, got " .. tostring(_mdata["ip_seen:10.0.0.1"]))
end

-- ============================================================
-- Test 2: Different IP — sets new ip_seen, increments req_count
-- ============================================================
print("\n--- log_by_lua: second IP ---")

do
  local _mdata = {}
  local metrics_mock = {
    set = function(_, k, v) _mdata[k] = v end,
    get = function(_, k) return _mdata[k] end,
    incr = function(_, k, n, i) _mdata[k] = (_mdata[k] or i or 0) + (n or 1); return _mdata[k] end,
    get_keys = function(_) local t={} for k in pairs(_mdata) do table.insert(t, k) end return t end,
    flush_all = function() _mdata = {} end,
  }
  local config_mock = {
    set = function(_, k, v) end,
    get = function(_, k) return nil end,
  }

  ngx = {
    ctx = {
      request_meta = {
        ip = "10.0.0.2",
        input_chars = 100,
        request_start = 1700000002.0,
      }
    },
    shared = { metrics_store = metrics_mock, config_store = config_mock },
    log = function() end,
    var = { http_x_forwarded_for = "", remote_addr = "10.0.0.2" },
    req = { get_headers = function() return {} end },
    now = function() return 1700000003.0 end,
  }

  package.loaded["proxy_utils"] = nil
  dofile("/root/project/simple_openresty/conf/log_by_lua.lua")

  check("req_count == 1", _mdata["req_count"] == 1,
    "expected 1, got " .. tostring(_mdata["req_count"]))
  check("ip_requests:10.0.0.2 == 1", _mdata["ip_requests:10.0.0.2"] == 1,
    "expected 1, got " .. tostring(_mdata["ip_requests:10.0.0.2"]))
  check("req_length_sum == 100", _mdata["req_length_sum"] == 100,
    "expected 100, got " .. tostring(_mdata["req_length_sum"]))
  check("req_length_sum:10.0.0.2 == 100", _mdata["req_length_sum:10.0.0.2"] == 100,
    "expected 100, got " .. tostring(_mdata["req_length_sum:10.0.0.2"]))
  check("ip_seen:10.0.0.2 == 1", _mdata["ip_seen:10.0.0.2"] == 1,
    "expected 1, got " .. tostring(_mdata["ip_seen:10.0.0.2"]))
  -- Ensure first IP's data is NOT set (separate mock instance)
  check("ip_seen:10.0.0.1 is not set (different mock scope)", _mdata["ip_seen:10.0.0.1"] == nil,
    "expected nil, got " .. tostring(_mdata["ip_seen:10.0.0.1"]))
end

-- ============================================================
-- Test 3: request_meta is nil — should not error
-- ============================================================
print("\n--- log_by_lua: nil request_meta ---")

do
  local _mdata = {}
  local metrics_mock = {
    set = function(_, k, v) _mdata[k] = v end,
    get = function(_, k) return _mdata[k] end,
    incr = function(_, k, n, i) _mdata[k] = (_mdata[k] or i or 0) + (n or 1); return _mdata[k] end,
    get_keys = function(_) local t={} for k in pairs(_mdata) do table.insert(t, k) end return t end,
    flush_all = function() _mdata = {} end,
  }
  local config_mock = {
    set = function(_, k, v) end,
    get = function(_, k) return nil end,
  }

  ngx = {
    ctx = {},
    shared = { metrics_store = metrics_mock, config_store = config_mock },
    log = function() end,
    var = { http_x_forwarded_for = "", remote_addr = "10.0.0.1" },
    req = { get_headers = function() return {} end },
    now = function() return 1700000004.0 end,
  }

  package.loaded["proxy_utils"] = nil
  dofile("/root/project/simple_openresty/conf/log_by_lua.lua")

  check("no error with nil request_meta", true)
  check("no metrics written when request_meta is nil",
    _mdata["req_count"] == nil,
    "expected nil, got " .. tostring(_mdata["req_count"]))
end

-- ============================================================
-- Test 4: input_chars == 0 — should NOT incr req_length_sum
-- ============================================================
print("\n--- log_by_lua: zero input_chars ---")

do
  local _mdata = {}
  local metrics_mock = {
    set = function(_, k, v) _mdata[k] = v end,
    get = function(_, k) return _mdata[k] end,
    incr = function(_, k, n, i) _mdata[k] = (_mdata[k] or i or 0) + (n or 1); return _mdata[k] end,
    get_keys = function(_) local t={} for k in pairs(_mdata) do table.insert(t, k) end return t end,
    flush_all = function() _mdata = {} end,
  }
  local config_mock = {
    set = function(_, k, v) end,
    get = function(_, k) return nil end,
  }

  ngx = {
    ctx = {
      request_meta = {
        ip = "10.0.0.3",
        input_chars = 0,
        request_start = 1700000005.0,
      }
    },
    shared = { metrics_store = metrics_mock, config_store = config_mock },
    log = function() end,
    var = { http_x_forwarded_for = "", remote_addr = "10.0.0.3" },
    req = { get_headers = function() return {} end },
    now = function() return 1700000006.0 end,
  }

  package.loaded["proxy_utils"] = nil
  dofile("/root/project/simple_openresty/conf/log_by_lua.lua")

  check("req_count == 1", _mdata["req_count"] == 1,
    "expected 1, got " .. tostring(_mdata["req_count"]))
  check("ip_requests:10.0.0.3 == 1", _mdata["ip_requests:10.0.0.3"] == 1)
  check("req_length_sum NOT set when input_chars=0", _mdata["req_length_sum"] == nil,
    "expected nil, got " .. tostring(_mdata["req_length_sum"]))
  check("req_length_sum:10.0.0.3 NOT set when input_chars=0", _mdata["req_length_sum:10.0.0.3"] == nil,
    "expected nil, got " .. tostring(_mdata["req_length_sum:10.0.0.3"]))
  check("ip_seen:10.0.0.3 == 1", _mdata["ip_seen:10.0.0.3"] == 1)
end

-- ============================================================
-- Test 5: Duplicate IP — ip_seen already set, should not overwrite
-- ============================================================
print("\n--- log_by_lua: duplicate IP ---")

do
  local _mdata = {}
  local metrics_mock = {
    set = function(_, k, v) _mdata[k] = v end,
    get = function(_, k) return _mdata[k] end,
    incr = function(_, k, n, i) _mdata[k] = (_mdata[k] or i or 0) + (n or 1); return _mdata[k] end,
    get_keys = function(_) local t={} for k in pairs(_mdata) do table.insert(t, k) end return t end,
    flush_all = function() _mdata = {} end,
  }
  local config_mock = {
    set = function(_, k, v) end,
    get = function(_, k) return nil end,
  }

  ngx = {
    ctx = {
      request_meta = {
        ip = "10.0.0.1",
        input_chars = 50,
        request_start = 1700000007.0,
      }
    },
    shared = { metrics_store = metrics_mock, config_store = config_mock },
    log = function() end,
    var = { http_x_forwarded_for = "", remote_addr = "10.0.0.1" },
    req = { get_headers = function() return {} end },
    now = function() return 1700000008.0 end,
  }

  package.loaded["proxy_utils"] = nil

  -- First request: sets ip_seen
  dofile("/root/project/simple_openresty/conf/log_by_lua.lua")

  check("after first request: req_count == 1", _mdata["req_count"] == 1)
  check("after first request: ip_seen:10.0.0.1 == 1", _mdata["ip_seen:10.0.0.1"] == 1)

  -- Second request from same IP
  ngx.ctx.request_meta.input_chars = 75
  dofile("/root/project/simple_openresty/conf/log_by_lua.lua")

  check("after second request: req_count == 2", _mdata["req_count"] == 2,
    "expected 2, got " .. tostring(_mdata["req_count"]))
  check("after second request: ip_requests:10.0.0.1 == 2", _mdata["ip_requests:10.0.0.1"] == 2,
    "expected 2, got " .. tostring(_mdata["ip_requests:10.0.0.1"]))
  check("after second request: req_length_sum == 125", _mdata["req_length_sum"] == 125,
    "expected 125, got " .. tostring(_mdata["req_length_sum"]))
  check("after second request: ip_seen:10.0.0.1 still == 1 (dedup)", _mdata["ip_seen:10.0.0.1"] == 1,
    "expected 1, got " .. tostring(_mdata["ip_seen:10.0.0.1"]))
end

-- ============================================================
-- Summary
-- ============================================================
print("\n===============================")
print("Passed: " .. passed .. "  Failed: " .. failed)
if failed == 0 then
  print("=== ALL log_by_lua TESTS PASSED ===")
else
  print("=== SOME TESTS FAILED ===")
  os.exit(1)
end
