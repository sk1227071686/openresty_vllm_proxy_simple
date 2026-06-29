# OpenResty vLLM 监控代理设计 Spec

**Date:** 2026-06-29
**Project:** simple_openresty

## 1. 目标

在不拦截任何请求的前提下，通过 OpenResty + Lua 脚本对 vLLM 推理后端（GLM-5.1-AWQ on A800×8）进行实时可观测量化，解决以下问题：

1. 无法统计各 IP 的请求情况
2. 无法得知请求长度分布（输入大小）
3. 无法评估后端负载
4. 无法获取人均使用情况
5. 缺少定期落盘数据以支撑性能分析

## 2. 约束

- 纯 OpenResty + Lua，零外部依赖
- 不做任何拦截/限流/AIMD/熔断（与原 `openresty-vllm-proxy` 完全不同）
- 上游 vLLM 使用 OpenAI 兼容格式（流式 SSE + 非流式 JSON）

## 3. 架构

```
                           ┌─────────────────────────────────┐
                           │         nginx.conf              │
                           │  (纯转发 + 观测钩子)        │
                           │                                 │
Client ──→ [8000] ──→    │ access_by_lua → 记录元数据        │
                           │ log_by_lua    → 累计到 shm       │
                           │                 ↓               │
                           │           shared_dict           │
                           │                 ↓               │
                           │  init_worker → 定时器 → 落盘   │
                           │                                 │
                           └─────────────┬───────────────────┘
                                         │
                                         ▼
                                  vLLM Backend
                                (127.0.0.1:64000)
```

### 关键模块

| 模块 | 路径 | 运行阶段 | 职责 |
|---|---|---|---|
| `proxy_utils` | `conf/init_by_lua.lua` | master 启动 | 初始化 shared dict、导出公共函数（IP 提取、请求长度计算、配置读取） |
| `init_worker` | `conf/init_worker_by_lua.lua` | worker 启动 | 启动落盘定时器（每 60s），清理老文件 |
| `access` | `conf/access_by_lua.lua` | 请求预处理 | 提取 IP，计算请求长度（字符数），写入 `ngx.ctx`，`ngx.req.read_body` |
| `log` | `conf/log_by_lua.lua` | 请求结束 | 累计到 `metrics_store`（总请求数、IP 请求数、请求长度累加） |
| `admin_stats` | `conf/admin_locations.lua` | 查询时 | `/stats.json` 读取当前 snapshot 返回 JSON |

## 4. 数据模型

### `lua_shared_dict` 规划

```
lua_shared_dict metrics_store 10m;
```

| Key 模式 | 值类型 | 说明 |
|---|---|---|
| `req_count` | integer | 自启动以来总请求数 |
| `ip_requests:<ip>` | integer | 该 IP 的请求总数 |
| `req_length_sum` | integer | 所有请求的字符数累加（全局） |
| `req_length_sum:<ip>` | integer | 该 IP 请求长度累加 |
| `ip_seen:<ip>` | `1` | **集合**：所有出现过的 IP（写入前检查 `ip_seen:get(ip)` 去重） |

### 落盘格式（`stats/stats_YYYY-MM-DD.json`）

```json
{
  "date": "2026-06-29",
  "since_start": {
    "total_requests": 12345,
    "per_ip_requests": { "10.0.0.1": 100, "10.0.0.2": 200 },
    "avg_request_length_chars": 512.3,
    "per_ip_avg_length_chars": { "10.0.0.1": 480.1, "10.0.0.2": 540.7 }
  },
  "config": {
    "persist_interval_sec": 60,
    "stats_dir": "/var/lib/openresty/stats"
  },
  "collected_at": "2026-06-29T10:30:00Z"
}
```

### 运行时可读

- `GET /stats.json`：当前所有指标的实时快照
- `GET /stats?format=prom`：可选 Prometheus 文本输出（GET 值 `format=prom` 时返回文本格式）

## 5. 目录布局

