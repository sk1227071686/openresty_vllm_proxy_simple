# vLLM 监控代理实现计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 构建一个 OpenResty + Lua 的纯监控代理，对 vLLM 推理后端进行零侵入的实时请求统计与定期落盘。

**Architecture:** 模块化 Lua 拆分（init_by_lua / init_worker_by_lua / access_by_lua / log_by_lua / admin_locations），所有指标存入单个 `metrics_store` shared dict；worker 0 定时器每 60s 原子写入 JSON 文件。测试三层：Lua 单元测试（`resty` 直接跑）+ nginx.conf 静态校验（Python `re`）+ 集成验收（curl + JSON 断言）。

**Tech Stack:** OpenResty 1.27+ / Lua 5.1 (luajit) / cjson / resty / Python 3.10+ (pytest, 仅配置校验和集成验收)

## Global Constraints

- 纯 OpenResty + Lua，零外部依赖
- 不做任何拦截/限流/AIMD/熔断
- 上游 vLLM 使用 OpenAI 兼容格式
- 落盘间隔默认 60s，可配置
- 落盘路径默认 `/var/lib/openresty/stats/`，可配置
- 所有 TDD 测试必须在 `resty` 或 `pytest` 下可执行

---

## Task 1: 项目脚手架 + 目录结构

**Files:**
- Create: `simple_openresty/conf/` (directory)
- Create: `simple_openresty/stats/.gitkeep`
- Create: `simple_openresty/logs/.gitkeep`
- Create: `simple_openresty/scripts/` (directory)

**Interfaces:** 无外部依赖，仅建立目录。

- [ ] **Step 1: 创建目录结构**

```bash
mkdir -p /root/project/simple_openresty/{conf,stats,logs,scripts}
touch /root/project/simple_openresty/stats/.gitkeep
touch /root/project/simple_openresty/logs/.gitkeep
```

- [ ] **Step 2: 验证目录**

```bash
ls -la /root/project/simple_openresty/conf/
ls -la /root/project/simple_openresty/stats/
ls -la /root/project/simple_openresty/logs/
ls -la /root/project/simple_openresty/scripts/
```

Expected: 四个目录均存在，.gitkeep 文件存在。

- [ ] **Step 3: Commit**

```bash
cd /root/project/simple_openresty && git add -A && git commit -m "chore: create project directory structure"
```

---

## Task 2: `conf/proxy_utils.lua` — 公共工具模块

**Files:**
- Create: `simple_openresty/conf/proxy_utils.lua`
- Test: `simple_openresty/scripts/test_proxy_utils.lua`

**Interfaces:**
- Consumes: 无
- Produces:
  - `proxy_utils.get_ip()` → 返回 client_ip 字符串
  - `proxy_utils.extract_request_length(body)` → 返回 integer 字符数
  - `proxy_utils.get_config(key, default)` → 返回配置值
  - `proxy_utils.collect_snapshot()` → 返回完整 metrics snapshot table
  - `proxy_utils.persist_snapshot(snapshot, stats_dir)` → 原子写入 JSON 文件
  - `CONFIG_DEFAULTS` table: `{ persist_interval_sec = 60, stats_dir = "/var/lib/openresty/stats" }`

- [ ] **Step 1: 写失败测试**

创建 `simple_openresty/scripts/test_proxy_utils.lua`：

```lua
-- 测试 proxy_utils 模块
local proxy_utils = require("proxy_utils")

-- 测试 extract_request_length
do
  -- 正常 body
  local len = proxy_utils.extract_request_length('{"messages":[{"role":"user","content":"hello"}]}')
  assert(len == 37, "expected 37, got " .. tostring(len))

  -- 空 body
  local len2 = proxy_utils.extract_request_length("")
  assert(len2 == 0, "expected 0 for empty body, got " .. tostring(len2))

  -- nil body
  local len3 = proxy_utils.extract_request_length(nil)
  assert(len3 == 0, "expected 0 for nil body, got " .. tostring(len3))

  print("PASS: extract_request_length tests")
end

-- 测试 get_config 默认值
do
  local interval = proxy_utils.get_config("persist_interval_sec")
  assert(interval == 60, "expected default 60, got " .. tostring(interval))

  local dir = proxy_utils.get_config("stats_dir")
  assert(dir == "/var/lib/openresty/stats", "expected default stats_dir, got " .. tostring(dir))

  print("PASS: get_config default values")
end

-- 测试 collect_snapshot 结构
do
  -- 需要先设置一些 metrics
  local metrics_store = ngx.shared.metrics_store
  metrics_store:set("req_count", 10)
  metrics_store:set("req_length_sum", 5000)
  metrics_store:set("ip_requests:10.0.0.1", 7)
  metrics_store:set("req_length_sum:10.0.0.1", 3500)
  metrics_store:set("ip_seen:10.0.0.1", 1)
  metrics_store:set("ip_requests:10.0.0.2", 3)
  metrics_store:set("req_length_sum:10.0.0.2", 1500)
  metrics_store:set("ip_seen:10.0.0.2", 1)

  local snapshot = proxy_utils.collect_snapshot()
  assert(snapshot.total_requests == 10, "total_requests expected 10")
  assert(snapshot.avg_request_length_chars == 500.0, "avg expected 500.0")
  assert(snapshot.per_ip_requests["10.0.0.1"] == 7, "ip1 requests expected 7")
  assert(snapshot.per_ip_requests["10.0.0.2"] == 3, "ip2 requests expected 3")
  assert(snapshot.per_ip_avg_length_chars["10.0.0.1"] == 500.0, "ip1 avg expected 500.0")
  assert(snapshot.per_ip_avg_length_chars["10.0.0.2"] == 500.0, "ip2 avg expected 500.0")

  print("PASS: collect_snapshot structure and calculations")
end

-- 测试 persist_snapshot 原子写入
do
  local snapshot = {
    date = "2026-06-29",
    total_requests = 1,
    avg_request_length_chars = 100.0,
    per_ip_requests = {},
    per_ip_avg_length_chars = {},
  }
  local stats_dir = "/tmp/test_openresty_stats"
  os.execute("mkdir -p " .. stats_dir)

  proxy_utils.persist_snapshot(snapshot, stats_dir)

  local f = io.open(stats_dir .. "/stats_2026-06-29.json", "r")
  assert(f ~= nil, "persisted file not found")
  local content = f:read("*a")
  f:close()
  local decoded = cjson.decode(content)
  assert(decoded.total_requests == 1, "persisted total_requests mismatch")

  os.execute("rm -rf " .. stats_dir)
  print("PASS: persist_snapshot atomic write")
end

print("\n=== ALL proxy_utils TESTS PASSED ===")
```

