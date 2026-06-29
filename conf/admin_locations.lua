-- conf/admin_locations.lua
-- Admin endpoint handler for /stats.json and /metrics (Prometheus format)

local cjson = require "cjson"
local proxy_utils = require "proxy_utils"

local uri = ngx.var.uri
local method = ngx.var.request_method

-- ============================================================
-- GET /stats.json — JSON 实时快照
-- ============================================================
if uri == "/stats.json" then
  local snapshot = proxy_utils.collect_snapshot()
  ngx.header["Content-Type"] = "application/json"
  ngx.say(cjson.encode(snapshot))
  return ngx.exit(ngx.status)
end

-- ============================================================
-- GET /metrics — Prometheus 文本格式
-- ============================================================
if uri == "/metrics" then
  local snapshot = proxy_utils.collect_snapshot()
  local lines = {}

  local function add_line(line)
    table.insert(lines, line)
  end

  -- 总请求数
  add_line("# HELP proxy_requests_total Total requests since start")
  add_line("# TYPE proxy_requests_total counter")
  add_line(string.format("proxy_requests_total %d", snapshot.total_requests))

  -- 平均请求长度
  add_line("# HELP proxy_request_length_chars_avg Average request body length in chars")
  add_line("# TYPE proxy_request_length_chars_avg gauge")
  add_line(string.format("proxy_request_length_chars_avg %.3f", snapshot.avg_request_length_chars))

  -- 按 IP 请求数
  add_line("# HELP proxy_ip_requests_total Requests per IP")
  add_line("# TYPE proxy_ip_requests_total counter")
  for ip, cnt in pairs(snapshot.per_ip_requests) do
    local safe_ip = ip:gsub('"', '\\"')
    add_line(string.format('proxy_ip_requests_total{ip="%s"} %d', safe_ip, cnt))
  end

  -- 按 IP 平均请求长度
  add_line("# HELP proxy_ip_request_length_chars_avg Average request length per IP")
  add_line("# TYPE proxy_ip_request_length_chars_avg gauge")
  for ip, avg in pairs(snapshot.per_ip_avg_length_chars) do
    local safe_ip = ip:gsub('"', '\\"')
    add_line(string.format('proxy_ip_request_length_chars_avg{ip="%s"} %.3f', safe_ip, avg))
  end

  ngx.header["Content-Type"] = "text/plain; version=0.0.4"
  ngx.say(table.concat(lines, "\n") .. "\n")
  return ngx.exit(ngx.status)
end

-- ============================================================
-- 未知端点
-- ============================================================
ngx.status = 404
ngx.header["Content-Type"] = "application/json"
ngx.say(cjson.encode({ error = "unknown endpoint: " .. uri }))
return ngx.exit(ngx.status)
