#!/usr/bin/env bash
# ============================================================
#  Minecraft 基岩版服务器 + 网页管理面板  一键安装脚本
#  支持 Ubuntu / Debian / CentOS / Rocky / AlmaLinux
#  用法:
#     bash install.sh                交互式安装（会逐步询问）
#     bash install.sh -y             全部使用默认值，不询问
#     bash install.sh --dry-run      只看计划，不改动系统
# ============================================================
set -euo pipefail
trap 'echo -e "\n${R}[x] 安装终止（第 $LINENO 行）${N}" >&2' ERR

# ---------------- 默认参数（环境变量可覆盖） ----------------
PANEL_PORT="${PANEL_PORT:-8899}"
MC_PORT="${MC_PORT:-19132}"
MC_VERSION="${MC_VERSION:-latest}"
SERVER_DIR="${SERVER_DIR:-/opt/bedrock}"
PANEL_DIR="${PANEL_DIR:-/opt/mcpanel}"
GLIBC_DIR="${GLIBC_DIR:-/opt/glibc-compat}"
BDS_USER="${BDS_USER:-bedrock}"
MC_SERVICE="${MC_SERVICE:-bedrock}"
PANEL_SERVICE="${PANEL_SERVICE:-mcpanel}"
SERVER_NAME="${SERVER_NAME:-Bedrock Server}"
REPO_RAW="${REPO_RAW:-https://raw.githubusercontent.com/xiebao0715/mcpanel/main}"

ASSUME_YES=0
DRY_RUN=0
while [ $# -gt 0 ]; do
  case "$1" in
    -y|--yes) ASSUME_YES=1 ;;
    --dry-run) DRY_RUN=1 ;;
    --panel-port) PANEL_PORT="$2"; shift ;;
    --game-port) MC_PORT="$2"; shift ;;
    --version) MC_VERSION="$2"; shift ;;
    --name) SERVER_NAME="$2"; shift ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "未知参数: $1（用 -h 查看帮助）"; exit 1 ;;
  esac
  shift
done

# ---------------- 颜色与输出 ----------------
if [ -t 1 ]; then
  B=$'\033[1m'; G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[31m'; C=$'\033[36m'; N=$'\033[0m'
else
  B=""; G=""; Y=""; R=""; C=""; N=""
fi
log()  { echo "  ${G}✔${N} $*"; }
warn() { echo "  ${Y}!${N} $*"; }
die()  { echo -e "\n${R}✘ $*${N}" >&2; exit 1; }
step() { echo; echo "${C}${B}▶ $*${N}"; }

# ---------------- 询问函数 ----------------
# ask "问题" 默认值(y/n)
if [ -r /dev/tty ]; then INTERACTIVE=1; else INTERACTIVE=0; fi
[ "$ASSUME_YES" = "1" ] && INTERACTIVE=0

ask() {
  local prompt="$1" def="${2:-y}" hint ans
  if [ "$INTERACTIVE" = "0" ]; then
    if [ "$def" = "y" ]; then log "$prompt —— 自动选择：是"; return 0; fi
    log "$prompt —— 自动选择：否"; return 1
  fi
  if [ "$def" = "y" ]; then hint="[Y/n]"; else hint="[y/N]"; fi
  while true; do
    printf "  ${B}?${N} %s %s " "$prompt" "$hint"
    read -r ans </dev/tty || ans=""
    ans=${ans:-$def}
    case "$ans" in
      y|Y|yes|YES|是) return 0 ;;
      n|N|no|NO|否) return 1 ;;
      *) echo "    请输入 y 或 n" ;;
    esac
  done
}

# ---------------- 环境检测 ----------------
[ "$(id -u)" = "0" ] || die "请用 root 运行：sudo bash install.sh"
command -v systemctl >/dev/null 2>&1 || die "当前系统没有 systemd，无法安装为服务"

detect_pm() {
  if command -v apt-get >/dev/null 2>&1; then echo apt
  elif command -v dnf >/dev/null 2>&1; then echo dnf
  elif command -v yum >/dev/null 2>&1; then echo yum
  else echo none; fi
}
PM=$(detect_pm)
[ "$PM" = "none" ] && die "找不到 apt / dnf / yum，无法安装依赖"