```
simple_openresty/
├── nginx.conf                              # 观测代理配置
├── conf/
│   ├── init_by_lua.lua                     # master 初始化
│   ├── init_worker_by_lua.lua              # worker 初始化 + 定时器
│   ├── access_by_lua.lua                   # 请求元数据收集
│   ├── log_by_lua.lua                      # 请求结束计数
│   └── admin_locations.lua                 # /stats.json 端点
├── stats/                                  # 自动生成落盘文件
│   └── .gitkeep
├── logs/                                   # 访问日志 error.log
│   └── .gitkeep
└── scripts/
    ├── test_nginx_config.py                # nginx.conf 结构校验
    ├── test_stats_collector.py             # 统计模块单元测试
    ├── test_request_metrics.py             # 端到端请求指标测试
    └── conftest.py                         # 测试 fixtures
```

## 6. 核心逻辑

### 6.1 计数逻辑（`log_by_lua`）

每次请求结束后执行：
```
metrics_store:incr("req_count", 1, 0)
metrics_store:incr("ip_requests:<ip>", 1, 0)
metrics_store:incr("req_length_sum", <input_chars>, 0)
metrics_store:incr("req_length_sum:<ip>", <input_chars>, 0)
```

IP 第一次出现时写入 `ip_seen:<ip> = 1`（天然的 key 集合），后续遍历用 `get_keys(0)` + 正则匹配 `^ip_seen:` 剥前缀。

### 6.2 平均请求长度计算

```
avg = req_length_sum / req_count
per_ip_avg = req_length_sum:<ip> / ip_requests:<ip>
```

请求长度 = `#body`（请求体字符数）。若 body 为空（GET 请求等），计为 0。

### 6.3 落盘伪代码

```lua
local function persist_stats()
  local snapshot = {
    date = os.date("%Y-%m-%d"),
    since_start = collect_snapshot(),
    config = { persist_interval_sec = 60, stats_dir = stats_dir },
    collected_at = os.date("!%Y-%m-%dT%H:%M:%SZ"),
  }
  -- 原子写入：write to tmp, then rename
  local json_str = cjson.encode(snapshot)
  local tmp_path = stats_dir .. "/" .. snapshot.date .. ".json.tmp"
  local final_path = stats_dir .. "/" .. snapshot.date .. ".json"
  write_file_atomically(tmp_path, final_path, json_str)
end
```

### 6.4 IP 提取

优先级：`X-Forwarded-For` 最左 → `X-User-Id` header → `remote_addr`

## 7. 验收标准

参考 `acceptance_criteria.md`，测试分为三层：
1. **TDD 单元测试**：测试 `proxy_utils`、snapshot 生成、文件序列化（纯 Lua 逻辑，nginx 沙箱外可跑）
2. **配置静态校验**：测试 `nginx.conf` 结构（关键字段、shared_dict 声明、钩子顺序）
3. **运行时集成测试**：发送 mock vLLM 请求 → 查 `/stats.json` 验证指标

## 8. 风险

| 风险 | 缓解 |
|---|---|
| `lu अshared_dict` 在高并发下内存不足 | metrics_store 10MB 足够 100k 级 keys；IP 去重在 ip_list 中预留 |
| `ngx.req.read_body` 对大 body 性能影响 | 只读 `#body` char 数，不实际处理；上游 vLLM 已是流式 |
| 落盘时的文件竞态 | 原子写入（tmp + rename）；worker 0 独占 |
| OpenClaw 测试环境下没有 nginx | TDD 测试用 mock 或 lunit-style 纯函数测试，不依赖 \(^真正的 nginx） nginx 集成运行验收由用户在目标机执行 |

## 9. TDD 测试策略

- 纯函数（统计、统计快照生成）用 `lunit` 或直接 `assert` 在目标 Lua 5.1/OpenResty 沙箱跑
- nginx.conf 结构用 Python `re` 解析 + 断言（项目已有 `test_nginx_config.py` 模板可复用）
- 验收脚本模拟 HTTP 请求后验证 `/stats.json` 返回值
- 所有测试在 CI / 开发者机器通过后再在目标机集成验收
