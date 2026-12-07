#!/usr/bin/env bash
# ============================================================
#  Minecraft 基岩版服务器 + 网页管理面板  一键安装脚本
#  支持: Ubuntu / Debian / CentOS / Rocky / AlmaLinux
#  用法: bash install.sh          （或 curl -fsSL ... | bash）
# ============================================================
set -euo pipefail
trap 'echo -e "\n${R}[x] 安装失败（第 $LINENO 行）${N}" >&2' ERR

# ---------------- 可调参数（环境变量覆盖） ----------------
PANEL_PORT="${PANEL_PORT:-8899}"          # 网页面板端口
MC_PORT="${MC_PORT:-19132}"               # 游戏端口
MC_VERSION="${MC_VERSION:-latest}"        # 指定版本号，如 1.21.100.6
SERVER_DIR="${SERVER_DIR:-/opt/bedrock}"   # 服务端目录
PANEL_DIR="${PANEL_DIR:-/opt/mcpanel}"     # 面板目录
GLIBC_DIR="${GLIBC_DIR:-/opt/glibc-compat}" # glibc 兼容层目录
BDS_USER="${BDS_USER:-bedrock}"            # 运行服务端的系统用户
MC_SERVICE="${MC_SERVICE:-bedrock}"        # 服务端 systemd 服务名
PANEL_SERVICE="${PANEL_SERVICE:-mcpanel}"  # 面板 systemd 服务名
SERVER_NAME="${SERVER_NAME:-Bedrock Server}"
# ↓↓↓ 发布到 GitHub 后把这里改成你自己的仓库地址（curl | bash 模式要用它下载面板文件）
REPO_RAW="${REPO_RAW:-https://raw.githubusercontent.com/xiebao0715/mcpanel/main}"
DRY_RUN=0

for a in "$@"; do
  case "$a" in
    --dry-run) DRY_RUN=1 ;;
    -h|--help) sed -n '2,8p' "$0"; exit 0 ;;
    *) echo "未知参数: $a"; exit 1 ;;
  esac
done

# ---------------- 输出样式 ----------------
if [ -t 1 ]; then
  B=$'\033[1m'; G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[31m'; N=$'\033[0m'
else
  B=""; G=""; Y=""; R=""; N=""
fi
log()  { echo "${G}[+]${N} $*"; }
warn() { echo "${Y}[!]${N} $*"; }
die()  { echo "${R}[x]${N} $*" >&2; exit 1; }
step() { echo; echo "${B}== $* ==${N}"; }

# ---------------- 基础检查 ----------------
[ "$(id -u)" = "0" ] || die "请用 root 运行（sudo bash install.sh）"

command -v systemctl >/dev/null 2>&1 || die "需要 systemd（当前环境不支持）"
systemctl is-system-running >/dev/null 2>&1 || true

detect_pm() {
  if command -v apt-get >/dev/null 2>&1; then echo apt
  elif command -v dnf >/dev/null 2>&1; then echo dnf
  elif command -v yum >/dev/null 2>&1; then echo yum
  else echo none; fi
}
PM=$(detect_pm)
[ "$PM" = none ] && die "未找到 apt / dnf / yum"

ensure_pkgs() {
  local pkgs=("$@")
  case "$PM" in
    apt) DEBIAN_FRONTEND=noninteractive apt-get update -qq || true
         DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${pkgs[@]}" ;;
    dnf) dnf install -y -q "${pkgs[@]}" ;;
    yum) yum install -y -q "${pkgs[@]}" ;;
  esac
}

pick_python() {
  local cands=()
  [ -n "${PYBIN_OVERRIDE:-}" ] && cands+=("$PYBIN_OVERRIDE")
  [ -n "${PYBIN:-}" ] && cands+=("$PYBIN")
  for p in python3.13 python3.12 python3.11 python3.10 python3.9 python3.8 python3 \
           /usr/local/bin/python3 /usr/local/bin/python3.11 /usr/local/bin/python3.10 \
           /opt/python/bin/python3 /www/server/panel/pyenv/bin/python3; do
    command -v "$p" >/dev/null 2>&1 && cands+=("$(command -v "$p")")
    [ -x "$p" ] && cands+=("$p")
  done
  for c in "${cands[@]}"; do
    [ -x "$c" ] || continue
    if "$c" -c 'import sys;raise SystemExit(0 if sys.version_info[:2] >= (3,8) else 1)' 2>/dev/null; then
      echo "$c"; return 0
    fi
  done
  return 1
}

