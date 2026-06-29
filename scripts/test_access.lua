-- scripts/test_access.lua
-- Unit tests for conf/access_by_lua.lua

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

-- Add conf/ to lua path so proxy_utils can be required
package.path = package.path .. ";/root/project/simple_openresty/conf/?.lua"

-- ============================================================
-- Test 1: Normal body — verify request_meta is set correctly
-- ============================================================
print("\n--- access_by_lua: normal body ---")

do
  -- Mock metrics_store and config_store for proxy_utils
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

  local test_body = '{"messages":[{"role":"user","content":"hello"}]}'

  -- Set up ngx mock
  ngx = {
    var = { http_x_forwarded_for = "", remote_addr = "172.17.0.1" },
    req = {
      read_body = function() end,
      get_body_data = function() return test_body end,
      get_headers = function() return {} end,
    },
    ctx = {},
    now = function() return 1700000000.0 end,
    shared = { metrics_store = metrics_mock, config_store = config_mock },
    log = function() end,
  }

  -- Clear proxy_utils from package.loaded so it picks up the new ngx mock
  package.loaded["proxy_utils"] = nil

  -- Run access_by_lua.lua
  dofile("/root/project/simple_openresty/conf/access_by_lua.lua")

  check("request_meta exists", ngx.ctx.request_meta ~= nil, "ngx.ctx.request_meta is nil")
  check("ip is 172.17.0.1", ngx.ctx.request_meta.ip == "172.17.0.1",
    "expected 172.17.0.1, got " .. tostring(ngx.ctx.request_meta.ip))
  check("input_chars matches body length", ngx.ctx.request_meta.input_chars == #test_body,
    "expected " .. #test_body .. ", got " .. tostring(ngx.ctx.request_meta.input_chars))
  check("request_start is set", ngx.ctx.request_meta.request_start == 1700000000.0,
    "expected 1700000000.0, got " .. tostring(ngx.ctx.request_meta.request_start))
end

-- ============================================================
-- Test 2: Empty body — input_chars should be 0
-- ============================================================
print("\n--- access_by_lua: empty body ---")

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

  -- Empty body: get_body_data returns empty string
  ngx = {
    var = { http_x_forwarded_for = "", remote_addr = "10.0.0.5" },
    req = {
      read_body = function() end,
      get_body_data = function() return "" end,
      get_headers = function() return {} end,
    },
    ctx = {},
    now = function() return 1700000001.0 end,
    shared = { metrics_store = metrics_mock, config_store = config_mock },
    log = function() end,
  }

  package.loaded["proxy_utils"] = nil
  dofile("/root/project/simple_openresty/conf/access_by_lua.lua")

  check("request_meta exists (empty body)", ngx.ctx.request_meta ~= nil)
  check("ip is 10.0.0.5", ngx.ctx.request_meta.ip == "10.0.0.5",
    "expected 10.0.0.5, got " .. tostring(ngx.ctx.request_meta.ip))
  check("input_chars is 0 for empty body", ngx.ctx.request_meta.input_chars == 0,
    "expected 0, got " .. tostring(ngx.ctx.request_meta.input_chars))
end

-- ============================================================
-- Test 3: nil body — input_chars should be 0
-- ============================================================
print("\n--- access_by_lua: nil body ---")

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

  -- nil body: get_body_data returns nil
  ngx = {
    var = { http_x_forwarded_for = "", remote_addr = "192.168.1.1" },
    req = {
      read_body = function() end,
      get_body_data = function() return nil end,
      get_headers = function() return {} end,
    },
    ctx = {},
    now = function() return 1700000002.0 end,
    shared = { metrics_store = metrics_mock, config_store = config_mock },
    log = function() end,
  }

  package.loaded["proxy_utils"] = nil
  dofile("/root/project/simple_openresty/conf/access_by_lua.lua")

  check("request_meta exists (nil body)", ngx.ctx.request_meta ~= nil)
  check("input_chars is 0 for nil body", ngx.ctx.request_meta.input_chars == 0,
    "expected 0, got " .. tostring(ngx.ctx.request_meta.input_chars))
end

-- ============================================================
-- Test 4: X-Forwarded-For IP extraction
-- ============================================================
print("\n--- access_by_lua: X-Forwarded-For IP ---")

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
    var = { http_x_forwarded_for = "203.0.113.50, 70.41.3.18", remote_addr = "10.0.0.1" },
    req = {
      read_body = function() end,
      get_body_data = function() return "some body text" end,
      get_headers = function() return {} end,
    },
    ctx = {},
    now = function() return 1700000003.0 end,
    shared = { metrics_store = metrics_mock, config_store = config_mock },
    log = function() end,
  }

  package.loaded["proxy_utils"] = nil
  dofile("/root/project/simple_openresty/conf/access_by_lua.lua")

  check("ip from X-Forwarded-For is 203.0.113.50", ngx.ctx.request_meta.ip == "203.0.113.50",
    "expected 203.0.113.50, got " .. tostring(ngx.ctx.request_meta.ip))
end

-- ============================================================
-- Summary
-- ============================================================
print("\n===============================")
print("Passed: " .. passed .. "  Failed: " .. failed)
if failed == 0 then
  print("=== ALL access_by_lua TESTS PASSED ===")
else
  print("=== SOME TESTS FAILED ===")
  os.exit(1)
end
