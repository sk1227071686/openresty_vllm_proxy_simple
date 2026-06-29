#!/usr/bin/env bash
#
# deploy_target_init.sh — 一键初始化并启动 vLLM 监控代理
#
# 设计原则：
#   1) 目标机视为"空白机器"，只保证 OpenResty 已包安装在 /app/openresty/ 下
#   2) 零侵入：不修改/删除目标机上任何现有文件和目录，只能在 /app/openresty/vllm-proxy/ 下新增
#   3) worker 默认以 nobody 运行（nginx.conf 无 user 指令），相关目录需 nobody 可写
#   4) 幂等：重复执行不会报错
#
# 用法：
#   bash deploy_target_init.sh [--source <源码目录>] [--start]
#
#   --source <dir>   本地源码目录（默认自动探测脚本所在位置的上层）
#   --start          初始化完成后直接启动 openresty
#
# 前置检查失败会直接 exit 1，并给出修复建议。

set -euo pipefail

# ============================================================
# 0. 解析参数
# ============================================================
START_AFTER_INIT=0
SOURCE_DIR=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --source)
      SOURCE_DIR="$2"; shift 2 ;;
    --start)
      START_AFTER_INIT=1; shift ;;
    -h|--help)
      sed -n '2,/^set -euo/p' "$0" | sed 's/^# \?//'; exit 0 ;;
    *)
      echo "未知参数: $1"; exit 1 ;;
  esac
done

# ============================================================
# 1. 自动探测源码目录
# ============================================================
if [[ -z "$SOURCE_DIR" ]]; then
  # 脚本自身所在位置 → 向上找到包含 nginx.conf 的目录
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  # 优先：脚本在 <project>/scripts/ 下
  if [[ -f "$SCRIPT_DIR/../nginx.conf" ]]; then
    SOURCE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
  # 次：脚本直接在 <project>/ 下
  elif [[ -f "$SCRIPT_DIR/nginx.conf" ]]; then
    SOURCE_DIR="$SCRIPT_DIR"
  else
    echo "[ERROR] 无法自动探测源码目录，请用 --source 指定"
    exit 1
  fi
fi

SOURCE_DIR="$(cd "$SOURCE_DIR" && pwd)"
echo "[INFO] 源码目录: $SOURCE_DIR"

# 校验源码目录结构
if [[ ! -f "$SOURCE_DIR/nginx.conf" ]]; then
  echo "[ERROR] $SOURCE_DIR/nginx.conf 不存在，请检查 --source 参数"
  exit 1
fi

for f in conf/proxy_utils.lua conf/init_by_lua.lua conf/init_worker_by_lua.lua \
         conf/access_by_lua.lua conf/log_by_lua.lua conf/admin_locations.lua; do
  if [[ ! -f "$SOURCE_DIR/$f" ]]; then
    echo "[ERROR] 缺少必要文件: $SOURCE_DIR/$f"
    exit 1
  fi
done

# ============================================================
# 2. 探测 OpenResty 安装位置
# ============================================================
echo "[INFO] 探测 OpenResty 安装..."

# 2.1 找 openresty 可执行文件
OPENRESTY_BIN=""
for cand in /app/openresty/bin/openresty /usr/local/openresty/bin/openresty /usr/bin/openresty; do
  if [[ -x "$cand" ]]; then
    OPENRESTY_BIN="$cand"
    break
  fi
done

# 兜底：用 which
if [[ -z "$OPENRESTY_BIN" ]]; then
  OPENRESTY_BIN="$(which openresty 2>/dev/null || true)"
fi

if [[ -z "$OPENRESTY_BIN" ]]; then
  echo "[ERROR] 找不到 openresty 可执行文件。请确认 OpenResty 已安装。"
  exit 1
fi
echo "[INFO] openresty 可执行文件: $OPENRESTY_BIN"

# 2.2 探测 OpenResty 安装根目录
#     openresty 可执行文件通常是 <prefix>/nginx/sbin/nginx，可能是软链。
#     策略：沿 BIN 向上找包含 nginx/conf/mime.types 的最近祖先。
OPENRESTY_PREFIX_DIR=""

# 先用 openresty -V 解析 --prefix
if "$OPENRESTY_BIN" -V >/dev/null 2>&1; then
  OPENRESTY_PREFIX_CONFIG="$("$OPENRESTY_BIN" -V 2>&1 | grep -oE "\-\-prefix=[^ ]+" | head -1 | sed 's/^--prefix=//')"
  # --prefix 指向的是 <root>/nginx，所以 <root> 是其上层
  if [[ -n "$OPENRESTY_PREFIX_CONFIG" ]]; then
    OPENRESTY_PREFIX_DIR="$(dirname "$OPENRESTY_PREFIX_CONFIG")"
  fi
fi