step "检查依赖"
have() { command -v "$1" >/dev/null 2>&1; }

fix_centos7_repos() {
  # CentOS 7 已 EOL，镜像站把 7.9.2009 的 repodata 删了，只能走 vault
  if [ -f /etc/redhat-release ] && grep -q " 7\." /etc/redhat-release 2>/dev/null; then
    warn "检测到 CentOS 7，尝试把软件源切到 vault.centos.org"
    sed -i 's|^mirrorlist=|#mirrorlist=|; s|^#baseurl=http://mirror.centos.org|baseurl=http://vault.centos.org|' /etc/yum.repos.d/CentOS-*.repo 2>/dev/null || true
    yum clean all >/dev/null 2>&1 || true
    return 0
  fi
  return 1
}

install_pkg() {
  case "$PM" in
    apt) DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@" >/dev/null 2>&1 ;;
    dnf) dnf install -y -q "$@" >/dev/null 2>&1 ;;
    yum) yum install -y -q "$@" >/dev/null 2>&1 ;;
  esac
}

try_install() {
  local pkg="$1" cmd="$2"
  have "$cmd" && return 0
  log "安装 $pkg…"
  install_pkg "$pkg" && have "$cmd" && return 0
  if fix_centos7_repos; then
    log "重试安装 $pkg…"
    install_pkg "$pkg" && have "$cmd" && return 0
  fi
  return 1
}

# 下载工具：curl / wget 有一个就行
if ! have curl && ! have wget; then
  try_install curl curl || try_install wget wget || die "需要 curl 或 wget 之一"
fi
have tar || try_install tar tar || die "需要 tar"

# Python 3.8+
if ! PYBIN=$(pick_python 2>/dev/null); then
  log "未找到 Python 3.8+，尝试安装…"
  install_pkg python3 >/dev/null 2>&1 || fix_centos7_repos
  install_pkg python3 >/dev/null 2>&1 || true
  PYBIN=$(pick_python) || die "需要 Python 3.8 或更高版本。CentOS 7 已停止维护且软件源失效，建议换 Ubuntu 22.04 / Debian 12；或用 PYBIN_OVERRIDE=/path/to/python3 bash install.sh 指定解释器"
fi
PYVER=$("$PYBIN" -c 'import sys;print("%d.%d"%sys.version_info[:2])')
log "Python $PYVER ($PYBIN)"
log "下载工具 $(have wget && echo wget || echo curl)"

# 解压工具：没有 unzip 就用 python 的 zipfile
if ! have unzip; then
  log "没有 unzip，改用 python 解压"
  UNZIP_MODE=python
else
  UNZIP_MODE=unzip
fi

ARCH=$(uname -m)
case "$ARCH" in
  x86_64|aarch64) ;;
  *) die "不支持的架构: $ARCH（仅支持 x86_64 / aarch64）" ;;
esac
log "架构 $ARCH"

# ---------------- 版本解析 ----------------
step "解析最新的 Bedrock 服务端版本"
fetch_json() {
  local url=$1
  if command -v curl >/dev/null 2>&1 && curl -fsSL --max-time 30 "$url" 2>/dev/null; then return 0; fi
  if command -v wget >/dev/null 2>&1 && wget -q -O - --timeout=30 "$url" 2>/dev/null; then return 0; fi
  if [ -n "${PYBIN:-}" ]; then
    "$PYBIN" - "$url" <<'PYEOF' 2>/dev/null && return 0
import sys, urllib.request
print(urllib.request.urlopen(sys.argv[1], timeout=30).read().decode())
PYEOF
  fi
  return 1
}

# 用 python 下载（老系统 curl 会卡死时最可靠）
download_with_python() {
  local url=$1 dest=$2
  "$PYBIN" - "$url" "$dest" <<'PYEOF'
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
            f.write(chunk)
            got += len(chunk)
            if total:
                pct = got * 100 // total
                if pct - mark >= 10:
                    mark = pct
                    print("  已下载 %d%%（%d/%d MB）" % (pct, got >> 20, total >> 20), flush=True)
    if total and os.path.getsize(tmp) != total:
        raise RuntimeError("大小不符")
    os.replace(tmp, dest)
except Exception as e:
    print("  下载失败:", e, file=sys.stderr)
    try: os.remove(tmp)
    except OSError: pass
    sys.exit(1)
PYEOF
}