OS_NAME=$(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-未知}" || echo "未知")
ARCH=$(uname -m)
case "$ARCH" in
  x86_64|aarch64) ;;
  *) die "不支持的架构：$ARCH（仅支持 x86_64 / aarch64）" ;;
esac

GLIBC_VER=$(ldd --version 2>/dev/null | head -1 | grep -oE '[0-9]+\.[0-9]+$' || echo "未知")

echo
echo "${G}${B}╔══════════════════════════════════════════════════════╗${N}"
echo "${G}${B}║   Minecraft 基岩版服务器 + 网页管理面板  安装向导    ║${N}"
echo "${G}${B}╚══════════════════════════════════════════════════════╝${N}"
echo
echo "  系统：$OS_NAME   ($ARCH)"
echo "  内核：$(uname -r)   glibc $GLIBC_VER"
echo "  磁盘：$(df -h / | awk 'NR==2{print $4" 可用"}')   内存：$(free -m 2>/dev/null | awk 'NR==2{print $2" MB"}')"
echo

# ---------------- 下载工具 ----------------
step "一、检查下载工具"
have() { command -v "$1" >/dev/null 2>&1; }

install_pkg() {
  case "$PM" in
    apt) DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@" >/dev/null 2>&1 ;;
    dnf) dnf install -y -q "$@" >/dev/null 2>&1 ;;
    yum) yum install -y -q "$@" >/dev/null 2>&1 ;;
  esac
}

fix_centos7_repos() {
  if [ -f /etc/redhat-release ] && grep -q " 7\." /etc/redhat-release 2>/dev/null; then
    warn "检测到 CentOS 7（已于 2024 年停止维护），官方镜像源已失效"
    if ask "是否把软件源切换到 vault.centos.org（归档源）？" y; then
      sed -i 's|^mirrorlist=|#mirrorlist=|; s|^#baseurl=http://mirror.centos.org|baseurl=http://vault.centos.org|' \
        /etc/yum.repos.d/CentOS-*.repo 2>/dev/null || true
      yum clean all >/dev/null 2>&1 || true
      log "软件源已切换到 vault.centos.org"
      return 0
    fi
    return 1
  fi
  return 1
}

try_install() {
  local pkg="$1" cmd="$2"
  have "$cmd" && return 0
  ask "缺少 $cmd，是否自动安装（$pkg）？" y || return 1
  log "正在安装 $pkg …"
  install_pkg "$pkg" && have "$cmd" && { log "$pkg 安装完成"; return 0; }
  if fix_centos7_repos; then
    log "重试安装 $pkg …"
    install_pkg "$pkg" && have "$cmd" && { log "$pkg 安装完成"; return 0; }
  fi
  warn "$pkg 安装失败"
  return 1
}

if have wget; then
  log "已找到 wget（下载速度最快）"
elif have curl; then
  log "已找到 curl（wget 缺失时会自动改用 python 下载）"
else
  if ! try_install wget wget && ! try_install curl curl; then
    die "需要 wget 或 curl 之一，请先手动安装后重试"
  fi
fi

# ---------------- Python ----------------
pick_python() {
  local cands=() c
  [ -n "${PYBIN_OVERRIDE:-}" ] && cands+=("$PYBIN_OVERRIDE")
  [ -n "${PYBIN:-}" ] && cands+=("$PYBIN")
  for p in python3.13 python3.12 python3.11 python3.10 python3.9 python3.8 python3 \
           /usr/local/bin/python3 /usr/local/bin/python3.11 /usr/local/bin/python3.10 \
           /opt/python/bin/python3 /www/server/panel/pyenv/bin/python3; do
    c=$(command -v "$p" 2>/dev/null || true)
    [ -n "$c" ] && cands+=("$c")
  done
  for c in "${cands[@]}"; do
    [ -x "$c" ] || continue
    if "$c" -c 'import sys;raise SystemExit(0 if sys.version_info[:2] >= (3,8) else 1)' 2>/dev/null; then
      echo "$c"; return 0
    fi
  done
  return 1
}

