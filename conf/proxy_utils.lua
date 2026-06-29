-- conf/proxy_utils.lua
-- Public utility functions for the vLLM monitoring proxy.
-- Loaded once by init_by_lua and cached in package.loaded for all workers.

local cjson = require "cjson"

local CONFIG_DEFAULTS = {
  persist_interval_sec = 60,
  stats_dir = "/var/lib/openresty/stats",
}

--- Read a config value from ngx.shared.config_store, falling back to CONFIG_DEFAULTS.
-- @param key   string  config key
-- @param default  any  explicit default (overrides CONFIG_DEFAULTS when provided)
-- @return any
local function get_config(key, default)
  local config_store = ngx.shared.config_store
  if config_store then
    local val = config_store:get(key)
    if val ~= nil then
      return val
    end
  end
  return default or CONFIG_DEFAULTS[key]
end

--- Determine the client IP with priority:
--   1. X-Forwarded-For leftmost entry
--   2. X-User-Id header
--   3. ngx.var.remote_addr
-- @return string
local function get_ip()
  local xff = ngx.var.http_x_forwarded_for or ""
  if #xff > 0 then
    local first_ip = xff:match("^%s*([%d%.]+)")
    if first_ip and #first_ip > 0 then
      return first_ip
    end
  end
  local user_id = ngx.req.get_headers()["X-User-Id"]
  if user_id and #user_id > 0 then
    return user_id
  end
  return ngx.var.remote_addr or "unknown"
end

--- Return the character length of a request body.
-- @param body  string|nil
-- @return number  (0 for nil or empty)
local function extract_request_length(body)
  if not body then return 0 end
  return #body
end

--- Collect a full snapshot of current metrics from ngx.shared.metrics_store.
-- Uses "ip_seen:<ip>" keys to enumerate known IPs.
-- @return table  { total_requests, avg_request_length_chars, per_ip_requests, per_ip_avg_length_chars }
local function collect_snapshot()
  local metrics_store = ngx.shared.metrics_store
  local req_count = metrics_store:get("req_count") or 0
  local req_length_sum = metrics_store:get("req_length_sum") or 0

  local per_ip_requests = {}
  local per_ip_avg_length_chars = {}

  local keys = metrics_store:get_keys(0)
  for _, key in ipairs(keys) do
    local ip = key:match("^ip_seen:(.+)$")
    if ip then
      local ip_reqs = metrics_store:get("ip_requests:" .. ip) or 0
      local ip_len = metrics_store:get("req_length_sum:" .. ip) or 0
      per_ip_requests[ip] = ip_reqs
      if ip_reqs > 0 then
        per_ip_avg_length_chars[ip] = ip_len / ip_reqs
      else
        per_ip_avg_length_chars[ip] = 0
      end
    end
  end

  return {
    total_requests = req_count,
    avg_request_length_chars = (req_count > 0) and (req_length_sum / req_count) or 0,
    per_ip_requests = per_ip_requests,
    per_ip_avg_length_chars = per_ip_avg_length_chars,
  }
end

--- Atomically write a snapshot to a JSON file via tmp+rename.
-- @param snapshot   table   output of collect_snapshot
-- @param stats_dir  string  directory for the stats file
-- @return boolean  true on success, false on failure
local function persist_snapshot(snapshot, stats_dir)
  local date = os.date("%Y-%m-%d")
  local payload = {
    date = date,
    since_start = snapshot,
    config = {
      persist_interval_sec = tonumber(get_config("persist_interval_sec")),
      stats_dir = get_config("stats_dir"),
    },
    collected_at = os.date("!%Y-%m-%dT%H:%M:%SZ"),
  }
  local json_str = cjson.encode(payload)

  local tmp_path   = stats_dir .. "/stats_" .. date .. ".json.tmp"
  local final_path = stats_dir .. "/stats_" .. date .. ".json"

  local f, err = io.open(tmp_path, "w")
  if not f then
    ngx.log(ngx.ERR, "persist_snapshot: cannot open ", tmp_path, " for writing: ", err or "unknown")
    return false
  end
  f:write(json_str)
  f:flush()
  f:close()

  local ok, ren_err = os.rename(tmp_path, final_path)
  if not ok then
    ngx.log(ngx.ERR, "persist_snapshot: rename failed: ", ren_err or "unknown")
    return false
  end

  return true
end

return {
  CONFIG_DEFAULTS = CONFIG_DEFAULTS,
  get_config = get_config,
  get_ip = get_ip,
  extract_request_length = extract_request_length,
  collect_snapshot = collect_snapshot,
  persist_snapshot = persist_snapshot,
}
