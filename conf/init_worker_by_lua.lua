-- conf/init_worker_by_lua.lua
-- Worker process startup init.
-- Runs once for each OpenResty worker process. Sets up periodic stats
-- persistence via ngx.timer.every on worker 0.

-- 1. Get proxy_utils from package.loaded (loaded by init_by_lua).
local proxy_utils = package.loaded["proxy_utils"]
if not proxy_utils then
  -- Fallback: load it directly if somehow not cached
  proxy_utils = require("proxy_utils")
  package.loaded["proxy_utils"] = proxy_utils
end

-- 2. Get stats_dir and persist_interval from config.
local stats_dir = proxy_utils.get_config("stats_dir")
local persist_interval = proxy_utils.get_config("persist_interval_sec")

-- 3. Ensure stats_dir exists.
if stats_dir then
  os.execute("mkdir -p " .. stats_dir)
end

-- 4. Define persist_stats() function.
local function persist_stats()
  local snapshot = proxy_utils.collect_snapshot()
  proxy_utils.persist_snapshot(snapshot, stats_dir)
end

-- 5. On worker 0: persist immediately + set up periodic timer.
if ngx.worker.id() == 0 then
  persist_stats()
  ngx.timer.every(persist_interval, persist_stats)
  ngx.log(ngx.INFO, "init_worker_by_lua: worker 0 stats persistence started (interval=" .. tostring(persist_interval) .. "s)")
end