fetch_json() {
  local url=$1
  if have curl && curl -fsSL --max-time 30 "$url" 2>/dev/null; then return 0; fi
  if have wget && wget -q -O - --timeout=30 "$url" 2>/dev/null; then return 0; fi
  if [ -n "${PYBIN:-}" ]; then
    "$PYBIN" - "$url" <<'PYEOF' 2>/dev/null && return 0
import sys, urllib.request
print(urllib.request.urlopen(sys.argv[1], timeout=30).read().decode())
PYEOF
  fi
  return 1
}

# ---------------- 版本计划 ----------------
step "二、确认安装内容"
if [ "$MC_VERSION" = "latest" ]; then
  echo "  正在查询最新稳定版 …"
  MC_VERSION=$(fetch_json "https://raw.githubusercontent.com/Bedrock-OSS/BDS-Versions/main/versions.json" \
    | tr -d ' \n' | grep -o '"stable":"[^"]*"' | head -1 | cut -d'"' -f4 || true)
fi
[ -n "${MC_VERSION:-}" ] && [ "$MC_VERSION" != "latest" ] || \
  die "无法获取版本号。请检查网络，或用 --version 1.21.100.6 指定版本"

META=$(fetch_json "https://raw.githubusercontent.com/Bedrock-OSS/BDS-Versions/main/linux/${MC_VERSION}.json") || \
  die "找不到版本 $MC_VERSION 的信息，请确认版本号是否正确"
DL_URL=$(echo "$META" | tr -d ' \n' | grep -o '"download_url":"[^"]*"' | cut -d'"' -f4)
SHA1=$(echo "$META" | tr -d ' \n' | grep -o '"sha1":"[^"]*"' | cut -d'"' -f4)
DL_SIZE=$(echo "$META" | tr -d ' \n' | grep -o '"size_in_bytes":[0-9]*' | cut -d: -f2)
[ -n "$DL_URL" ] || die "解析下载地址失败"

echo "  服务端版本    ${B}$MC_VERSION${N}（约 $(( ${DL_SIZE:-0} / 1048576 )) MB）"
echo "  游戏端口      ${B}$MC_PORT${N}（UDP/TCP，另占用 $((MC_PORT+1))/udp）"
echo "  面板端口      ${B}$PANEL_PORT${N}（TCP）"
echo "  服务端目录    $SERVER_DIR"
echo "  面板目录      $PANEL_DIR"
echo

if [ "$DRY_RUN" = "1" ]; then
  echo "${Y}这是试运行（--dry-run），没有做任何改动。${N}"
  exit 0
fi

# 端口占用检查
port_busy() { ss -tuln 2>/dev/null | awk '{print $5}' | grep -qE "[:.]$1$"; }
for p in "$MC_PORT" "$PANEL_PORT"; do
  if port_busy "$p"; then
    warn "端口 $p 已被占用"
    ask "端口 $p 被占用，仍继续吗？（建议先释放端口）" n || die "已取消"
  fi
done

ask "确认按以上配置开始安装？" y || { echo; echo "已取消安装。"; exit 0; }

# ---------------- 系统用户 ----------------
step "三、准备运行环境"
if id -u "$BDS_USER" >/dev/null 2>&1; then
  log "运行用户 $BDS_USER 已存在"
else
  if ask "创建专用系统用户 $BDS_USER 来运行服务端？" y; then
    useradd -r -m -d "/home/$BDS_USER" -s /sbin/nologin "$BDS_USER" 2>/dev/null || \
      useradd -r -d "/home/$BDS_USER" -s /sbin/nologin "$BDS_USER"
    log "已创建用户 $BDS_USER"
  else
    BDS_USER=root; warn "将使用 root 运行服务端（不推荐）"
  fi
fi

if ! PYBIN=$(pick_python); then
  warn "未检测到 Python 3.8 或更高版本（面板需要它）"
  if ! try_install python3 python3; then
    if fix_centos7_repos; then
      install_pkg python3 >/dev/null 2>&1 || true
    fi
  fi
  PYBIN=$(pick_python) || die "需要 Python 3.8+。CentOS 7 已停止维护，建议换用 Ubuntu 22.04 / Debian 12 后再装"