VERSAJAX="https://raw.githubusercontent.com/Bedrock-OSS/BDS-Versions/main/versions.json"
if [ "$MC_VERSION" = "latest" ]; then
  MC_VERSION=$(fetch_json "$VERSAJAX" | tr -d ' \n' | grep -o '"stable":"[^"]*"' | head -1 | cut -d'"' -f4)
fi
[ -n "$MC_VERSION" ] || die "无法获取最新版本号，可用 MC_VERSION=1.21.100.6 手动指定"
META=$(fetch_json "https://raw.githubusercontent.com/Bedrock-OSS/BDS-Versions/main/linux/${MC_VERSION}.json") \
  || die "找不到版本 $MC_VERSION 的信息"
DL_URL=$(echo "$META" | tr -d ' \n' | grep -o '"download_url":"[^"]*"' | cut -d'"' -f4)
SHA1=$(echo "$META" | tr -d ' \n' | grep -o '"sha1":"[^"]*"' | cut -d'"' -f4)
[ -n "$DL_URL" ] || die "解析下载地址失败"
log "版本 $MC_VERSION"

if [ "$DRY_RUN" = "1" ]; then
  echo
  echo "试运行结束，没有做任何修改。将使用以下配置："
  echo "  版本        $MC_VERSION"
  echo "  游戏端口    $MC_PORT"
  echo "  面板端口    $PANEL_PORT"
  echo "  服务端目录  $SERVER_DIR"
  echo "  面板目录    $PANEL_DIR"
  echo "  下载地址    $DL_URL"
  exit 0
fi

if [ -d "$SERVER_DIR" ] && [ -f "$SERVER_DIR/server.properties" ]; then
  warn "检测到已存在的服务端：$SERVER_DIR（世界与现有配置会保留）"
  if [ -t 0 ]; then
    read -r -p "  继续覆盖服务端文件？[y/N] " ans
    [[ "$ans" =~ ^[Yy]$ ]] || die "已取消"
  else
    warn "非交互模式，直接继续"
  fi
fi

# ---------------- 系统用户与目录 ----------------
step "创建运行用户与目录"
id -u "$BDS_USER" >/dev/null 2>&1 || {
  useradd -r -m -d "/home/$BDS_USER" -s /sbin/nologin "$BDS_USER" 2>/dev/null || \
  useradd -r -d "/home/$BDS_USER" -s /sbin/nologin "$BDS_USER"
  log "已创建用户 $BDS_USER"
}
mkdir -p "$SERVER_DIR" "$PANEL_DIR/static" "$PANEL_DIR/backups" "$PANEL_DIR/downloads"

# ---------------- 下载与安装服务端 ----------------
step "下载 Bedrock 服务端 $MC_VERSION"
TMPZIP="/tmp/bedrock-server-${MC_VERSION}.zip"
NEED_DL=1
if [ -f "$TMPZIP" ] && [ -n "$SHA1" ] && [ "$(sha1sum "$TMPZIP" 2>/dev/null | cut -d' ' -f1)" = "$SHA1" ]; then
  NEED_DL=0
  log "已存在完整安装包，跳过下载"
fi
if [ "$NEED_DL" = "1" ]; then
  rm -f "$TMPZIP"
  log "从 minecraft.net 下载（约 100MB，耐心等）…"
  if command -v wget >/dev/null 2>&1; then
    wget -c --tries=3 --timeout=30 --progress=dot:giga -O "$TMPZIP" "$DL_URL" || true
  fi
  if [ ! -s "$TMPZIP" ]; then
    warn "wget 不可用或失败，改用 python 下载"
    rm -f "$TMPZIP"
    download_with_python "$DL_URL" "$TMPZIP" || true
  fi
  if [ ! -s "$TMPZIP" ] && command -v curl >/dev/null 2>&1; then
    warn "python 下载失败，最后尝试 curl"
    rm -f "$TMPZIP"
    curl -fL --retry 3 --connect-timeout 20 --max-time 1200 -o "$TMPZIP" "$DL_URL" || true
  fi
fi
[ -s "$TMPZIP" ] || die "下载失败：$DL_URL\n   可手动下载后放到 $TMPZIP 再重新运行"
if [ -n "$SHA1" ]; then
  GOT=$(sha1sum "$TMPZIP" | cut -d' ' -f1)
  if [ "$GOT" != "$SHA1" ]; then
    rm -f "$TMPZIP"
    die "SHA1 校验失败（期望 $SHA1，实际 $GOT），已删除下载文件"
  fi
  log "SHA1 校验通过"
