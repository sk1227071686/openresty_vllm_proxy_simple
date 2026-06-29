# 部署指南 — 目标机一键初始化

本文档面向运维/部署同学，描述如何在**纯空白目标机**上从零部署 vLLM 监控代理。

## 1. 前提条件

目标机只需满足以下条件：

- ✅ OpenResty 已安装，确保 `openresty` 命令可用
- ✅ OpenResty 默认布局：`<安装根>/nginx/conf/mime.types` 存在

OpenResty 支持的安装根目录（脚本自动探测，优先级从高到低）：

| 探测方式 | 说明 |
|---|---|
| `openresty -V 2>&1` 解析 `--prefix` | 自动解析编译时的 `--prefix`，取其上层作为安装根 |
| `/app/openresty` | 包安装常见位置（**硬编码 fallback 第一候选**） |
| `/usr/local/openresty` | 源码/标准安装位置 |
| `/opt/openresty` | 部分发行版位置 |

> **零侵入承诺**：脚本不会修改、删除目标机上任何现有文件和目录，只能创建 `/app/openresty/vllm-proxy/` 并在其下新增。

## 2. 部署

###脚本随源码下发（推荐）

```bash
# 1. 把整个项目目录拷贝/clone 到目标机某临时位置（例如 /tmp/vllm-proxy-src）
scp -r ./ user@target:/tmp/vllm-proxy-src

# 2. 在目标机上执行部署
ssh user@target
cd /tmp/vllm-proxy-src
bash scripts/deploy_target_init.sh --start
```

### 方式 B：仅下载脚本

```bash
curl -sL <仓库raw地址>/scripts/deploy_target_init.sh -o deploy_target_init.sh
bash deploy_target_init.sh --source <源码目录> --start
```

## 3. 脚本说明

脚本 `scripts/deploy_target_init.sh` 遵循 **TDD 风格**：先探测、再校验、最后执行，任何一步失败都会 `exit 1` 并给出修复建议。

### 3.1 用法

```bash
bash deploy_target_init.sh [--source <源码目录>] [--start]
```

| 参数 | 说明 |
|---|---|
| `--source <dir>` | 本地源码目录（默认自动探测脚本所在位置的上层） |
| `--start` | 初始化完成后直接启动 openresty |
| `-h, --help` | 显示帮助 |

### 3.2 执行流程

```
┌──────────────────────────────────────────────────────────────────┐
│ 0. 解析参数（--source / --start）                                │
├──────────────────────────────────────────────────────────────────┤
│ 1. 自动探测源码目录                                              │
│    - 脚本在 <project>/scripts/ → 取上一层                       │
│    - 校验 nginx.conf + 6 个 Lua 模块存在                         │
├──────────────────────────────────────────────────────────────────┤
│ 2. 探测 OpenResty 安装位置                                       │
│    - 2.1 找 openresty 可执行文件（硬编码 3 个候选 + which）      │
│    - 2.2 解析安装根（openresty -V + 硬编码 fallback）            │
│    - 2.3 探测 site/lualib 目录                                   │
├──────────────────────────────────────────────────────────────────┤
│ 3. 部署目录布局                                                  │
│    - 3.1 创建目录（幂等：已存在则跳过）                          │
│    ·  /app/openresty/vllm-proxy/                                 │
│    ·  /app/openresty/vllm-proxy/conf/                            │
│    ·  /app/openresty/vllm-proxy/logs/                            │
│    ·  /app/openresty/vllm-proxy/stats/                           │
│    - 3.2 复制源码文件                                            │
│    ·  6 个 Lua 模块：同名先 .bak 备份再覆盖                      │
│    ·  nginx.conf：保留模式（不覆盖已有）                         │
├──────────────────────────────────────────────────────────────────┤
│ 4. 权限设置（worker 默认 nobody 运行）                           │
│    - conf/  → o+rx + o+r（worker require 时读取）                │
│    - logs/  → nobody:nogroup 755                                 │
│    - stats/ → nobody:nogroup 755                                 │
├──────────────────────────────────────────────────────────────────┤
│ 5. 端口占用检查                                                  │
│    - 动态从 nginx.conf 解析 listen 端口                          │
│    - 多方式探测（fuser / ss / netstat / /proc/net/tcp）          │
│    - 占用时警告并提示释放命令                                    │
├──────────────────────────────────────────────────────────────────┤
│ 6. 配置语法检查                                                  │
│    - openresty -t -c <部署后 nginx.conf>                         │
│    - 失败则 exit 1                                               │
├──────────────────────────────────────────────────────────────────┤
│ 7. 启动（可选，--start 触发）                                    │
│    - openresty -c <nginx.conf> -g 'daemon on;'                   │
│    - sleep 2 后 curl 验证 /stats.json                            │
│    - 成功/失败均给出后续命令提示                                 │
└──────────────────────────────────────────────────────────────────┘
```