fi
log "Python 使用 $("$PYBIN" -V 2>&1 | awk '{print $2}')（$PYBIN）"

if have unzip; then
  UNZIP_MODE=unzip
else
  log "没有 unzip，稍后用 Python 内置模块解压"
  UNZIP_MODE=python
fi

mkdir -p "$SERVER_DIR" "$PANEL_DIR/static" "$PANEL_DIR/backups" "$PANEL_DIR/downloads"

if [ -f "$SERVER_DIR/server.properties" ]; then
  warn "检测到已存在的服务端：$SERVER_DIR"
  ask "继续安装会覆盖服务端程序文件（世界存档和现有配置会保留），继续吗？" y || die "已取消"
fi

# ---------------- 下载 ----------------
step "四、下载服务端 $MC_VERSION"
TMPZIP="/tmp/bedrock-server-${MC_VERSION}.zip"
NEED_DL=1
if [ -f "$TMPZIP" ] && [ -n "$SHA1" ] && [ "$(sha1sum "$TMPZIP" 2>/dev/null | cut -d' ' -f1)" = "$SHA1" ]; then
  NEED_DL=0
  log "已存在完整的安装包，跳过下载"
fi

if [ "$NEED_DL" = "1" ]; then
  echo "  文件大小约 $(( ${DL_SIZE:-0} / 1048576 )) MB，来源 minecraft.net 官方"
  ask "现在开始下载吗？" y || die "已取消"
  rm -f "$TMPZIP"

  if have wget; then
    wget -c --tries=3 --timeout=30 --progress=dot:giga -O "$TMPZIP" "$DL_URL" || true
  fi
  if [ ! -s "$TMPZIP" ]; then
    warn "wget 不可用或失败，改用 Python 下载"
    rm -f "$TMPZIP"
    "$PYBIN" - "$DL_URL" "$TMPZIP" <<'PYEOF' || true
import sys, os, urllib.request
url, dest = sys.argv[1], sys.argv[2]
req = urllib.request.Request(url, headers={"User-Agent": "mcpanel-installer"})
tmp = dest + ".part"
try:
    with urllib.request.urlopen(req, timeout=60) as r, open(tmp, "wb") as f:
        total = int(r.headers.get("Content-Length") or 0)
        got, mark = 0, -10
        while True:
            chunk = r.read(1 << 20)
            if not chunk:
                break
            f.write(chunk); got += len(chunk)
            if total:
                pct = got * 100 // total
                if pct - mark >= 10:
                    mark = pct
                    print("    已下载 %d%%（%d/%d MB）" % (pct, got >> 20, total >> 20), flush=True)
    if total and os.path.getsize(tmp) != total:
        raise RuntimeError("文件大小不符")
    os.replace(tmp, dest)
except Exception as e:
    print("    下载失败:", e, file=sys.stderr)
    try: os.remove(tmp)
    except OSError: pass
    sys.exit(1)
PYEOF
  fi
  if [ ! -s "$TMPZIP" ] && have curl; then
    warn "Python 下载失败，最后尝试 curl"
    rm -f "$TMPZIP"
    curl -fL --retry 3 --connect-timeout 20 --max-time 1200 -o "$TMPZIP" "$DL_URL" || true
  fi
fi

[ -s "$TMPZIP" ] || die "下载失败。可手动下载后放到 $TMPZIP 再重新运行：
    $DL_URL"

if [ -n "$SHA1" ]; then
  GOT=$(sha1sum "$TMPZIP" | cut -d' ' -f1)
  if [ "$GOT" != "$SHA1" ]; then
    rm -f "$TMPZIP"
    die "SHA1 校验失败（期望 $SHA1，实际 $GOT），已删除下载文件，请重试"
  fi
  log "SHA1 校验通过"
fi

# ---------------- 解压 ----------------
step "五、解压与兼容处理"
OLD_PROPS=""
if [ -f "$SERVER_DIR/server.properties" ]; then
  OLD_PROPS="$SERVER_DIR/server.properties.bak"
  cp -f "$SERVER_DIR/server.properties" "$OLD_PROPS"
  log "原配置已备份为 $OLD_PROPS"
