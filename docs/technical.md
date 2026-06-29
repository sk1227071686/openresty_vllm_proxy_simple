# 技术文档 — OpenResty vLLM 监控代理

## 1. 架构总览

```
                           ┌──────────────────────────────────┐
                           │         nginx.conf               │
                           │                                  │
Client ──→ [8000] ──→    │ access_by_lua  → 记录元数据       │
                           │ log_by_lua     → 累计到 shm      │
                           │                  ↓               │
                           │          lua_shared_dict        │
                           │          metrics_store          │
                           │                  ↓               │
                           │  init_worker   → 定时器 → 落盘  │
                           │                                  │
                           └──────────────┬───────────────────┘
                                          │
                                          ▼
                                   vLLM Backend
                                 (127.0.0.1:64000)
```

### 请求生命周期

```
Client Request
     │
     ▼
┌─────────────────────────────┐
│ access_by_lua.lua           │
│  1. ngx.req.read_body()     │
│  2. proxy_utils.get_ip()    │
│  3. extract_request_length()│
│  4. 写入 ngx.ctx.request_meta│
└──────────────┬──────────────┘
               │
               ▼
        proxy_pass → vLLM
               │
               ▼
┌─────────────────────────────┐
│ log_by_lua.lua              │
│  1. 读取 ngx.ctx.request_meta│
│  2. metrics_store:incr()    │
│     - req_count            │
│     - ip_requests:<ip>     │
│     - req_length_sum       │
│     - req_length_sum:<ip>  │
│     - ip_seen:<ip>         │
└─────────────────────────────┘
```

### 落盘流程

```
Worker 0 定时器（每 60s）
     │
     ▼
┌─────────────────────────────┐
│ init_worker_by_lua.lua      │
│  1. proxy_utils.collect_snapshot()
│  2. proxy_utils.persist_snapshot()
│     - 写 tmp 文件          │
│     - os.rename 原子替换   │
└─────────────────────────────┘
```

---

## 2. 模块详解

### 2.1 `conf/proxy_utils.lua` — 公共工具

被所有其他模块通过 `require("proxy_utils")` 使用。

**导出接口：**

| 函数/常量 | 签名 | 说明 |
|---|---|---|
| `CONFIG_DEFAULTS` | table | 默认配置（persist_interval_sec, stats_dir） |
| `get_config(key, default)` | → value | 从 config_store 读取，fallback 到 CONFIG_DEFAULTS |
| `get_ip()` | → string | 提取客户端 IP（XFF → X-User-Id → remote_addr） |
| `extract_request_length(body)` | → integer | 返回 `#body`（nil/空返回 0） |
| `collect_snapshot()` | → table | 从 metrics_store 读取完整统计快照 |
| `persist_snapshot(snapshot, stats_dir)` | → boolean | 原子写入 JSON 文件 |

**collect_snapshot 返回结构：**

```lua
{
  total_requests = 100,
  avg_request_length_chars = 512.3,  -- 0 if total_requests == 0
  per_ip_requests = { ["10.0.0.1"] = 60, ... },
  per_ip_avg_length_chars = { ["10.0.0.1"] = 480.1, ... },
}
```

**IP 提取优先级：**
1. `X-Forwarded-For` header 最左侧 IP
2. `X-User-Id` header
3. `remote_addr`

### 2.2 `conf/init_by_lua.lua` — Master 初始化

运行一次（master 进程启动时）。

职责：
- 确保 `/var/lib/openresty/stats` 和 `/var/log/openresty` 目录存在
- 加载 `proxy_utils` 并注册到 `package.loaded`
- 清空并重新初始化 `metrics_store`（req_count=0, req_length_sum=0）

### 2.3 `conf/init_worker_by_lua.lua` — Worker 初始化

每个 worker 进程启动时运行一次。

职责：
- 获取 stats_dir 和 persist_interval 配置
- 确保 stats_dir 存在
- **仅 worker 0**：立即落盘一次 + 启动 `ngx.timer.every(persist_interval, persist_stats)` 定时器

### 2.4 `conf/access_by_lua.lua` — 请求预处理

每个请求执行（proxy_pass 之前）。

职责：
- `ngx.req.read_body()` 读取请求体
- 调用 `proxy_utils.get_ip()` 获取 IP
- 调用 `proxy_utils.extract_request_length()` 计算请求长度
- 写入 `ngx.ctx.request_meta = { ip, input_chars, request_start }`

### 2.5 `conf/log_by_lua.lua` — 请求结束

每个请求执行（proxy_pass 之后）。

职责：
- 读取 `ngx.ctx.request_meta`（nil 则静默退出）
- 累计到 `metrics_store`：
  - `req_count` +1
  - `ip_requests:<ip>` +1
  - `req_length_sum` +input_chars（仅当 > 0）
  - `req_length_sum:<ip>` +input_chars（仅当 > 0）
  - `ip_seen:<ip>` = 1（集合去重）

### 2.6 `conf/admin_locations.lua` — 查询端点

处理 `GET /stats.json` 请求。

职责：
- 调用 `proxy_utils.collect_snapshot()`
- 返回 JSON 格式统计快照

---

## 3. 数据模型

### lua_shared_dict 规划

```
lua_shared_dict metrics_store 10m;
lua_shared_dict config_store 1m;
```

