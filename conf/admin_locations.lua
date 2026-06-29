-- conf/admin_locations.lua
-- Admin endpoint handler for /stats.json

local cjson = require "cjson"
local proxy_utils = require "proxy_utils"

if ngx.var.uri == "/stats.json" then
  local snapshot = proxy_utils.collect_snapshot()
  ngx.header["Content-Type"] = "application/json"
  ngx.say(cjson.encode(snapshot))
  return ngx.exit(ngx.status)
else
  ngx.status = 404
  ngx.header["Content-Type"] = "application/json"
  ngx.say(cjson.encode({ error = "unknown endpoint: " .. ngx.var.uri }))
  return ngx.exit(ngx.status)
end