fi

step "解压到 $SERVER_DIR"
OLD_PROPS=""
if [ -f "$SERVER_DIR/server.properties" ]; then
  OLD_PROPS="$SERVER_DIR/server.properties.bak"
  cp -f "$SERVER_DIR/server.properties" "$OLD_PROPS"
fi
if [ "${UNZIP_MODE:-unzip}" = "python" ]; then
  "$PYBIN" -m zipfile -e "$TMPZIP" "$SERVER_DIR"
else
  unzip -oq "$TMPZIP" -d "$SERVER_DIR"
fi
chmod +x "$SERVER_DIR/bedrock_server" 2>/dev/null || true

# ---------------- glibc 兼容层 ----------------
need_compat() {
  local out
  out=$(LD_LIBRARY_PATH=/ ldd "$SERVER_DIR/bedrock_server" 2>&1 || true)
  echo "$out" | grep -q "not found"
}

if [ "$ARCH" = "x86_64" ] && need_compat; then
  step "当前系统 glibc 过旧，安装兼容层"
  COMPAT_OK=0
  if [ -x "$GLIBC_DIR/lib64/ld-linux-x86-64.so.2" ]; then
    COMPAT_OK=1
  else
    DEB=$(curl -fsSL --max-time 30 http://deb.debian.org/debian/pool/main/g/glibc/ \
          | grep -oE 'libc6_2\.3[6-9][^"]*_amd64\.deb' | sort -uV | tail -1)
    if [ -n "$DEB" ]; then
      log "下载兼容库 $DEB"
      rm -rf /tmp/glibc-compat && mkdir -p /tmp/glibc-compat && cd /tmp/glibc-compat
      if curl -fsSL --max-time 120 -o libc6.deb "http://deb.debian.org/debian/pool/main/g/glibc/$DEB"; then
        ar x libc6.deb 2>/dev/null && tar -xf data.tar.* 2>/dev/null || true
        mkdir -p "$GLIBC_DIR/lib64"
        for f in libc.so.6 libm.so.6 libpthread.so.0 libdl.so.2 librt.so.1 libmvec.so.1 \
                 libutil.so.1 libresolv.so.2 libnss_files.so.2 libnss_dns.so.2; do
          cp -fL "lib/x86_64-linux-gnu/$f" "$GLIBC_DIR/lib64/$f" 2>/dev/null || true
        done
        cp -fL lib/x86_64-linux-gnu/ld-linux-x86-64.so.2 "$GLIBC_DIR/lib64/ld-linux-x86-64.so.2" 2>/dev/null && \
          chmod +x "$GLIBC_DIR/lib64/ld-linux-x86-64.so.2" && COMPAT_OK=1
      fi
      cd - >/dev/null
    fi
  fi
  if [ "$COMPAT_OK" = "1" ]; then
    log "兼容层就绪：$GLIBC_DIR"
    USE_COMPAT=1
  else
    warn "兼容层安装失败，服务端可能无法启动"
    USE_COMPAT=0
  fi
else
  USE_COMPAT=0
fi

# ---------------- server.properties ----------------
step "生成服务端配置"
PROPS="$SERVER_DIR/server.properties"
set_prop() {
  local k="$1" v="$2"
  if grep -qE "^[#]?${k}=" "$PROPS" 2>/dev/null; then
    sed -i "s|^[#]*${k}=.*|${k}=${v}|" "$PROPS"
  else
    echo "${k}=${v}" >> "$PROPS"
  fi
}
[ -f "$PROPS" ] || : > "$PROPS"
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
# 1.21.90 起默认走 nethernet（TCP 信令 + UDP 承载），需要固定 UDP 端口
if [ "$(printf '%s\n1.21.90\n' "$MC_VERSION" | sort -V | head -1)" = "1.21.90" ]; then
  set_prop "transport" "nethernet"
  set_prop "server-udp-ports" "$MC_PORT"
fi
if [ -n "${OLD_PROPS:-}" ] && [ -f "$OLD_PROPS" ]; then
  warn "原配置已备份到 $OLD_PROPS"
fi

# ---------------- 启动脚本与 systemd ----------------
step "配置后台服务"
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
chown -R "$BDS_USER:$BDS_USER" "$SERVER_DIR"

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