fi

log "解压到 $SERVER_DIR …"
if [ "$UNZIP_MODE" = "python" ]; then
  "$PYBIN" -m zipfile -e "$TMPZIP" "$SERVER_DIR"
else
  unzip -oq "$TMPZIP" -d "$SERVER_DIR"
fi
chmod +x "$SERVER_DIR/bedrock_server" 2>/dev/null || true

# glibc 兼容层
need_compat() {
  local out
  out=$(LD_LIBRARY_PATH=/ ldd "$SERVER_DIR/bedrock_server" 2>&1 || true)
  echo "$out" | grep -q "not found"
}

if [ "$ARCH" = "x86_64" ] && need_compat; then
  warn "系统 glibc 版本过低（$GLIBC_VER），官方服务端需要 2.26 以上"
  if ask "安装一份独立的 glibc 兼容层（约 3MB，不会改动系统库）？" y; then
    COMPAT_OK=0
    if [ -x "$GLIBC_DIR/lib64/ld-linux-x86-64.so.2" ]; then
      COMPAT_OK=1
      log "兼容层已存在，直接复用"
    else
      DEB=$(curl -fsSL --max-time 30 http://deb.debian.org/debian/pool/main/g/glibc/ 2>/dev/null \
            | grep -oE 'libc6_2\.3[6-9][^"]*_amd64\.deb' | sort -uV | tail -1 || true)
      if [ -n "$DEB" ]; then
        log "下载兼容库 $DEB"
        rm -rf /tmp/glibc-compat && mkdir -p /tmp/glibc-compat
        if (cd /tmp/glibc-compat && curl -fsSL --max-time 120 -o libc6.deb \
              "http://deb.debian.org/debian/pool/main/g/glibc/$DEB" \
              && ar x libc6.deb 2>/dev/null && tar -xf data.tar.* 2>/dev/null); then
          mkdir -p "$GLIBC_DIR/lib64"
          for f in libc.so.6 libm.so.6 libpthread.so.0 libdl.so.2 librt.so.1 libmvec.so.1 \
                   libutil.so.1 libresolv.so.2 libnss_files.so.2 libnss_dns.so.2; do
            cp -fL "/tmp/glibc-compat/lib/x86_64-linux-gnu/$f" "$GLIBC_DIR/lib64/$f" 2>/dev/null || true
          done
          cp -fL /tmp/glibc-compat/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2 \
            "$GLIBC_DIR/lib64/ld-linux-x86-64.so.2" 2>/dev/null && \
            chmod +x "$GLIBC_DIR/lib64/ld-linux-x86-64.so.2" && COMPAT_OK=1
        fi
        rm -rf /tmp/glibc-compat
      fi
    fi
    [ "$COMPAT_OK" = "1" ] && log "兼容层就绪：$GLIBC_DIR" || die "兼容层安装失败，服务端无法启动"
  else
    die "没有 glibc 兼容层，该版本服务端无法在本机运行"
  fi
else
  log "系统 glibc 版本满足要求，无需兼容层"
fi

# ---------------- 配置 ----------------
step "六、生成服务端配置"
PROPS="$SERVER_DIR/server.properties"
[ -f "$PROPS" ] || : > "$PROPS"
set_prop() {
  local k="$1" v="$2"
  if grep -qE "^[#]?${k}=" "$PROPS" 2>/dev/null; then
    sed -i "s|^[#]*${k}=.*|${k}=${v}|" "$PROPS"
  else
    echo "${k}=${v}" >> "$PROPS"
  fi
}
set_prop "server-name" "$SERVER_NAME"
set_prop "server-port" "$MC_PORT"
set_prop "server-portv6" "$((MC_PORT + 1))"
set_prop "gamemode" "survival"
set_prop "difficulty" "easy"
set_prop "max-players" "10"
set_prop "online-mode" "false"
set_prop "allow-cheats" "true"
set_prop "allow-list" "false"
set_prop "view-distance" "16"
set_prop "tick-distance" "4"
set_prop "level-name" "BedrockWorld"
if [ "$(printf '%s\n1.21.90\n' "$MC_VERSION" | sort -V | head -1)" = "1.21.90" ]; then
  set_prop "transport" "nethernet"
  set_prop "server-udp-ports" "$MC_PORT"