### 3.3 关键设计决策

| 决策 | 理由 |
|---|---|
| 不覆盖已有 `nginx.conf` | 避免覆盖用户定制；首次部署无冲突 |
| Lua 模块备份后覆盖 | 保证版本同步，保留回滚点 |
| 多方式端口探测 | 兼容不同目标机工具链 |
| 动态解析 listen 端口 | 避免用户改端口后脚本仍检查 8000 |
| `/app/openresty` 为第一硬编码候选 | 匹配目标机包安装位置 |

## 4. 权限设计

| 路径 | 身份 | 所需权限 | 设置方式 |
|---|---|---|---|
| `//vllm-proxy/conf/` | worker (nobody) 读取 | o+rx + o+r | `chmod -R o+r; chmod o+rx` |
| `/app/openresty/vllm-proxy/logs/` | worker 写 + master 写 pid | `nobody:nogroup` 755 | `chown nobody:nogroup; chmod 755` |
| `/app/openresty/vll/` | worker 写 `.json` + `.tmp` | `nobody:nogroup` 755 | `chown nobody:nogroup; chmod 755` |

## 5. 常见场景

### 5.1 端口冲突

```bash
fuser 8000/tcp          # 查看占用 PID
fuser -k 8000/tcp       # 释放
```

### 5.2 OpenResty 不在标准位置

脚本通过 `openresty -V` 自动探测。如探测失败，请提交 issue 并附上 `openresty -V` 输出。

### 5.3 worker 身份不是 nobody

如果目标 openresty 在 `nginx.conf` 顶层有 `user www-data;`，worker 是 `www-data`。此时应把脚本里 `NOBODY_USER`/`NOBODY_GROUP` 调整为 `www-data`。

### 5.4 重复执行

脚本幂等：重复执行不会覆盖已有配置（`nginx.conf` 保留），仅同步新增/变化。

## 6. 服务生命周期管理

```bash
# 启动
openresty -c /app/openresty/vllm-proxy/nginx.conf -g 'daemon on;'

# 停止
killall openresty
# 或
openresty -c /app/openresty/vllm-proxy/nginx.conf -s stop

# 热重载（配置/lua 变更）
openresty -c /app/openresty/vllm-proxy/nginx.conf -s reload

# 查看日志
tail -f /app/openresty/vllm-proxy/logs/access.log
tail -f /app/openresty/vllm-proxy/logs/error.log

# 实时统计
curl -s http://localhost:8000/stats.json | python3 -m json.tool

# 落盘文件
cat /app/openresty/vllm-proxy/stats/stats_$(date +%Y-%m-%d).json | python3 -m json.tool
```

## 7. 故障排查

| 现象 | 检查 | 修复 |
|---|---|---|
| `openresty -t` 报找不到 mime.types | `ls <安装根>/nginx/conf/mime.types` | 安装根错误或 openresty 不完整 |
| worker 写日志/落盘 Permission denied | `ls -la /app/openresty/vllm-proxy/{logs,stats}` | chown nobody:nogroup |
| worker 读 conf/*.lua Permission denied | `ls -la /app/openresty/vllm-proxy/conf/` | chmod -R o+r |
| 启动报 `bind() failed (98: Address already in use)` | `fuser 8000/tcp` | `fuser -k 8000/tcp` |
| /stats.json 请求 503/502 | `tail logs/error.log` | 看 lua load err / mime 报错 |
| openresty 启动失败，无 master 进程 | 看启动命令输出 + error.log | 常见原因：mime.types 路径错 |