- [ ] **Step 2: 运行测试验证失败**

```bash
cd /root/project/simple_openresty && resty scripts/test_proxy_utils.lua
```

Expected: 报错 `module 'proxy_utils' not found`（因为还没创建）

- [ ] **Step 3: 实现 `conf/proxy_utils.lua`**

```lua
-- conf/proxy_utils.lua
-- 公共工具函数，被其他模块通过 require("proxy_utils") 使用
-- 注意：init_by_lua 阶段把此模块放到 package.loaded，后续钩子无需重复 require

local cjson = require "cjson"

local CONFIG_DEFAULTS = {
  persist_interval_sec = 60,
  stats_dir = "/var/lib/openresty/stats",
}

local function get_config(key, default)
  local config_store = ngx.shared.config_store
  if not config_store then
    return default or CONFIG_DEFAULTS[key]
  end
  local val = config_store:get(key)
  if val ~= nil then
    return val
  end
  return default or CONFIG_DEFAULTS[key]
end

local function get_ip()
  -- 优先级：X-Forwarded-For 最左 → X-User-Id → remote_addr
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

local function extract_request_length(body)
  if not body then return 0 end
  return #body
end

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

local function persist_snapshot(snapshot, stats_dir)
  local date = os.date("%Y-%m-%d")
  local json_str = cjson.encode({
    date = date,
    since_start = snapshot,
    config = {
      persist_interval_sec = tonumber(get_config("persist_interval_sec")),
      stats_dir = get_config("stats_dir"),
    },
    collected_at = os.date("!%Y-%m-%dT%H:%M:%SZ"),
  })
  local tmp_path = stats_dir .. "/stats_" .. date .. ".json.tmp"
  local final_path = stats_dir .. "/stats_" .. date .. ".json"
  local f = io.open(tmp_path, "w")
  if not f then
    ngx.log(ngx.ERR, "cannot open " .. tmp_path .. " for writing")
    return false
  end
  f:write(json_str)
  f:flush()
  f:close()
  local ok, err = os.rename(tmp_path, final_path)
  if not ok then
    ngx.log(ngx.ERR, "rename failed: " .. (err or "unknown"))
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
```

- [ ] **Step 4: 运行测试验证通过**

```bash
cd /root/project/simple_openresty && resty scripts/test_proxy_utils.lua
```

Expected: 所有 `PASS:` 行打印，末尾 `=== ALL proxy_utils TESTS PASSED ===`

- [ ] **Step 5: Commit**

```bash
cd /root/project/simple_openresty && git add conf/proxy_utils.lua scripts/test_proxy_utils.lua && git commit -m "feat: add proxy_utils module with unit tests"
```

---

## Task 3: `conf/init_by_lua.lua` — Master 初始化

**Files:**
- Create: `simple_openresty/conf/init_by_lua.lua`
- Test: `simple_openresty/scripts/test_init_by_lua.lua`

**Interfaces:**
- Consumes: `proxy_utils` (本模块返回并注册到 package.loaded)
- Produces: `package.loaded["proxy_utils"]` 表（供后续钩子直接使用）

- [ ] **Step 1: 写失败测试**

```lua
-- scripts/test_init_by_lua.lua
-- 验证 init_by_lua 正确加载 proxy_utils 并初始化 shared dict

-- 模拟 init_by_lua 执行
package.loaded["proxy_utils"] = nil  -- 清除缓存
dofile("/root/project/simple_openresty/conf/init_by_lua.lua")

local utils = package.loaded["proxy_utils"]
assert(utils ~= nil, "proxy_utils should be registered in package.loaded")
assert(type(utils.get_ip) == "function", "proxy_utils.get_ip should be a function")
assert(type(utils.collect_snapshot) == "function", "proxy_utils.collect_snapshot should be a function")
assert(type(utils.CONFIG_DEFAULTS) == "table", "CONFIG_DEFAULTS should be a table")
assert(utils.CONFIG_DEFAULTS.persist_interval_sec == 60, "default persist_interval_sec should be 60")

-- 验证 shared dict 存在
local metrics_store = ngx.shared.metrics_store
assert(metrics_store ~= nil, "metrics_store should exist")

print("PASS: init_by_lua.lua tests")
print("\n=== INIT_BY_LUA TESTS PASSED ===")
```