# 验证
if [[ -z "$OPENRESTY_PREFIX_DIR" ]] || [[ ! -f "$OPENRESTY_PREFIX_DIR/nginx/conf/mime.types" ]]; then
  # 回退：硬编码常见路径逐个尝试
  for cand in /app/openresty /usr/local/openresty /opt/openresty; do
    if [[ -f "$cand/nginx/conf/mime.types" ]]; then
      OPENRESTY_PREFIX_DIR="$cand"
      break
    fi
  done
fi

if [[ -z "$OPENRESTY_PREFIX_DIR" ]]; then
  echo "[ERROR] 找不到 OpenResty 安装根目录（应包含 nginx/conf/mime.types）"
  echo "       请确认 OpenResty 安装完整"
  exit 1
fi
echo "[INFO] OpenResty 安装根目录: $OPENRESTY_PREFIX_DIR"

# 2.3 探测 site/lualib 目录（用于 lua_package_path）
SITE_LUALIB_DIR=""
for cand in "$OPENRESTY_PREFIX_DIR/site/lualib" /app/openresty/site/lualib /usr/local/openresty/site/lualib; do
  if [[ -d "$cand" ]]; then
    SITE_LUALIB_DIR="$cand"
    break
  fi
done
if [[ -z "$SITE_LUALIB_DIR" ]]; then
  echo "[WARN] 未找到 site/lualib 目录，lua_package_path 可能不完整"
  echo "       如需使用，请手动创建: $OPENRESTY_PREFIX_DIR/site/lualib"
fi

# ============================================================
# 3. 部署目录布局（全部在 /app/openresty/vllm-proxy/ 下新增）
# ============================================================
DEPLOY_DIR="/app/openresty/vllm-proxy"
DEPLOY_CONF_DIR="$DEPLOY_DIR/conf"
DEPLOY_LOGS_DIR="$DEPLOY_DIR/logs"
DEPLOY_STATS_DIR="$DEPLOY_DIR/stats"

echo "[INFO] 部署目录: $DEPLOY_DIR"

# 3.1 创建目录（幂等：已存在则跳过）
#     关键：不能 rm/cp 已存在的同名目录
for d in "$DEPLOY_DIR" "$DEPLOY_CONF_DIR" "$DEPLOY_LOGS_DIR" "$DEPLOY_STATS_DIR"; do
  if [[ -e "$d" ]]; then
    if [[ ! -d "$d" ]]; then
      echo "[ERROR] $d 已存在但不是目录，请手动处理"
      exit 1
    fi
    echo "[SKIP] 目录已存在: $d"
  else
    mkdir -p "$d"
    echo "[OK]  创建目录: $d"
  fi
done

# 3.2 复制源码文件（只新增，不覆盖已存在的文件 —— 避免覆盖用户可能的定制）
#     策略：conf/ 下 lua 文件若已存在则备份后覆盖（因为这是首次部署，通常不会冲突）
#     nginx.conf 若已存在则跳过（避免覆盖用户定制）

copy_file() {
  local src="$1" dst="$2"
  local overwrite="$3"  # "yes" 或 "no"

  if [[ -f "$dst" ]]; then
    if [[ "$overwrite" == "no" ]]; then
      echo "[SKIP] 已存在（保留）: $dst"
      return 0
    fi
    # 备份
    local backup="$dst.bak.$(date +%Y%m%d%H%M%S)"
    cp "$dst" "$backup"
    echo "[BACKUP] $dst → $backup"
  fi
  cp "$src" "$dst"
  echo "[OK]  部署: $dst"
}

# 复制 6 个 Lua 模块（覆盖模式：首次部署通常无冲突）
for f in proxy_utils.lua init_by_lua.lua init_worker_by_lua.lua \
         access_by_lua.lua log_by_lua.lua admin_locations.lua; do
  copy_file "$SOURCE_DIR/conf/$f" "$DEPLOY_CONF_DIR/$f" "yes"
done

# 复制 nginx.conf（保留模式：不覆盖已有配置）
copy_file "$SOURCE_DIR/nginx.conf" "$DEPLOY_DIR/nginx.conf" "no"

# ============================================================
# 4. 权限设置（worker 以 nobody 运行）
# ============================================================
echo "[INFO] 设置文件权限..."

# 4.1 探测 nobody 用户是否存在
NOBODY_USER="nobody"
NOBODY_GROUP="nogroup"
if ! id "$NOBODY_USER" >/dev/null 2>&1; then
  # 某些系统用 nogroup 不存在，fallback 到 nobody 组
  NOBODY_GROUP="$NOBODY_USER"
fi
# 检查 nogroup 是否存在
if ! getent group "$NOBODY_GROUP" >/dev/null 2>&1; then
  NOBODY_GROUP="$NOBODY_USER"
fi
echo "[INFO] worker 运行身份: $NOBODY_USER:$NOBODY_GROUP"

# 4.2 conf/ 目录：worker 需要读取（require *.lua）
#      o+rx（遍历+读） + o+r（读文件）
chmod -R o+r "$DEPLOY_CONF_DIR"
chmod    o+rx "$DEPLOY_CONF_DIR"
echo "[OK]  conf/ 权限: o+rx + o+r"