| Key 模式 | 值 | 说明 |
|---|---|---|
| `req_count` | integer | 自启动以来总请求数 |
| `ip_requests:<ip>` | integer | 该 IP 的请求总数 |
| `req_length_sum` | integer | 全局请求长度累加 |
| `req_length_sum:<ip>` | integer | 该 IP 请求长度累加 |
| `ip_seen:<ip>` | 1 | **集合**：所有出现过的 IP（天然去重） |

### 溢出分析

`lua_shared_dict` 的 value 是 64 位整数（范围约 ±9×10¹⁸）。

最坏情况估算：
- 单请求长度上限 100k chars
- 一天 1000 万次请求
- 总计：10⁵ × 10⁷ = **10¹²**

远在安全范围内，无需处理溢出。

### 落盘文件格式

路径：`{stats_dir}/stats_YYYY-MM-DD.json`

```json
{
  "date": "2026-06-29",
  "since_start": {
    "total_requests": 12345,
    "avg_request_length_chars": 512.3,
    "per_ip_requests": { "10.0.0.1": 100, "10.0.0.2": 200 },
    "per_ip_avg_length_chars": { "10.0.0.1": 480.1, "10.0.0.2": 540.7 }
  },
  "config": {
    "persist_interval_sec": 60,
    "stats_dir": "/var/lib/openresty/stats"
  },
  "collected_at": "2026-06-29T10:30:00Z"
}
```

---

## 4. 测试设计

### 测试分层

| 层级 | 文件 | 工具 | 说明 |
|---|---|---|---|
| Lua 单元测试 | `scripts/test_*.lua` (6 个) | `resty` | 测试每个 Lua 模块的函数 |
| 配置静态校验 | `scripts/test_nginx_config.py` | `pytest` / `unittest` | 用正则校验 nginx.conf 结构 |
| 集成验收 | 手动执行 | `curl` | 启动 nginx → 发请求 → 验证统计 |

### Lua 单元测试 Mock 模式

由于 `resty` 环境没有真实的 `lua_shared_dict`，测试使用 mock：

```lua
local _mdata = {}
ngx.shared.metrics_store = {
  set = function(_, k, v) _mdata[k] = v end,
  get = function(_, k) return _mdata[k] end,
  incr = function(_, k, n, i) _mdata[k] = (_mdata[k] or i or 0) + (n or 1); return _mdata[k] end,
  get_keys = function(_) local t={} for k in pairs(_mdata) do table.insert(t, k) end; return t end,
  flush_all = function() _mdata = {} end,
}
```

### 测试覆盖

| 模块 | 测试用例 | 数量 |
|---|---|---|
| proxy_utils | extract_request_length (3), get_config (4), CONFIG_DEFAULTS (3), collect_snapshot (8), persist_snapshot (13) | 31 |
| init_by_lua | proxy_utils 注册, metrics_store 初始化, 目录创建, 日志 | 15 |
| init_worker | collect_snapshot 正确性, persist_snapshot 写入, 定时器设置 | 23 |
| access | 正常 body, 空 body, nil body, XFF IP 提取 | 10 |
| log | 正常请求, 第二 IP, nil request_meta, 零 input_chars, 重复 IP | 24 |
| admin | /stats.json 正确返回, 未知端点 404 | 2 |
| nginx.conf | 结构校验（shared_dict、钩子、超时、无限流等） | 23 |
| **合计** | | **128** |

---

## 5. 配置项汇总

### nginx.conf

```nginx
# 监听端口
listen 8000;

# vLLM 后端
upstream vllm_backend {
    server 127.0.0.1:64000;
}

# 超时设置
proxy_connect_timeout 5s;
proxy_read_timeout 600s;
proxy_send_timeout 600s;

# SSE 流式支持
proxy_buffering off;
gzip off;
chunked_transfer_encoding off;
keepalive_timeout 310;
```

### conf/proxy_utils.lua

```lua
local CONFIG_DEFAULTS = {
  persist_interval_sec = 60,                    -- 落盘间隔（秒）
  stats_dir = "/var/lib/openresty/stats",       -- 落盘目录
}
```

---

## 6. 已知限制

| 限制 | 说明 | 可能的改进 |
|---|---|---|
| 重启后统计归零 | 当前版本不从落盘文件恢复 | 在 init_by_lua 加入 restore 逻辑 |
| 无 Prometheus 格式输出 | 仅支持 JSON | 可添加 `/metrics` 端点 |
| 无认证 | `/stats.json` 任何人可访问 | 可加 `allow/deny` 限制内网 |
| 单 vLLM 节点 | 不支持多后端负载均衡 | 可扩展 upstream 为多 server |
| 无历史数据查询 | 只保留当日统计 | 可加 `/history` 端点读取历史文件 |

---

## 7. 故障排查

| 现象 | 原因 | 解决 |
|---|---|---|
| `Permission denied` 读取 conf 文件 | nginx worker 以 www-data 运行，文件权限不足 | `chmod -R o+rx /path/to/conf/` |
| `unknown "log_json" variable` | log_format 引用了未定义变量 | 已修复：使用内联 JSON 格式 |
| `cannot open mime.types` | 相对路径找不到系统文件 | 已修复：使用绝对路径 `/usr/local/openresty/nginx/conf/mime.types` |
| `/stats.json` 返回 503 | Lua 文件加载失败 | 检查 error.log 具体错误 |
| 统计不更新 | log_by_lua 未执行 | 检查 nginx.conf 中 `log_by_lua_file` 路径是否正确 |