fi
log "已写入 server.properties（端口 $MC_PORT）"

# ---------------- 服务 ----------------
step "七、配置开机自启服务"
cat > "$SERVER_DIR/start.sh" <<EOF
#!/bin/bash
cd $SERVER_DIR || exit 1
FIFO=$SERVER_DIR/console.fifo
rm -f "\$FIFO"; mkfifo -m 660 "\$FIFO" 2>/dev/null
exec 3<>"\$FIFO"
if [ -x "$GLIBC_DIR/lib64/ld-linux-x86-64.so.2" ]; then
  exec "$GLIBC_DIR/lib64/ld-linux-x86-64.so.2" --library-path "$GLIBC_DIR/lib64" "$SERVER_DIR/bedrock_server" <&3
else
  exec "$SERVER_DIR/bedrock_server" <&3
fi
EOF
cat > "$SERVER_DIR/stop.sh" <<EOF
#!/bin/bash
echo stop > $SERVER_DIR/console.fifo 2>/dev/null
for i in \$(seq 1 60); do pgrep -f "$SERVER_DIR/bedrock_server" >/dev/null || exit 0; sleep 1; done
exit 0
EOF
chmod 750 "$SERVER_DIR/start.sh" "$SERVER_DIR/stop.sh"
chown -R "$BDS_USER:$BDS_USER" "$SERVER_DIR" 2>/dev/null || true

cat > "/etc/systemd/system/${MC_SERVICE}.service" <<EOF
[Unit]
Description=Minecraft Bedrock Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$BDS_USER
Group=$BDS_USER
WorkingDirectory=$SERVER_DIR
ExecStart=$SERVER_DIR/start.sh
ExecStop=$SERVER_DIR/stop.sh
TimeoutStopSec=90
Restart=on-failure
RestartSec=10
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
log "服务文件：/etc/systemd/system/${MC_SERVICE}.service"

# ---------------- 面板 ----------------
step "八、部署网页管理面板"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f "$SCRIPT_DIR/app.py" ] && [ -f "$SCRIPT_DIR/static/index.html" ]; then
  cp -f "$SCRIPT_DIR/app.py" "$PANEL_DIR/app.py"
  cp -f "$SCRIPT_DIR/static/index.html" "$PANEL_DIR/static/index.html"
  log "使用本地文件部署"
else
  log "从仓库下载面板文件：$REPO_RAW"
  curl -fsSL --max-time 60 "$REPO_RAW/app.py" -o "$PANEL_DIR/app.py" || die "下载 app.py 失败，请检查网络或仓库地址"
  curl -fsSL --max-time 60 "$REPO_RAW/static/index.html" -o "$PANEL_DIR/static/index.html" || die "下载 index.html 失败"
fi
chmod 644 "$PANEL_DIR/app.py" "$PANEL_DIR/static/index.html"

cat > "/etc/systemd/system/${PANEL_SERVICE}.service" <<EOF
[Unit]
Description=Minecraft Bedrock Web Panel
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=$PANEL_DIR
Environment=MC_DIR=$SERVER_DIR
Environment=MC_SERVICE=$MC_SERVICE
Environment=PANEL_DIR=$PANEL_DIR
Environment=PANEL_PORT=$PANEL_PORT
ExecStart=$PYBIN $PANEL_DIR/app.py
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
log "服务文件：/etc/systemd/system/${PANEL_SERVICE}.service"

systemctl daemon-reload
if ask "是否设置开机自启？" y; then
  systemctl enable "$MC_SERVICE" "$PANEL_SERVICE" >/dev/null 2>&1 || true
  log "已设置开机自启"
fi

step "九、启动服务"
systemctl reset-failed "$MC_SERVICE" 2>/dev/null || true
systemctl restart "$MC_SERVICE"
echo "  等待服务端启动（约 10 秒）…"
sleep 12
if systemctl is-active --quiet "$MC_SERVICE"; then
  log "服务端已启动"
