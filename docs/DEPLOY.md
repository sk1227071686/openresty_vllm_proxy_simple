# 部署指南 — 目标机一键初始化

本文档面向运维/部署同学，描述如何在**纯空白目标机**上从零部署 vLLM 监控代理。

## 1. 前提条件

目标机只需满足以下任一条件即可：

- ✅ OpenResty 已安装，确保 `openresty` 命令可用
- ✅ OpenResty 默认布局：`<安装根>/nginx/conf/mime.types` 存在

OpenResty 支持的安装根目录（脚本自动探测，优先级从高到低）：

| 探测方式 | 说明 |
|---|---|
| `openresty -V 2>&1 \| grep --prefix=...` | 自动解析编译时的 `--prefix` |
| `/app/openresty` | 包安装常见位置 |
| `/usr/local/openresty` | 源码/标准安装位置 |
| `/opt/openresty` | 部分发行版位置 |

> **零侵入承诺**：脚本不会修改、删除目标机上任何现有文件和目录，只能创建 `/app/openresty/vllm-proxy/` 并在其下新增。

## 2部署

### 方式 A：脚本随源码下发（推荐）

```bash
# 1. 把整个项目目录拷贝/clone 到目标机某临时位置（例如 /tmp/vllm-proxy-src）
scp -r ./simple_openresty user@target:/tmp/vllm-proxy-src

# 2. 在目标机上执行部署
ssh user@target
cd /tmp/vllm-proxy-src
bash scripts/deploy_target_init.sh --start
```

执行脚本自动完成：
- 创建 `/app/openresty/vllm-proxy/{conf,logs,stats}` 目录
- 把 6 个 Lua 模块复制到 `/app/openresty/vllm-proxy/conf/`
- 把 `nginx.conf` 复制到 `/app/openresty/vllm-proxy/`
- 设置文件权限（`nobody:nogroup` 读写 logs/stats）
- 检查 8000 端口占用
- 检查 nginx.conf 语法
- 可选：启动 openresty 并验证 `/stats.json` 可访问

### 方式 B：仅下载脚本

如果已有 OpenResty 配置仓库，也可只取脚本：

```bash
# 在目标机
curl -sL <仓库raw地址>/scripts/deploy_target_init.sh -o deploy_target_init.sh
bash deploy_target_init.sh --source <源码目录> --start
```

## 3. 脚本完成的初始化清单

| 步骤 | 操作 | 备注 |
|---|---|---|
| 1. 探测 OpenResty 安装 | `openresty -V` 解析 `--prefix` + 硬编码 fallback | 找到 `<安装根>/nginx/conf/mime.types` |
| 2. 创建部署目录 | `mkdir -p /app/openresty/vllm-proxy/{conf,logs,stats}` | 幂等，已存在跳过 |
| 3. 部署 Lua 模块 | 6 个 `conf/*.lua` → `/app/openresty/vllm-proxy/conf/` | 同名文件先 `.bak` 备份 |
| 4. 部署 nginx.conf | 拷贝但不覆盖已有配置 | 首次部署通常无冲突 |
| 5. 设置权限 | `conf/` o+rx+r; `logs/`/`stats/` nobody:nogroup 755 | worker 默认 nobody |
| 6. 端口检查 | 检测 8000 端口是否占用 | 占用会警告，可后续释放 |
| 7. 语法检查 | `openresty -t -c .../nginx.conf` | 失败则退出 |
| 8. 启动（可选） | `--start` 参数触发 | 验证 `/stats.json` 响应 |

## 4. 权限设计

| 路径 | 身份 | 所需权限 | 设置方式 |
|---|---|---|---|
| `/app/openresty/vllm-proxy/conf/` | worker (nobody) 读取 | o+rx + o+r | `chmod -R o+r; chmod o+rx` |
| `/app/openresty/vllm-proxy/logs/` | worker 写 access_log/error_log + master 写 pid | `nobody:nogroup` 755 | `chown nobody:nogroup; chmod 755` |
| `/app/openresty/vllm-proxy/stats/` | worker 写落盘 `.json` + `.tmp` | `nobody:nogroup` 755 | `chown nobody:nogroup; chmod 755` |

## 5. 常见场景

### 5.1 端口冲突

```bash
# 查看谁占用了 8000
fuser 8000/tcp
# 释放
fuser -k 8000/tcp
```

### 5.2 OpenResty 不在标准位置

```bash
# 指向自定义 OpenResty 根目录
OPENRESTY_HOME=/opt/custom/openresty bash scripts/deploy_target_init.sh --start
```
> （当前版本通过 `openresty -V` 自动探测；如果探测失败，请提交 issue 并把 `openresty -V` 输出附上）

### 5.3 worker 身份不是 nobody

如果目标机 openresty 在 `nginx.conf` 顶层有 `user www-data;`，则 worker 是 `www-data`。此时应把脚本里 `NOBODY_USER`/`NOBODY_GROUP` 调整为 `www-data`。

### 5.4 重复

脚本幂等：重复执行不会覆盖已有配置（`nginx.conf` 保留），仅同步新增/变化。

## 6. 服务生命周期管理

```bash
# 启动
openresty -c /app/openresty/vllm-proxy/nginx.conf -g 'daemon on;'

# 停止
killall openresty
# 或干净停止：
openresty -c /app/openresty/vllm-proxy/nginx.conf -s stop

# 热重载（配置/lua 变更）
openresty -c /app/openresty/vllm-proxy/nginx.conf -s reload

# 查看日志
tail -f /app/openresty/vllm-proxy/logs/access.log
tail -f /app/openresty/vllm-proxy/logs/error.log

# 查看实时统计
curl -s http://localhost:8000/stats.json | python3 -m json.tool

# 查看落盘文件
cat /app/openresty/vllm-proxy/stats/stats_$(date +%Y-%m-%d).json | python3 -m json.tool
```

## 7. 故障排查

| 现象 | 检查 | 修复 |
|---|---|---|
| `openresty -t` 报找不到 mime.types | `ls <安装根>/nginx/conf/mime.types` | 安装根错误或 openresty 不完整 |
| worker 写日志/落盘 Permission denied | `ls -la /app/openresty/vllm-proxy/{logs,stats}` | chown nobody:nogroup |
| worker 读 conf/*.lua Permission denied | `ls -la /app/openresty/vllm-proxy/conf/` | chmod -R o+r |
| 启动报 `bind() failed (98: Address already in use)` | `fuser 80 | `fuser -k 8000/tcp` |
| /stats.json 请求 503/502 | `tail logs/error.log` | 看 lua load err / mime 报错 |
| openresty 启动失败，无 master 进程 | 看启动命令输出 + error.log | 常见原因：mime.types 路径错 |

---

## 附录：脚本选项参考

```
用法：bash deploy_target_init.sh [--source <源码目录>] [--start]

--source <dir>   本地源码目录（默认自动探测脚本所在位置的上层）
--start          初始化完成后直接启动 openresty
-h, --help       显示帮助
```