- [ ] **Step 2: 运行测试验证失败**

```bash
cd /root/project/simple_openresty && resty scripts/test_init_by_lua.lua
```

Expected: 报错 `proxy_utils not found` 或 `module 'init_by_lua' not found`

- [ ] **Step 3: 实现 `conf/init_by_lua.lua`**

```lua
-- conf/init_by_lua.lua
-- Master 进程启动时执行一次
-- 1. 确保 stats 目录存在
-- 2. 初始化 shared dict
-- 3. 注册 proxy_utils 到 package.loaded

local cjson = require "cjson"

-- 确保目录存在
os.execute("mkdir -p /var/lib/openresty/stats")
os.execute("mkdir -p /var/log/openresty")

-- 加载并缓存 proxy_utils 模块
package.loaded["proxy_utils"] = nil  -- 清除旧缓存
local proxy_utils = require("proxy_utils")
package.loaded["proxy_utils"] = proxy_utils

-- 初始化/清理 shared dict（重启时清零）
local metrics_store = ngx.shared.metrics_store
metrics_store:flush_all()
metrics_store:set("req_count", 0)
metrics_store:set("req_length_sum", 0)

ngx.log(ngx.INFO, "vllm-monitor proxy initialized, metrics_store flushed")
```

- [ ] **Step 4: 运行测试验证通过**

```bash
cd /root/project/simple_openresty && resty scripts/test_init_by_lua.lua
```

Expected: `PASS: init_by_lua.lua tests`

- [ ] **Step 5: Commit**

```bash
cd /root/project/simple_openresty && git add conf/init_by_lua.lua scripts/test_init_by_lua.lua && git commit -m "feat: add init_by_lua master initialization"
```

---

## Task 4: `conf/init_worker_by_lua.lua` — Worker 初始化 + 落盘定时器

**Files:**
- Create: `simple_openresty/conf/init_worker_by_lua.lua`
- Test: `simple_openresty/scripts/test_init_worker.lua`

**Interfaces:**
- Consumes: `package.loaded["proxy_utils"]` (collect_snapshot, persist_snapshot, get_config)
- Produces: 无（副作用：启动定时器）

- [ ] **Step 1: 写失败测试**

```lua
-- scripts/test_init_worker.lua
-- 验证 persist_stats 函数正确调用 collect + persist

local proxy_utils = package.loaded["proxy_utils"]
assert(proxy_utils ~= nil, "proxy_utils must be loaded")

-- 模拟 metrics_store 数据
local metrics_store = ngx.shared.metrics_store
metrics_store:set("req_count", 5)
metrics_store:set("req_length_sum", 1000)
metrics_store:set("ip_requests:192.168.1.1", 5)
metrics_store:set("req_length_sum:192.168.1.1", 1000)
metrics_store:set("ip_seen:192.168.1.1", 1)

-- 测试 collect_snapshot
local snapshot = proxy_utils.collect_snapshot()
assert(snapshot.total_requests == 5, "total_requests expected 5, got " .. tostring(snapshot.total_requests))
assert(snapshot.avg_request_length_chars == 200.0, "avg expected 200.0, got " .. tostring(snapshot.avg_request_length_chars))

-- 测试 persist_snapshot 写入
local test_dir = "/tmp/test_openresty_worker_stats"
os.execute("mkdir -p " .. test_dir)
local ok = proxy_utils.persist_snapshot(snapshot, test_dir)
assert(ok == true, "persist_snapshot should return true")

local f = io.open(test_dir .. "/stats_" .. os.date("%Y-%m-%d") .. ".json", "r")
assert(f ~= nil, "persisted JSON file should exist")
local content = f:read("*a")
f:close()
local decoded = cjson.decode(content)
assert(decoded.since_start.total_requests == 5, "decoded total_requests mismatch")
assert(decoded.date == os.date("%Y-%m-%d"), "decoded date mismatch")
assert(decoded.collected_at ~= nil, "collected_at should be set")

os.execute("rm -rf " .. test_dir)
print("PASS: init_worker.lua persist tests")
print("\n=== INIT_WORKER TESTS PASSED ===")
```

- [ ] **Step 2: 运行测试验证失败**

```bash
cd /root/project/simple_openresty && resty scripts/test_init_worker.lua
```

Expected: 报错 `proxy_utils must be loaded`（因为 init_by_lua 没在测试环境执行）

- [ ] **Step 3: 实现 `conf/init_worker_by_lua.lua`**