# ---------------- 安装面板 ----------------
step "部署网页管理面板"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f "$SCRIPT_DIR/app.py" ] && [ -f "$SCRIPT_DIR/static/index.html" ]; then
  cp -f "$SCRIPT_DIR/app.py" "$PANEL_DIR/app.py"
  cp -f "$SCRIPT_DIR/static/index.html" "$PANEL_DIR/static/index.html"
else
  log "本地没有面板文件，从仓库下载：$REPO_RAW"
  curl -fsSL --max-time 60 "$REPO_RAW/app.py" -o "$PANEL_DIR/app.py" || die "下载 app.py 失败"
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

systemctl daemon-reload
systemctl enable "$MC_SERVICE" "$PANEL_SERVICE" >/dev/null 2>&1 || true
systemctl reset-failed "$MC_SERVICE" 2>/dev/null || true
systemctl restart "$MC_SERVICE"
log "等待服务端启动…"
sleep 12
systemctl restart "$PANEL_SERVICE"
sleep 3

# ---------------- 防火墙 ----------------
step "配置防火墙"
if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
  firewall-cmd --permanent --add-port="${MC_PORT}/udp" >/dev/null 2>&1 || true
  firewall-cmd --permanent --add-port="${MC_PORT}/tcp" >/dev/null 2>&1 || true
  firewall-cmd --permanent --add-port="$((MC_PORT + 1))/udp" >/dev/null 2>&1 || true
  firewall-cmd --permanent --add-port="${PANEL_PORT}/tcp" >/dev/null 2>&1 || true
  firewall-cmd --reload >/dev/null 2>&1 || true
  log "firewalld 已放行 ${MC_PORT}/udp、${MC_PORT}/tcp、${PANEL_PORT}/tcp"
elif command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
  ufw allow "${MC_PORT}/udp" >/dev/null 2>&1 || true
  ufw allow "${MC_PORT}/tcp" >/dev/null 2>&1 || true
  ufw allow "${PANEL_PORT}/tcp" >/dev/null 2>&1 || true
  log "ufw 已放行 ${MC_PORT} 与 ${PANEL_PORT}"
else
  warn "未检测到启用的 firewalld/ufw，如启用请手动放行 ${MC_PORT}/udp、${MC_PORT}/tcp、${PANEL_PORT}/tcp"
fi
warn "云服务器还需在控制台「安全组」放行同样的端口"

# ---------------- 结果 ----------------
PUBIP=$(curl -fsS --max-time 8 https://api.ipify.org 2>/dev/null || curl -fsS --max-time 8 https://ifconfig.me 2>/dev/null || hostname -I 2>/dev/null | awk '{print $1}')
[ -n "$PUBIP" ] || PUBIP="<服务器公网IP>"
PANEL_PASS="（见 $PANEL_DIR/初始密码.txt）"
if [ -f "$PANEL_DIR/初始密码.txt" ]; then
  PANEL_PASS=$(head -1 "$PANEL_DIR/初始密码.txt" | sed 's/^面板登录密码：//')
fi

MC_STATE=$(systemctl is-active "$MC_SERVICE" 2>/dev/null || true)
PN_STATE=$(systemctl is-active "$PANEL_SERVICE" 2>/dev/null || true)
CUR_VER=$(grep -o '"version": *"[^"]*"' "$PANEL_DIR/runtime.json" 2>/dev/null | cut -d'"' -f4 || true)
[ -n "$CUR_VER" ] || CUR_VER="$MC_VERSION"

echo
echo "${G}============================================================${N}"
echo "${B}  安装完成${N}"
echo "${G}============================================================${N}"
echo "  游戏地址    ${B}${PUBIP}:${MC_PORT}${N}   （客户端「添加服务器」填这个）"
echo "  服务端版本  ${CUR_VER}   状态 ${MC_STATE}"
echo "  网页面板    ${B}http://${PUBIP}:${PANEL_PORT}${N}"
echo "  面板密码    ${B}${PANEL_PASS}${N}   状态 ${PN_STATE}"
echo "  数据目录    ${SERVER_DIR}   /   ${PANEL_DIR}"
echo "${G}------------------------------------------------------------${N}"
echo "  常用命令："
echo "    systemctl status ${MC_SERVICE}      查看服务端"
echo "    systemctl restart ${MC_SERVICE}     重启服务端"
echo "    journalctl -u ${MC_SERVICE} -f      查看日志"
echo "    systemctl restart ${PANEL_SERVICE}  重启面板"
echo "  提示：客户端版本必须与服务端版本一致（当前 ${CUR_VER}）。"
echo "${G}============================================================${N}"