# 4.3 logs/ 目录：worker 写 access_log/error_log，master 写 pid
#      nobody 需要 rw
chown -R "$NOBODY_USER:$NOBODY_GROUP" "$DEPLOY_LOGS_DIR"
chmod 755 "$DEPLOY_LOGS_DIR"
echo "[OK]  logs/ 权限: $NOBODY_USER:$NOBODY_GROUP 755"

# 4.4 stats/ 目录：worker 写 .json 和 .tmp
chown -R "$NOBODY_USER:$NOBODY_GROUP" "$DEPLOY_STATS_DIR"
chmod 755 "$DEPLOY_STATS_DIR"
echo "[OK]  stats/ 权限: $NOBODY_USER:$NOBODY_GROUP 755"

# 5. 端口占用检查
#    动态从部署后的 nginx.conf 解析 listen 端口（只取第一个）
DEPLOY_NGINX_CONF="$DEPLOY_DIR/nginx.conf"
LISTEN_PORT="$(grep -oE "listen\s+[0-9]+" "$DEPLOY_NGINX_CONF" 2>/dev/null | head -1 | grep -oE "[0-9]+")"
if [[ -z "$LISTEN_PORT" ]]; then
  LISTEN_PORT=8000
  echo "[WARN] 无法从 nginx.conf 解析 listen 端口，默认使用 8000"
fi
echo "[INFO] 检查端口 $LISTEN_PORT 是否被占用..."

# 尝试多种方式检测端口占用
port_in_use() {
  # 方式 1: fuser
  if command -v fuser >/dev/null 2>&1; then
    fuser "$1/tcp" >/dev/null 2>&1 && return 0
  fi
  # 方式 2: ss
  if command -v ss >/dev/null 2>&1; then
    ss -tln | grep -q ":$1 " && return 0
  fi
  # 方式 3: netstat
  if command -v netstat >/dev/null 2>&1; then
    netstat -tln 2>/dev/null | grep -q ":$1 " && return 0
  fi
  # 方式 4: /proc/net/tcp（最后手段）
  if [[ -r /proc/net/tcp ]]; then
    local port_hex
    port_hex=$(printf '%04X' "$1")
    grep -q " :$port_hex " /proc/net/tcp && return 0
  fi
  return 1
}

if port_in_use "$LISTEN_PORT"; then
  echo "[WARN] 端口 $LISTEN_PORT 已被占用"
  echo "       如需释放，请执行："
  echo "         fuser -k $LISTEN_PORT/tcp    # 或"
  echo "         kill <占用进程PID>"
  echo ""
  echo "       继续启动可能失败。是否仍要尝试启动？[y/N]"
  if [[ "${START_AFTER_INIT}" -eq 0 ]]; then
    echo "[INFO] 初始化完成，未启动。请手动释放端口后再启动。"
    START_AFTER_INIT=0
  else
    # 交互模式才询问；非交互则跳过启动
    if [[ -t 0 ]]; then
      read -r ans
      case "$ans" in
        y|Y) ;;
        *) START_AFTER_INIT=0 ;;
      esac
    else
      echo "[INFO] 非交互模式，跳过启动。请手动释放端口后启动。"
      START_AFTER_INIT=0
    fi
  fi
fi

# ============================================================
# 6. 配置语法检查
# ============================================================
echo "[INFO] 检查 nginx.conf 语法..."
if "$OPENRESTY_BIN" -c "$DEPLOY_DIR/nginx.conf" -t 2>&1; then
  echo "[OK]  配置语法检查通过"
else
  echo "[ERROR] 配置语法检查失败，请检查上方输出"
  exit 1
fi

# ============================================================
# 7. 启动（可选）
# ============================================================
if [[ "${START_AFTER_INIT}" -eq 1 ]]; then
  echo "[INFO] 启动 OpenResty..."
  "$OPENRESTY_BIN" -c "$DEPLOY_DIR/nginx.conf" -g 'daemon on;'
  sleep 2

  # 验证启动成功
  if curl -sf "http://localhost:$LISTEN_PORT/stats.json" >/dev/null 2>&1; then
    echo "[OK]  启动成功！"
    echo ""
    echo "       访问统计:  curl http://localhost:$LISTEN_PORT/stats.json"
    echo "       停止服务:  $OPENRESTY_BIN -c $DEPLOY_DIR/nginx.conf -s stop"
    echo "       或:        killall openresty"
  else
    echo "[WARN] 启动命令已发出，但 /stats.json 未响应"
    echo "       请检查日志: tail -f $DEPLOY_LOGS_DIR/error.log"
  fi
else
  echo ""
  echo "[DONE] 初始化完成。启动命令："
  echo "       $OPENRESTY_BIN -c $DEPLOY_DIR/nginx.conf -g 'daemon on;'"
  echo ""
  echo "       停止命令："
  echo "       $OPENRESTY_BIN -c $DEPLOY_DIR/nginx.conf -s stop"
  echo "       或:        killall openresty"
fi