```lua
-- conf/init_worker_by_lua.lua
-- 每个 worker 进程启动时执行
-- worker 0 启动落盘定时器

local proxy_utils = package.loaded["proxy_utils"]
local cjson = require "cjson"

local stats_dir = proxy_utils.get_config("stats_dir")
local persist_interval = tonumber(proxy_utils.get_config("persist_interval_sec"))

-- 确保 stats 目录存在
os.execute("mkdir -p " .. stats_dir)

-- 落盘函数
local function persist_stats()
  local snapshot = proxy_utils.collect_snapshot()
  local ok = proxy_utils.persist_snapshot(snapshot, stats_dir)
  if ok then
    ngx.log(ngx.INFO, "stats persisted to " .. stats_dir)
  end
end

-- worker 0 启动定时器
if ngx.worker.id() == 0 then
  -- 启动时先落盘一次
  persist_stats()
  -- 定期落盘
  ngx.timer.every(persist_interval, persist_stats)
  ngx.log(ngx.INFO, "stats persistence timer started, interval=" .. persist_interval .. "s")
end
```

- [ ] **Step 4: 运行测试验证通过**

```bash
cd /root/project/simple_openresty && resty scripts/test_init_worker.lua
```

Expected: `PASS: init_worker.lua persist tests`

- [ ] **Step 5: Commit**

```bash
cd /root/project/simple_openresty && git add conf/init_worker_by_lua.lua scripts/test_init_worker.lua && git commit -m "feat: add init_worker with periodic stats persistence"
```

---

## Task 5: `conf/access_by_lua.lua` — 请求元数据收集

**Files:**
- Create: `simple_openresty/conf/access_by_lua.lua`
- Test: `simple_openresty/scripts/test_access.lua`

**Interfaces:**
- Consumes: `package.loaded["proxy_utils"]` (get_ip, extract_request_length)
- Produces: 写入 `ngx.ctx.request_meta` = { ip, input_chars, request_start }

- [ ] **Step 1: 写失败测试**

```lua
-- scripts/test_access.lua
-- 验证 access_by_lua 正确提取 IP 和请求长度

local proxy_utils = package.loaded["proxy_utils"]
assert(proxy_utils ~= nil, "proxy_utils must be loaded")

-- 测试 extract_request_length
do
  local body = '{"messages":[{"role":"user","content":"test message"}]}'
  local len = proxy_utils.extract_request_length(body)
  assert(len == #body, "extract_request_length should return #body")
  print("PASS: extract_request_length")
end

-- 测试 IP 提取逻辑（通过模拟 ngx.var）
do
  -- 模拟 X-Forwarded-For
  ngx.var.http_x_forwarded_for = "10.0.0.1, 10.0.0.2"
  ngx.var.remote_addr = "127.0.0.1"
  local ip = proxy_utils.get_ip()
  assert(ip == "10.0.0.1", "should extract leftmost from XFF, got " .. ip)

  -- 模拟 X-User-Id
  ngx.var.http_x_forwarded_for = ""
  local headers = { ["X-User-Id"] = "user-123" }
  ngx.req.get_headers = function() return headers end
  ip = proxy_utils.get_ip()
  assert(ip == "user-123", "should use X-User-Id, got " .. ip)

  -- 模拟 remote_addr fallback
  headers = {}
  ngx.req.get_headers = function() return headers end
  ip = proxy_utils.get_ip()
  assert(ip == "127.0.0.1", "should fallback to remote_addr, got " .. ip)

  print("PASS: get_ip priority logic")
end

print("\n=== ACCESS TESTS PASSED ===")
```

- [ ] **Step 2: 运行测试验证失败**

```bash
cd /root/project/simple_openresty && resty scripts/test_access.lua
```

Expected: 报错 `attempt to index global 'ngx' not found` 或类似（因为不在 nginx 上下文）

注意：**此测试需要特殊处理**——`ngx` 表在 resty 环境中不存在。我们需要一个 mock 框架。

**替代方案：** 使用 `resty` 环境 + 自定义 mock 脚本。

```bash
cd /root/project/simple_openresty && resty -e '
-- Mock ngx 表
ngx = {
  var = { http_x_forwarded_for = "10.0.0.1", remote_addr = "127.0.0.1" },
  req = { get_headers = function() return {} end },
  shared = { metrics_store = { set = function() end, get = function() return 0 end, get_keys = function() return {} end } },
  log = function() end,
  ctx = {},
  now = function() return 0 end,
  worker = { id = function() return 0 end },
  timer = { every = function() end },
  header = {},
  status = 200,
  say = function() end,
  exit = function() end,
  req = { read_body = function() end, get_body_data = function() return "" end },
}
package.loaded.ngx = ngx

-- 加载 proxy_utils
dofile("/root/project/simple_openresty/conf/proxy_utils.lua")
local utils = require("proxy_utils")

-- 测试
local ip = utils.get_ip()
print("IP extracted: " .. ip)
assert(ip == "10.0.0.1", "expected 10.0.0.1, got " .. ip)
print("PASS: get_ip with mock ngx")
'
```

Expected: `PASS: get_ip with mock ngx`

- [ ] **Step 3: 实现 `conf/access_by_lua.lua`**

