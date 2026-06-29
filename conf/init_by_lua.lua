-- conf/init_by_lua.lua
-- Master process startup init.
-- Runs once when the OpenResty master process starts. Ensures required
-- directories exist, loads and caches proxy_utils in package.loaded,
-- and initializes the shared metrics store.

-- 1. Ensure required directories exist.
os.execute("mkdir -p /var/lib/openresty/stats")
os.execute("mkdir -p /var/log/openresty")

-- 2. Load proxy_utils and register it in package.loaded.
-- require() sets package.loaded["proxy_utils"] automatically, but we
-- make this explicit and repeatable.
package.loaded["proxy_utils"] = nil  -- clear any stale entry
local proxy_utils = require("proxy_utils")
package.loaded["proxy_utils"] = proxy_utils

-- 3. Flush and reinitialize ngx.shared.metrics_store.
local metrics_store = ngx.shared.metrics_store
if metrics_store then
  metrics_store:flush_all()
  metrics_store:set("req_count", 0)
  metrics_store:set("req_length_sum", 0)
end

-- 4. Log startup.
ngx.log(ngx.INFO, "init_by_lua: stats dirs ensured, proxy_utils loaded, metrics_store initialized")
