# OpenResty vLLM 监控代理

一个**零侵入**的 OpenResty + Lua 反向代理，放在 vLLM 推理服务前面，只做**观测统计**，不做任何拦截/限流。

## 它能做什么

| 功能 | 说明 |
|---|---|
| 统计总请求数 | 从 OpenResty 启动到现在，一共代理了多少次请求 |
| 按 IP 统计请求数 | 每个客户端 IP 分别发了多少次请求 |
| 统计请求长度 | 每个请求的 body 字符数，以及全局/按 IP 的平均值 |
| 定期落盘 | 每 60 秒（可配置）把统计写入磁盘 JSON 文件 |
| 实时查询 | 访问 `http://localhost:8000/stats.json` 即可看到当前统计 |

## 它**不会**做什么

- ❌ 不拦截任何请求（不限流、不熔断、不返回 429）
- ❌ 不修改请求/响应内容
- ❌ 不依赖任何外部服务（纯 OpenResty + Lua）

## 目录结构

```
simple_openresty/
├── nginx.conf                   # OpenResty 主配置
├── conf/                        # Lua 模块（按功能拆分）
│   ├── proxy_utils.lua          # 公共工具（IP 提取、统计快照、落盘）
│   ├── init_by_lua.lua          # 启动时初始化
│   ├── init_worker_by_lua.lua   # Worker 启动 + 定时落盘
│   ├── access_by_lua.lua        # 请求预处理（收集元数据）
│   ├── log_by_lua.lua           # 请求结束（累计计数）
│   └── admin_locations.lua      # /stats.json 查询端点
├── stats/                       # 落盘文件目录（自动生成）
├── logs/                        # 日志目录
└── scripts/                     # 测试脚本
    ├── test_proxy_utils.lua
    ├── test_init_by_lua.lua
    ├── test_init_worker.lua
    ├── test_access.lua
    ├── test_log.lua
    ├── test_admin.lua
    └── test_nginx_config.py
```

---

## 快速开始

### 前置条件

- 已安装 OpenResty（`openresty` 命令可用）
- vLLM 后端运行在 `127.0.0.1:64000`（可修改 `nginx.conf` 里的 upstream）

### 1. 启动

```bash
# 创建必要目录
mkdir -p /var/lib/openresty/stats /var/log/openresty /var/run

# 启动 OpenResty（前台）
openresty -c /path/to/simple_openresty/nginx.conf

# 或后台启动
openresty -c /path/to/simple_openresty/nginx.conf -g 'daemon on;'
```

### 2. 验证启动成功

```bash
curl http://localhost:8000/stats.json
```

看到类似输出说明启动成功：

```json
{"total_requests":0,"avg_request_length_chars":0,"per_ip_avg_length_chars":{},"per_ip_requests":{}}
```

### 3. 发送请求

```bash
curl -X POST http://localhost:8000/v1/chat/completions \
  -H "Content-Type: application/json" \
  -d '{"model":"glm-5.1-awq","messages":[{"role":"user","content":"你好"}]}'
```

### 4. 查看统计

```bash
curl -s http://localhost:8000/stats.json | python3 -m json.tool
```

输出示例：

```json
{
    "total_requests": 1,
    "avg_request_length_chars": 86.0,
    "per_ip_requests": {
        "127.0.0.1": 1
    },
    "per_ip_avg_length_chars": {
        "127.0.0.1": 86.0
    }
}
```

### 5. 停止

```bash
# 查找并停止所有 openresty 进程
killall openresty

# 或如果知道 PID
kill $(cat /var/run/openresty.pid)
```

---

## 配置项

所有配置集中在 `nginx.conf` 和 `conf/proxy_utils.lua` 中。

### nginx.conf

| 配置 | 位置 | 默认值 | 说明 |
|---|---|---|---|
| 监听端口 | `listen 8000` | 8000 | OpenResty 对外端口 |
| vLLM 后端 | `upstream vllm_backend` | 127.0.0.1:64000 | 上游推理服务地址 |
| 读超时 | `proxy_read_timeout 600s` | 600s | 长生成不中断 |
| 连接超时 | `proxy_connect_timeout 5s` | 5s | 连接上游超时 |

### conf/proxy_utils.lua（CONFIG_DEFAULTS）

| 配置项 | 默认值 | 说明 |
|---|---|---|
| `persist_interval_sec` | 60 | 落盘间隔（秒） |
| `stats_dir` | `/var/lib/openresty/stats` | 落盘文件目录 |

修改方式：编辑 `conf/proxy_utils.lua` 顶部的 `CONFIG_DEFAULTS` 表。

---

## 落盘文件

每 60 秒自动生成：

```
/var/lib/openresty/stats/stats_2026-06-29.json
```

格式：

```json
{
  "date": "2026-06-29",
  "since_start": {
    "total_requests": 100,
    "avg_request_length_chars": 512.3,
    "per_ip_requests": { "10.0.0.1": 60, "10.0.0.2": 40 },
    "per_ip_avg_length_chars": { "10.0.0.1": 480.1, "10.0.0.2": 560.7 }
  },
  "config": {
    "persist_interval_sec": 60,
    "stats_dir": "/var/lib/openresty/stats"
  },
  "collected_at": "2026-06-29T10:30:00Z"
}
```

> 注意：当前版本重启后统计会归零（不会从落盘文件恢复）。

---

## 运行测试

### 单元测试（不需要启动 nginx）

```bash
cd /path/to/simple_openresty

# 运行所有 Lua 测试
for f in scripts/test_*.lua; do resty "$f"; done

# 运行 nginx.conf 静态校验
python3 scripts/test_nginx_config.py
```

### 集成测试（需要启动 nginx）

```bash
# 1. 启动
openresty -c /path/to/simple_openresty/nginx.conf -g 'daemon on;'

# 2. 发送几个请求
for i in 1 2 3; do
  curl -s -X POST http://localhost:8000/v1/chat/completions \
    -H "Content-Type: application/json" \
    -d '{"messages":[{"role":"user","content":"test"}]}' \
    -o /dev/null
done

# 3. 验证统计
curl -s http://localhost:8000/stats.json | python3 -m json.tool
# → total_requests 应为 3

# 4. 验证落盘
cat /var/lib/openresty/stats/stats_$(date +%Y-%m-%d).json | python3 -m json.tool

# 5. 停止
killall openresty
```

---

## 常见问题

**Q: 请求返回 502 怎么办？**
A: 这是正常的 —— 502 表示 vLLM 后端（64000 端口）没启动或不可达。监控代理本身工作正常，统计仍然会被记录。

**Q: 如何修改 vLLM 后端地址？**
A: 编辑 `nginx.conf`，修改 `upstream vllm_backend` 里的 `server` 行。

**Q: 如何修改监听端口？**
A: 编辑 `nginx.conf`，修改 `listen 8000` 为想要的端口。

**Q: 如何修改落盘间隔？**
A: 编辑 `conf/proxy_utils.lua`，修改 `CONFIG_DEFAULTS.persist_interval_sec`。

**Q: 重启后统计数据会丢失吗？**
A: 是的，当前版本重启后统计归零。落盘文件保留在磁盘上，但不会自动恢复。

**Q: 如何查看访问日志？**
A: 日志在 `/var/log/openresty/access.log`，格式为 JSON。

---

## 技术文档

详见 [docs/technical.md](docs/technical.md)，包含架构图、模块详解、数据模型、测试设计等内容。