```lua
-- conf/access_by_lua.lua
-- 请求预处理钩子：提取 IP、请求长度，写入 ngx.ctx

local proxy_utils = package.loaded["proxy_utils"]

-- 读取请求体
ngx.req.read_body()
local body = ngx.req.get_body_data() or ""

-- 提取元数据
local ip = proxy_utils.get_ip()
local input_chars = proxy_utils.extract_request_length(body)

-- 写入 ngx.ctx 供 log_by_lua 使用
ngx.ctx.request_meta = {
  ip = ip,
  input_chars = input_chars,
  request_start = ngx.now(),
}
```

- [ ] **Step 4: 运行测试验证通过**

```bash
cd /root/project/simple_openresty && resty -e '
ngx = {
  var = { http_x_forwarded_for = "", remote_addr = "127.0.0.1" },
  req = {
    read_body = function() end,
    get_body_data = function() return "{\"messages\":[]}"  end,
    get_headers = function() return {} end,
  },
  ctx = {},
  now = function() return 1700000000.0 end,
  shared = { metrics_store = { set = function() end, get_keys = function() return {} end } },
  log = function() end,
}
package.loaded.ngx = ngx
dofile("/root/project/simple_openresty/conf/proxy_utils.lua")
dofile("/root/project/simple_openresty/conf/access_by_lua.lua")

assert(ngx.ctx.request_meta ~= nil, "request_meta should be set")
assert(ngx.ctx.request_meta.ip == "127.0.0.1", "ip should be remote_addr fallback")
assert(ngx.ctx.request_meta.input_chars == 16, "input_chars should be #body")
print("PASS: access_by_lua sets request_meta correctly")
'
```

Expected: `PASS: access_by_lua sets request_meta correctly`

- [ ] **Step 5: Commit**

```bash
cd /root/project/simple_openresty && git add conf/access_by_lua.lua scripts/test_access.lua && git commit -m "feat: add access_by_lua request metadata collection"
```

---

## Task 6: `conf/log_by_lua.lua` — 请求结束计数

**Files:**
- Create: `simple_openresty/conf/log_by_lua.lua`
- Test: `simple_openresty/scripts/test_log.lua`

**Interfaces:**
- Consumes: `ngx.ctx.request_meta` (ip, input_chars)
- Produces: 累计到 `metrics_store` (req_count, ip_requests:<ip>, req_length_sum, req_length_sum:<ip>, ip_seen:<ip>)

- [ ] **Step 1: 写失败测试**

```lua
-- scripts/test_log.lua
-- 验证 log_by_lua 正确累计指标

-- Mock ngx
ngx = {
  var = {},
  ctx = {
    request_meta = {
      ip = "10.0.0.1",
      input_chars = 250,
      request_start = 1700000000.0,
    }
  },
  status = 200,
  now = function() return 1700000001.5 end,
  shared = {
    metrics_store = {
      _data = {},
      set = function(self, k, v) self._data[k] = v end,
      get = function(self, k) return self._data[k] end,
      incr = function(self, k, n, init)
        self._data[k] = (self._data[k] or init or 0) + n
        return self._data[k]
      end,
      get_keys = function(self)
        local keys = {}
        for k in pairs(self._data) do table.insert(keys, k) end
        return keys
      end,
    }
  },
  log = function() end,
}
package.loaded.ngx = ngx

-- 加载 log_by_lua
dofile("/root/project/simple_openresty/conf/log_by_lua.lua")

-- 验证计数
local ms = ngx.shared.metrics_store
assert(ms:get("req_count") == 1, "req_count should be 1, got " .. tostring(ms:get("req_count")))
assert(ms:get("ip_requests:10.0.0.1") == 1, "ip_requests should be 1")
assert(ms:get("req_length_sum") == 250, "req_length_sum should be 250")
assert(ms:get("req_length_sum:10.0.0.1") == 250, "ip req_length_sum should be 250")
assert(ms:get("ip_seen:10.0.0.1") == 1, "ip_seen should be set")

print("PASS: log_by_lua increments counters correctly")

-- 模拟第二次请求
ngx.ctx.request_meta = { ip = "10.0.0.1", input_chars = 150, request_start = 1700000002.0 }
ngx.status = 200
dofile("/root/project/simple_openresty/conf/log_by_lua.lua")

assert(ms:get("req_count") == 2, "req_count should be 2")
assert(ms:get("ip_requests:10.0.0.1") == 2, "ip_requests should be 2")
assert(ms:get("req_length_sum") == 400, "req_length_sum should be 400")
assert(ms:get("req_length_sum:10.0.0.1") == 400, "ip req_length_sum should be 400")

print("PASS: log_by_lua second request accumulates correctly")

-- 模拟新 IP
ngx.ctx.request_meta = { ip = "10.0.0.2", input_chars = 100, request_start = 1700000003.0 }
ngx.status = 200
dofile("/root/project/simple_openresty/conf/log_by_lua.lua")

assert(ms:get("req_count") == 3, "req_count should be 3")
assert(ms:get("ip_requests:10.0.0.2") == 1, "new ip requests should be 1")
assert(ms:get("ip_seen:10.0.0.2") == 1, "new ip_seen should be set")

print("PASS: log_by_lua handles new IP correctly")
print("\n=== LOG TESTS PASSED ===")
```

- [ ] **Step 2: 运行测试验证失败**

```bash
cd /root/project/simple_openresty && resty scripts/test_log.lua
```