else
  warn "服务端可能启动失败，日志："
  journalctl -u "$MC_SERVICE" -n 8 --no-pager | sed 's/^/    /'
  ask "仍要继续安装面板吗？" y || die "已中止"
fi

systemctl restart "$PANEL_SERVICE"
sleep 3
systemctl is-active --quiet "$PANEL_SERVICE" && log "面板已启动" || warn "面板启动异常，可稍后用 journalctl -u $PANEL_SERVICE 查看"

# ---------------- 防火墙 ----------------
step "十、防火墙"
if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
  if ask "自动放行 firewalld 端口（$MC_PORT/udp、$MC_PORT/tcp、$PANEL_PORT/tcp）？" y; then
    firewall-cmd --permanent --add-port="${MC_PORT}/udp" >/dev/null 2>&1 || true
    firewall-cmd --permanent --add-port="${MC_PORT}/tcp" >/dev/null 2>&1 || true
    firewall-cmd --permanent --add-port="$((MC_PORT + 1))/udp" >/dev/null 2>&1 || true
    firewall-cmd --permanent --add-port="${PANEL_PORT}/tcp" >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true
    log "firewalld 已放行"
  fi
elif command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
  if ask "自动放行 ufw 端口（$MC_PORT、$PANEL_PORT）？" y; then
    ufw allow "${MC_PORT}/udp" >/dev/null 2>&1 || true
    ufw allow "${MC_PORT}/tcp" >/dev/null 2>&1 || true
    ufw allow "${PANEL_PORT}/tcp" >/dev/null 2>&1 || true
    log "ufw 已放行"
  fi
else
  log "未检测到启用中的防火墙"
fi
warn "云服务器请记得在控制台「安全组」也放行 $MC_PORT 与 $PANEL_PORT"

# ---------------- 汇总 ----------------
PUBIP=$(curl -fsS --max-time 8 https://api.ipify.org 2>/dev/null || curl -fsS --max-time 8 https://ifconfig.me 2>/dev/null || hostname -I 2>/dev/null | awk '{print $1}')
[ -n "${PUBIP:-}" ] || PUBIP="<服务器公网IP>"

PANEL_PASS="（见 $PANEL_DIR/初始密码.txt）"
if [ -f "$PANEL_DIR/初始密码.txt" ]; then
  PANEL_PASS=$(head -1 "$PANEL_DIR/初始密码.txt" | sed 's/^面板登录密码：//')
fi
CUR_VER=$(grep -o '"version": *"[^"]*"' "$PANEL_DIR/runtime.json" 2>/dev/null | cut -d'"' -f4 || true)
[ -n "$CUR_VER" ] || CUR_VER="$MC_VERSION"
MC_STATE=$(systemctl is-active "$MC_SERVICE" 2>/dev/null || true)
PN_STATE=$(systemctl is-active "$PANEL_SERVICE" 2>/dev/null || true)

echo
echo "${G}╔══════════════════════════════════════════════════════╗${N}"
echo "${G}║                  ${B}安装完成${N}${G}                           ║${N}"
echo "${G}╚══════════════════════════════════════════════════════╝${N}"
echo "  ${B}游戏地址${N}    ${G}${PUBIP}:${MC_PORT}${N}   ← 客户端「添加服务器」填这个"
echo "  服务端版本  $CUR_VER  状态：$MC_STATE"
echo "  ${B}网页面板${N}    ${G}http://${PUBIP}:${PANEL_PORT}${N}"
echo "  ${B}面板密码${N}    ${G}${PANEL_PASS}${N}   状态：$PN_STATE"
echo "  数据目录    $SERVER_DIR"
echo "              $PANEL_DIR"
echo "${Y}──────────────────────────────────────────────────────${N}"
echo "  常用命令："
echo "    systemctl status $MC_SERVICE      # 服务端状态"
echo "    systemctl restart $MC_SERVICE     # 重启服务端"
echo "    journalctl -u $MC_SERVICE -f      # 看日志"
echo "    systemctl restart $PANEL_SERVICE  # 重启面板"
echo "  提醒：客户端版本必须与服务端一致（当前 $CUR_VER）"
echo "${G}══════════════════════════════════════════════════════${N}"
