-- conf/access_by_lua.lua
-- Request preprocessing hook for the vLLM monitoring proxy.
-- Reads the request body, extracts client IP and input length,
-- and stores metadata in ngx.ctx for consumption by log_by_lua.

local proxy_utils = require("proxy_utils")

ngx.req.read_body()
local body = ngx.req.get_body_data() or ""

local ip = proxy_utils.get_ip()
local input_chars = proxy_utils.extract_request_length(body)

ngx.ctx.request_meta = {
  ip = ip,
  input_chars = input_chars,
  request_start = ngx.now(),
}