Expected: 报错 `attempt to index global 'ngx' not found` 或 `attempt to call global 'dofile' not found`（因为 log_by_lua.lua 里引用了 ngx 全局）

- [ ] **Step 3: 实现 `conf/log_by_lua.lua`**

```lua
-- conf/log_by_lua.lua
-- 请求结束钩子：累计指标到 shared dict

local metrics_store = ngx.shared.metrics_store
local cjson = require "cjson"

local meta = ngx.ctx.request_meta
if not meta then
  -- 没有 request_meta 时静默退出（不抛错）
  return
end

local ip = meta.ip or "unknown"
local input_chars = meta.input_chars or 0

-- 总请求数
metrics_store:incr("req_count", 1, 0)

-- per-IP 请求数
metrics_store:incr("ip_requests:" .. ip, 1, 0)

-- 全局请求长度累加
if input_chars > 0 then
  metrics_store:incr("req_length_sum", input_chars, 0)
  metrics_store:incr("req_length_sum:" .. ip, input_chars, 0)
end

-- IP 集合（去重）
if not metrics_store:get("ip_seen:" .. ip) then
  metrics_store:set("ip_seen:" .. ip, 1)
end
```

- [ ] **Step 4: 运行测试验证通过**

```bash
cd /root/project/simple_openresty && resty scripts/test_log.lua
```

Expected: 所有 `PASS:` 行打印，末尾 `=== LOG TESTS PASSED ===`

- [ ] **Step 5: Commit**

```bash
cd /root/project/simple_openresty && git add conf/log_by_lua.lua scripts/test_log.lua && git commit -m "feat: add log_by_lua metrics accumulation"
```

---

## Task 7: `conf/admin_locations.lua` — `/stats.json` 查询端点

**Files:**
- Create: `simple_openresty/conf/admin_locations.lua`
- Test: `simple_openresty/scripts/test_admin.lua`

**Interfaces:**
- Consumes: `package.loaded["proxy_utils"]` (collect_snapshot)
- Produces: `/stats.json` 端点返回 JSON

- [ ] **Step 1: 写失败测试**

```lua
-- scripts/test_admin.lua
-- 验证 admin_locations 正确返回 JSON

-- Mock ngx
local captured_output = {}
ngx = {
  var = { uri = "/stats.json", request_method = "GET" },
  header = {},
  status = 200,
  say = function(...) table.insert(captured_output, ...) end,
  exit = function() error("__exit__") end,
  shared = {
    metrics_store = {
      _data = {},
      set = function(self, k, v) self._data[k] = v end,
      get = function(self, k) return self._data[k] end,
      incr = function(self, k, n, init) self._data[k] = (self._data[k] or init or 0) + n; return self._data[k] end,
      get_keys = function(self) local k = {}; for _k in pairs(self._data) do table.insert(k, _k) end; return k end,
    },
    config_store = { get = function() return nil end },
  },
  ctx = {},
  now = function() return 0 end,
  req = { read_body = function() end, get_body_data = function() return "" end, get_headers = function() return {} end },
  log = function() end,
}
package.loaded.ngx = ngx

-- 预设数据
local ms = ngx.shared.metrics_store
ms:set("req_count", 42)
ms:set("req_length_sum", 8400)
ms:set("ip_requests:10.0.0.1", 30)
ms:set("req_length_sum:10.0.0.1", 6000)
ms:set("ip_seen:10.0.0.1", 1)
ms:set("ip_requests:10.0.0.2", 12)
ms:set("req_length_sum:10.0.0.2", 2400)
ms:set("ip_seen:10.0.0.2", 1)

-- 加载 proxy_utils 和 admin_locations
dofile("/root/project/simple_openresty/conf/proxy_utils.lua")
dofile("/root/project/simple_openresty/conf/admin_locations.lua")

-- 验证输出
local output = table.concat(captured_output)
assert(output:find('"total_requests":42') ~= nil, "should contain total_requests:42")
assert(output:find('"avg_request_length_chars":200') ~= nil, "should contain avg 200")
assert(output:find('"per_ip_requests"') ~= nil, "should contain per_ip_requests")

print("PASS: admin_locations returns correct JSON")
print("\n=== ADMIN TESTS PASSED ===")
```

- [ ] **Step 2: 运行测试验证失败**

```bash
cd /root/project/simple_openresty && resty scripts/test_admin.lua
```

Expected: 报错（admin_locations.lua 还没创建）

- [ ] **Step 3: 实现 `conf/admin_locations.lua`**

```lua
-- conf/admin_locations.lua
-- 管理端点：/stats.json 返回实时指标快照

local cjson = require "cjson"
local proxy_utils = package.loaded["proxy_utils"]

local uri = ngx.var.uri
local method = ngx.var.request_method

if uri == "/stats.json" then
  local snapshot = proxy_utils.collect_snapshot()
  ngx.header["Content-Type"] = "application/json"
  ngx.say(cjson.encode(snapshot))
  return
end

-- 未知端点
ngx.status = 404
ngx.header["Content-Type"] = "application/json"
ngx.say(cjson.encode({error = "unknown endpoint: " .. uri}))
```

- [ ] **Step 4: 运行测试验证通过**

```bash
cd /root/project/simple_openresty && resty scripts/test_admin.lua
```

