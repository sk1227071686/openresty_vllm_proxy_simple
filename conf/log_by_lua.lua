-- conf/log_by_lua.lua
-- Request completion hook for the vLLM monitoring proxy.
-- Reads request_meta set by access_by_lua and increments metrics
-- in the shared dict. Runs in the log phase — no response effect.

local request_meta = ngx.ctx.request_meta
if not request_meta then
  return
end

local ip = request_meta.ip
local input_chars = request_meta.input_chars

local metrics_store = ngx.shared.metrics_store

metrics_store:incr("req_count", 1, 0)
metrics_store:incr("ip_requests:" .. ip, 1, 0)

if input_chars > 0 then
  metrics_store:incr("req_length_sum", input_chars, 0)
  metrics_store:incr("req_length_sum:" .. ip, input_chars, 0)
end

if not metrics_store:get("ip_seen:" .. ip) then
  metrics_store:set("ip_seen:" .. ip, 1)
end