Expected: `PASS: admin_locations returns correct JSON`

- [ ] **Step 5: Commit**

```bash
cd /root/project/simple_openresty && git add conf/admin_locations.lua scripts/test_admin.lua && git commit -m "feat: add admin_locations /stats.json endpoint"
```

---

## Task 8: `nginx.conf` — 主配置文件

**Files:**
- Create: `simple_openresty/nginx.conf`
- Test: `simple_openresty/scripts/test_nginx_config.py`

**Interfaces:**
- Consumes: 所有 conf/*.lua 文件
- Produces: 完整的 OpenResty 配置

- [ ] **Step 1: 写失败测试**

创建 `simple_openresty/scripts/test_nginx_config.py`：

```python
#!/usr/bin/env python3
"""nginx.conf 结构校验测试"""
import re
import os
import unittest

def load_nginx_conf():
    conf_path = os.path.join(os.path.dirname(__file__), "..", "nginx.conf")
    with open(conf_path, "r") as f:
        return f.read()

class TestNginxConfig(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.conf = load_nginx_conf()

    def test_worker_connections(self):
        self.assertIn("worker_connections 8192", self.conf)

    def test_metrics_store_shared_dict(self):
        self.assertIn("lua_shared_dict metrics_store 10m", self.conf)

    def test_init_by_lua_file(self):
        self.assertIn("init_by_lua_file", self.conf)
        self.assertIn("init_by_lua.lua", self.conf)

    def test_init_worker_by_lua_file(self):
        self.assertIn("init_worker_by_lua_file", self.conf)
        self.assertIn("init_worker_by_lua.lua", self.conf)

    def test_access_by_lua_file(self):
        self.assertIn("access_by_lua_file", self.conf)
        self.assertIn("access_by_lua.lua", self.conf)

    def test_log_by_lua_file(self):
        self.assertIn("log_by_lua_file", self.conf)
        self.assertIn("log_by_lua.lua", self.conf)

    def test_stats_json_location(self):
        self.assertIn('location = /stats.json', self.conf)
        self.assertIn("admin_locations.lua", self.conf)

    def test_listen_8000(self):
        self.assertIn("listen 8000", self.conf)

    def test_proxy_pass(self):
        self.assertIn("proxy_pass $vllm_backend", self.conf)

    def test_upstream_vllm_backend(self):
        self.assertIn("upstream vllm_backend", self.conf)
        self.assertIn("127.0.0.1:64000", self.conf)

    def test_proxy_read_timeout(self):
        self.assertIn("proxy_read_timeout 600s", self.conf)

    def test_proxy_buffering_off(self):
        self.assertIn("proxy_buffering off", self.conf)

    def test_no_rate_limiting(self):
        """确保没有限流逻辑（纯监控代理）"""
        self.assertNotIn("limit_conn", self.conf)
        self.assertNotIn("limit_req", self.conf)
        self.assertNotIn("429", self.conf)  # 不应主动返回 429

if __name__ == "__main__":
    unittest.main(verbosity=2)
```

- [ ] **Step 2: 运行测试验证失败**

```bash
cd /root/project/simple_openresty && python3 scripts/test_nginx_config.py
```

Expected: `FileNotFoundError`（nginx.conf 还没创建）

- [ ] **Step 3: 实现 `nginx.conf`**

```nginx
worker_processes auto;
error_log /var/log/openresty/error.log warn;
pid /var/run/openresty.pid;

events {
    worker_connections 8192;
}

http {
    include       mime.types;
    default_type  application/octet-stream;

    log_format json_log escape=none '$log_json';
    access_log /var/log/openresty/access.log json_log;

    sendfile on;
    tcp_nopush on;
    tcp_nodelay on;
    keepalive_timeout 310;

    # 单个 metrics shared dict
    lua_shared_dict metrics_store 10m;
    lua_shared_dict config_store 1m;

    # Lua 模块路径
    lua_package_path "/root/project/simple_openresty/conf/?.lua;/usr/local/openresty/site/lualib/?.lua;;";
    lua_package_cpath "/usr/local/openresty/site/lualib/?.so;;";

    # 初始化
    init_by_lua_file /root/project/simple_openresty/conf/init_by_lua.lua;
    init_worker_by_lua_file /root/project/simple_openresty/conf/init_worker_by_lua.lua;

    upstream vllm_backend {
        server 127.0.0.1:64000;
    }

    server {
        listen 8000;
        server_name _;

        set $vllm_backend http://127.0.0.1:64000;

        # 监控查询端点
        location = /stats.json {
            content_by_lua_file /root/project/simple_openresty/conf/admin_locations.lua;
        }

        # 主代理（纯转发 + 观测）
        location / {
            access_by_lua_file /root/project/simple_openresty/conf/access_by_lua.lua;

            proxy_pass $vllm_backend;
            proxy_http_version 1.1;
            proxy_set_header Connection "";
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;

            proxy_buffering off;
            proxy_cache off;
            gzip off;
            chunked_transfer_encoding off;
            proxy_max_temp_file_size 0;

            proxy_connect_timeout 5s;
            proxy_read_timeout 600s;
            proxy_send_timeout 600s;

            add_header X-Accel-Buffering no always;

            log_by_lua_file /root/project/simple_openresty/conf/log_by_lua.lua;
        }
    }
}
```

- [ ] **Step 4: 运行测试验证通过**

```bash
cd /root/project/simple_openresty && python3 scripts/test_nginx_config.py
```

Expected: 所有测试通过（OK）

- [ ] **Step 5: Commit**

```bash
cd /root/project/simple_openresty && git add nginx.conf scripts/test_nginx_config.py && git commit -m "feat: add nginx.conf with monitoring-only proxy config"
```

---

## Task 9: 集成验收脚本

**Files:**
- Create: `simple_openresty/scripts/integration_test.sh`

**Interfaces:**
- Consumes: 运行中的 OpenResty 实例
- Produces: 验收结果输出

- [ ] **Step 1: 创建集成验收脚本**

```bash
#!/bin/bash
# scripts/integration_test.sh
# 集成验收：发送 mock 请求 → 验证 /stats.json

set -e

BASE_URL="${1:-http://localhost:8000}"
echo "=== vLLM Monitor Proxy Integration Test ==="
echo "Target: $BASE_URL"

# 清理旧 stats
rm -f /var/lib/openresty/stats/stats_*.json

echo ""
echo "--- Step 1: Send 3 requests to /v1/chat/completions ---"
for i in 1 2 3; do
  curl -s -X POST "$BASE_URL/v1/chat/completions" \
    -H "Content-Type: application/json" \
    -d "{\"model\":\"glm-5.1-awq\",\"messages\":[{\"role\":\"user\",\"content\":\"test message number $i\"}]}" \
    -o /dev/null -w "Request $i: HTTP %{http_code}\n"
done

echo ""
echo "--- Step 2: Check /stats.json ---"
sleep 1  # 等待 log_by_lua 执行
STATS=$(curl -s "$BASE_URL/stats.json")
echo "$STATS" | python3 -m json.tool

echo ""
echo "--- Step 3: Validate metrics ---"
TOTAL=$(echo "$STATS" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('total_requests',0))")
echo "total_requests: $TOTAL"
if [ "$TOTAL" -ge 3 ]; then
  echo "✓ total_requests >= 3"
else
  echo "✗ total_requests < 3 (expected >= 3, got $TOTAL)"
  exit 1
fi

AVG_LEN=$(echo "$STATS" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('avg_request_length_chars',0))")
echo "avg_request_length_chars: $AVG_LEN"
if [ "$(echo "$AVG_LEN > 0" | bc -l 2>/dev/null || echo 0)" = "1" ]; then
  echo "✓ avg_request_length_chars > 0"
else
  echo "✗ avg_request_length_chars should be > 0"
  exit 1
fi

echo ""
echo "=== ALL INTEGRATION TESTS PASSED ==="
```

```bash
chmod +x /root/project/simple_openresty/scripts/integration_test.sh
```

- [ ] **Step 2: 运行集成验收**

```bash
cd /root/project/simple_openresty && bash scripts/integration_test.sh
```

Expected: 所有 `✓` 行打印，末尾 `=== ALL INTEGRATION TESTS PASSED ===`

- [ ] **Step 3: Commit**

```bash
cd /root/project/simple_openresty && git add scripts/integration_test.sh && git commit -m "test: add integration acceptance test script"
```

---

## Task 10: 自审 + 清理

**Files:**
- 无（仅检查）

**Interfaces:** 无

- [ ] **Step 1: 运行所有测试**

```bash
cd /root/project/simple_openresty && \
  resty scripts/test_proxy_utils.lua && \
  resty scripts/test_init_by_lua.lua && \
  resty scripts/test_init_worker.lua && \
  resty scripts/test_log.lua && \
  resty scripts/test_admin.lua && \
  python3 scripts/test_nginx_config.py
```

Expected: 全部通过

- [ ] **Step 2: 检查清单**

- [ ] 所有 `conf/*.lua` 文件存在且语法正确
- [ ] `nginx.conf` 无语法错误（`openresty -t` 或 `nginx -t`）
- [ ] 无拦截/限流逻辑
- [ ] 落盘文件在 `/var/lib/openresty/stats/` 下生成
- [ ] `/stats.json` 返回正确 JSON

- [ ] **Step 3: 最终 Commit**

```bash
cd /root/project/simple_openresty && git add -A && git commit -m "chore: final review and cleanup"
```

---

## 执行计划总结

| Task | 依赖 | 预计时间 |
|---|---|---|
| 1. 项目脚手架 | 无 | 2 min |
| 2. proxy_utils + 测试 | Task 1 | 10 min |
| 3. init_by_lua + 测试 | Task 2 | 5 min |
| 4. init_worker + 测试 | Task 2 | 5 min |
| 5. access_by_lua + 测试 | Task 2 | 5 min |
| 6. log_by_lua + 测试 | Task 5 | 5 min |
| 7. admin_locations + 测试 | Task 2 | 5 min |
| 8. nginx.conf + 测试 | Task 2-7 | 10 min |
| 9. 集成验收 | Task 8（需运行 nginx） | 5 min |
| 10. 自审 | Task 1-9 | 5 min |

**总计：约 57 分钟**

**建议执行方式：** Subagent-Driven（每 Task 独立子代理，便于并行和审查）
