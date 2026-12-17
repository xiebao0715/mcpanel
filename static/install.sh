#!/usr/bin/env bash
# ============================================================
#  Minecraft 基岩版服务器 + 网页管理面板  一键安装脚本
#  支持 Ubuntu 20.04+ / Debian 11+ / CentOS 7+ / Rocky / AlmaLinux
#  用法:
#     bash install.sh                交互式安装（会逐步询问）
#     bash install.sh -y             全部使用默认值，不询问
#     bash install.sh --dry-run      只看计划，不改动系统
# ============================================================
set -euo pipefail
trap 'echo -e "\n${R:-}[x] 安装终止（第 $LINENO 行）${N:-}" >&2' ERR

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
# 国内镜像（BDS 官方下载在部分网络环境下不可达）
BDS_MIRROR="${BDS_MIRROR:-https://mirrors.coreyun.net}"
SOURCE="${SOURCE:-auto}"          # auto | mirror | official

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
    --mirror) BDS_MIRROR="$2"; SOURCE=mirror; shift ;;
    --official) SOURCE=official ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) echo "未知参数: $1（用 -h 查看帮助）"; exit 1 ;;
  esac
  shift
done
BDS_MIRROR="${BDS_MIRROR%/}"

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
have() { command -v "$1" >/dev/null 2>&1; }

# ---------------- 询问函数 ----------------
if [ -r /dev/tty ] && [ -t 1 ]; then INTERACTIVE=1; else INTERACTIVE=0; fi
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

GLIBC_VER=$(ldd --version 2>/dev/null | awk 'NR==1{for(i=NF;i>0;i--) if ($i ~ /^[0-9]+\.[0-9]+$/) {print $i; exit}}' || true)
[ -n "${GLIBC_VER:-}" ] || GLIBC_VER="未知"

install_pkg() {
  case "$PM" in
    apt) apt_update_once; DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@" >/dev/null 2>&1 ;;
    dnf) dnf install -y -q "$@" >/dev/null 2>&1 ;;
    yum) yum install -y -q "$@" >/dev/null 2>&1 ;;
  esac
}

apt_update_once() {
  [ "$PM" = "apt" ] || return 0
  [ "${APT_UPDATED:-0}" = "1" ] && return 0
  APT_UPDATED=1
  DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 || true
}

# CentOS 7 / RHEL 7 已于 2024 年停止维护，官方镜像源 404，必须先切归档源
prepare_repos() {
  [ "$PM" = "yum" ] || return 0
  grep -q "release 7\." /etc/redhat-release 2>/dev/null || return 0
  if grep -qs "vault.centos.org" /etc/yum.repos.d/CentOS-*.repo 2>/dev/null; then
    log "CentOS 7 软件源已是 vault 归档源"
    return 0
  fi
  warn "CentOS 7 已停止维护，正在把 yum 源切换到 vault.centos.org …"
  sed -i 's|^mirrorlist=|#mirrorlist=|; s|^#baseurl=http://mirror.centos.org|baseurl=http://vault.centos.org|' \
    /etc/yum.repos.d/CentOS-*.repo 2>/dev/null || true
  yum clean all >/dev/null 2>&1 || true
  log "软件源已切换"
}

try_install() {
  local pkg="$1" cmd="$2"
  have "$cmd" && return 0
  ask "缺少 $cmd，是否自动安装（$pkg）？" y || return 1
  log "正在安装 $pkg …"
  install_pkg "$pkg" && have "$cmd" && { log "$pkg 安装完成"; return 0; }
  warn "$pkg 安装失败"
  return 1
}

echo
echo "${G}${B}╔══════════════════════════════════════════════════════╗${N}"
echo "${G}${B}║   Minecraft 基岩版服务器 + 网页管理面板  安装向导    ║${N}"
echo "${G}${B}╚══════════════════════════════════════════════════════╝${N}"
echo
echo "  系统：$OS_NAME   ($ARCH)"
echo "  内核：$(uname -r)   glibc $GLIBC_VER"
echo "  磁盘：$(df -h / | awk 'NR==2{print $4" 可用"}')   内存：$(free -m 2>/dev/null | awk 'NR==2{print $2" MB"}')"
echo

# ---------------- 一、下载工具 ----------------
step "一、检查下载工具"
if [ "$PM" = "yum" ]; then prepare_repos; fi
if [ "$PM" = "apt" ]; then apt_update_once; fi

if have curl; then
  log "已找到 curl（下载主力）"
elif have wget; then
  log "已找到 wget（下载主力）"
else
  if ! try_install curl curl && ! try_install wget wget; then
    die "需要 curl 或 wget 之一，请先手动安装后重试"
  fi
fi

# 通用 http_text：取一小段文本（JSON 等），curl/wget/python 三级回退
http_text() {
  local url="$1"
  if have curl; then curl -fsSL --connect-timeout 15 --max-time 45 "$url" 2>/dev/null && return 0; fi
  if have wget; then wget -q -O - --timeout=30 --tries=2 "$url" 2>/dev/null && return 0; fi
  if [ -n "${PYBIN:-}" ] && [ -x "${PYBIN:-/nonexistent}" ]; then
    "$PYBIN" - "$url" <<'PYEOF' 2>/dev/null && return 0
import sys, urllib.request
req = urllib.request.Request(sys.argv[1], headers={"User-Agent": "mcpanel-installer"})
sys.stdout.write(urllib.request.urlopen(req, timeout=30).read().decode("utf-8", "replace"))
PYEOF
  fi
  return 1
}

# 大文件下载：curl → wget → python，带断点续传 / 卡死保护
download_file() {
  local url="$1" dest="$2" i pbar
  if [ -t 2 ]; then pbar="--progress-bar"; else pbar="-sS"; fi
  for i in 1 2 3; do
    if have curl; then
      if [ -s "$dest" ]; then
        curl -fL -C - "$pbar" --connect-timeout 20 --speed-limit 8000 --speed-time 30 \
             --retry 2 --retry-delay 3 --max-time 3600 -o "$dest" "$url" && return 0
      else
        curl -fL "$pbar" --connect-timeout 20 --speed-limit 8000 --speed-time 30 \
             --retry 2 --retry-delay 3 --max-time 3600 -o "$dest" "$url" && return 0
      fi
    elif have wget; then
      if [ -t 2 ]; then
        wget -c --tries=2 --timeout=30 --dns-timeout=15 --progress=dot:giga -O "$dest" "$url" && return 0
      else
        wget -q -c --tries=2 --timeout=30 --dns-timeout=15 -O "$dest" "$url" && return 0
      fi
    fi
    [ "$i" -lt 3 ] && sleep 2
  done
  if [ -n "${PYBIN:-}" ] && [ -x "${PYBIN:-/nonexistent}" ]; then
    warn "curl/wget 失败，改用 Python 下载"
    rm -f "$dest"
    "$PYBIN" - "$url" "$dest" <<'PYEOF' && return 0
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
  return 1
}

# ---------------- 二、Python ----------------
# 面板是一个纯标准库的 Python 3 程序，3.6 起即可运行（CentOS 7 自带 3.6.8）
py_ok() { "$1" -c 'import sys; raise SystemExit(0 if sys.version_info[:2] >= (3, 6) else 1)' >/dev/null 2>&1; }

pick_python() {
  local c
  for p in "${PYTHON_BIN:-}" python3.13 python3.12 python3.11 python3.10 python3.9 \
           python3.8 python3.7 python3.6 python3 python \
           /usr/local/bin/python3 /usr/local/bin/python3.11 /usr/local/bin/python3.10 \
           /opt/python/bin/python3 /www/server/panel/pyenv/bin/python3; do
    [ -n "$p" ] || continue
    c=$(command -v "$p" 2>/dev/null || true)
    [ -n "$c" ] && [ -x "$c" ] || continue
    if py_ok "$c"; then echo "$c"; return 0; fi
  done
  return 1
}

# ---------------- 三、版本计划 ----------------
step "二、确认安装内容"

GH_BASES=(
  "https://raw.githubusercontent.com/Bedrock-OSS/BDS-Versions/main"
  "https://cdn.jsdelivr.net/gh/Bedrock-OSS/BDS-Versions@main"
  "https://ghfast.top/https://raw.githubusercontent.com/Bedrock-OSS/BDS-Versions/main"
)
fetch_gh() {
  local path="$1" base out
  for base in "${GH_BASES[@]}"; do
    out=$(http_text "$base/$path" 2>/dev/null) || continue
    [ -n "$out" ] && { printf '%s' "$out"; return 0; }
  done
  return 1
}

PYBIN=$(pick_python 2>/dev/null || true)
if [ -z "${PYBIN:-}" ]; then
  # 版本信息用 Python 解析 JSON，先保证有 Python（详细检查在下一步）
  install_pkg python3 >/dev/null 2>&1 || true
  PYBIN=$(pick_python 2>/dev/null || true)
fi
[ -n "${PYBIN:-}" ] || PYBIN=""

jget() { # jget 'expr'   (stdin = json)
  "$PYBIN" -c "import json,sys
d = json.load(sys.stdin)
print($1)" 2>/dev/null
}

mirror_versions() { # 新→旧
  local body
  body=$(http_text "$BDS_MIRROR/api/v1/types/BEDROCK/versions" 2>/dev/null) || return 0
  [ -n "$body" ] || return 0
  printf '%s' "$body" | "$PYBIN" -c 'import json,sys
d=json.load(sys.stdin)
for v in d.get("game_versions",[]): print(v)' 2>/dev/null || true
}

mirror_meta() { # 输出 url / sha256 / size 三行
  local ver="$1" body
  body=$(http_text "$BDS_MIRROR/api/v1/types/BEDROCK/versions/$ver?limit=10&offset=0" 2>/dev/null) || return 1
  [ -n "$body" ] || return 1
  printf '%s' "$body" | "$PYBIN" -c 'import json,sys
d=json.load(sys.stdin)
for b in d.get("builds",[]):
    if not str(b.get("uuid","")).endswith("linux"): continue
    for f in b.get("files",[]):
        u=f.get("url","")
        if u.endswith(".zip"):
            print(u); print(f.get("sha256","")); print(f.get("size",0)); sys.exit(0)
sys.exit(1)' 2>/dev/null
}

MIRROR_VER_URL() { printf '%s/dl/Bedrock/%s/Linux%%E7%%89%%88/bedrock-server-%s.zip' "$BDS_MIRROR" "$1" "$1"; }

echo "  正在查询版本信息 …"
OFFICIAL_LATEST=""
if [ "$MC_VERSION" = "latest" ]; then
  VJSON=$(fetch_gh "versions.json" 2>/dev/null || true)
  [ -n "$VJSON" ] && OFFICIAL_LATEST=$(printf '%s' "$VJSON" | jget 'd.get("linux",{}).get("stable","")' || true)

  MVER_LIST=$(mirror_versions || true)
  MIRROR_LATEST=${MVER_LIST%%$'\n'*}

  if [ -n "$OFFICIAL_LATEST" ]; then
    if [ -n "$MIRROR_LATEST" ] && [ "$MIRROR_LATEST" != "$OFFICIAL_LATEST" ]; then
      if grep -qx "$OFFICIAL_LATEST" <<< "$MVER_LIST"; then
        MC_VERSION="$OFFICIAL_LATEST"
      else
        MC_VERSION="$MIRROR_LATEST"
        warn "官方最新 $OFFICIAL_LATEST 还没同步到镜像，改用镜像上的 $MIRROR_LATEST"
        warn "（服务端版本要和客户端一致，装完可在面板「版本」页切换）"
      fi
    else
      MC_VERSION="$OFFICIAL_LATEST"
    fi
  elif [ -n "$MIRROR_LATEST" ]; then
    MC_VERSION="$MIRROR_LATEST"
    warn "访问不了 GitHub，使用镜像版本 $MC_VERSION"
  fi
fi
[ -n "${MC_VERSION:-}" ] && [ "$MC_VERSION" != "latest" ] || \
  die "无法获取版本号。请检查网络，或用 --version 1.21.100.6 指定版本"

# 版本元数据（官方 GitHub 优先，失败则用镜像 API）
META=$(fetch_gh "linux/${MC_VERSION}.json" 2>/dev/null || true)
DL_URL=""; SHA1=""; SHA256=""; DL_SIZE=""
if [ -n "$META" ]; then
  DL_URL=$(printf '%s' "$META" | jget 'd.get("download_url","")' || true)
  SHA1=$(printf '%s' "$META" | jget 'd.get("sha1","")' || true)
  DL_SIZE=$(printf '%s' "$META" | jget 'd.get("size_in_bytes",0)' || true)
fi
MIRROR_URL="$(MIRROR_VER_URL "$MC_VERSION")"
if [ -z "$DL_URL" ] || [ -z "$SHA1" ]; then
  MMETA=$(mirror_meta "$MC_VERSION" 2>/dev/null || true)
  if [ -n "$MMETA" ]; then
    if [ -z "$DL_URL" ]; then DL_URL=$(printf '%s\n' "$MMETA" | sed -n 1p); fi
    SHA256=$(printf '%s\n' "$MMETA" | sed -n 2p)
    if [ -z "$DL_SIZE" ] || [ "$DL_SIZE" = "0" ]; then
      DL_SIZE=$(printf '%s\n' "$MMETA" | sed -n 3p)
    fi
  fi
fi
[ -n "$DL_URL" ] || die "解析下载地址失败，请检查网络或稍后重试"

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
port_busy() {
  local out
  if have ss; then out=$(ss -tuln 2>/dev/null || true)
  elif have netstat; then out=$(netstat -tuln 2>/dev/null || true)
  else return 1; fi
  awk -v p="$1" '{n=split($5,a,":"); if (a[n]==p) f=1} END{exit !f}' <<< "$out"
}
# 重复安装时，端口往往是被自己已装的服务占着，这种情况直接放行
RUN_MC_PORT=$(grep -m1 '^server-port=' "$SERVER_DIR/server.properties" 2>/dev/null | cut -d= -f2 | tr -d ' \r' || true)
RUN_PANEL_PORT=$(grep -m1 '^Environment=PANEL_PORT=' "/etc/systemd/system/${PANEL_SERVICE}.service" 2>/dev/null | sed 's/.*PANEL_PORT=//' | tr -d ' \r' || true)
for p in "$MC_PORT" "$PANEL_PORT"; do
  if port_busy "$p"; then
    if { [ "$p" = "${RUN_MC_PORT:-}" ] && systemctl is-active --quiet "$MC_SERVICE" 2>/dev/null; } || \
       { [ "$p" = "${RUN_PANEL_PORT:-}" ] && systemctl is-active --quiet "$PANEL_SERVICE" 2>/dev/null; }; then
      log "端口 $p 正被已安装的本服务占用（稍后会重启，不影响）"
    else
      warn "端口 $p 已被占用"
      ask "端口 $p 被占用，仍继续吗？（建议先释放端口）" n || die "已取消"
    fi
  fi
done

ask "确认按以上配置开始安装？" y || { echo; echo "已取消安装。"; exit 0; }

# ---------------- 四、运行环境 ----------------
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

if [ -z "${PYBIN:-}" ]; then
  warn "未检测到 Python 3.6 或更高版本（面板需要它）"
  install_pkg python3 || true
  PYBIN=$(pick_python 2>/dev/null || true)
  if [ -z "${PYBIN:-}" ]; then
    # Ubuntu 20.04 以前叫 python3.8，Debian 11 叫 python3
    for p in python3.8 python3.9 python3.10 python3.11 python39 python36; do
      install_pkg "$p" >/dev/null 2>&1 || true
      PYBIN=$(pick_python 2>/dev/null || true) && break
    done
  fi
  [ -n "${PYBIN:-}" ] || die "需要 Python 3.6+。请手动安装后重试：apt install python3 / yum install python3"
fi
log "Python 使用 $("$PYBIN" -V 2>&1 | awk '{print $2}')（$PYBIN）"
case "$("$PYBIN" -c 'import sys;print("%d.%d"%sys.version_info[:2])')" in
  3.6|3.7) warn "Python 3.6/3.7 已停止维护，面板能用，但建议以后升级系统获得新版 Python" ;;
esac

if ! have unzip; then
  install_pkg unzip >/dev/null 2>&1 || true
fi
if have unzip; then UNZIP_MODE=unzip; else log "没有 unzip，用 Python 内置模块解压"; UNZIP_MODE=python; fi

mkdir -p "$SERVER_DIR" "$PANEL_DIR/static" "$PANEL_DIR/backups" "$PANEL_DIR/downloads"

if [ -f "$SERVER_DIR/server.properties" ]; then
  warn "检测到已存在的服务端：$SERVER_DIR"
  ask "继续安装会覆盖服务端程序文件（世界存档和现有配置会保留），继续吗？" y || die "已取消"
fi

# ---------------- 五、下载 ----------------
step "四、下载服务端 $MC_VERSION"
TMPZIP="/tmp/bedrock-server-${MC_VERSION}.zip"

verify_zip() {
  local f="$1" got
  [ -s "$f" ] || return 1
  if [ -n "${DL_SIZE:-}" ] && [ "${DL_SIZE:-0}" != "0" ]; then
    [ "$(stat -c %s "$f")" = "$DL_SIZE" ] || return 1
  fi
  if [ -n "${SHA1:-}" ]; then
    got=$(sha1sum "$f" 2>/dev/null | cut -d' ' -f1)
    [ "$got" = "$SHA1" ] || { warn "SHA1 不符（期望 $SHA1，实际 $got）"; return 1; }
  elif [ -n "${SHA256:-}" ]; then
    got=$(sha256sum "$f" 2>/dev/null | cut -d' ' -f1)
    [ "$got" = "$SHA256" ] || { warn "SHA256 不符"; return 1; }
  fi
  return 0
}

if [ -f "$TMPZIP" ] && verify_zip "$TMPZIP"; then
  log "已存在完整的安装包，跳过下载"
else
  echo "  文件大小约 $(( ${DL_SIZE:-0} / 1048576 )) MB"
  ask "现在开始下载吗？" y || die "已取消"
  rm -f "$TMPZIP"

  case "$SOURCE" in
    official) SRC_LIST=("$DL_URL" "$MIRROR_URL") ;;
    mirror)   SRC_LIST=("$MIRROR_URL" "$DL_URL") ;;
    *)        SRC_LIST=("$MIRROR_URL" "$DL_URL") ;;
  esac

  OK=0
  for u in "${SRC_LIST[@]}"; do
    [ -n "$u" ] || continue
    case "$u" in
      *mirrors.*) log "从镜像下载：$u" ;;
      *)          log "从官方下载：$u" ;;
    esac
    if download_file "$u" "$TMPZIP" && verify_zip "$TMPZIP"; then OK=1; break; fi
    rm -f "$TMPZIP"
    warn "这个下载源不可用，自动换下一个"
  done
  [ "$OK" = "1" ] || die "下载失败。可以手动下载后放到 $TMPZIP 再重新运行：
    $DL_URL
  或者用 --mirror 指定镜像地址。"
  log "下载完成并通过校验"
fi

# ---------------- 六、解压 ----------------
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
if [ -n "$OLD_PROPS" ] && [ -f "$OLD_PROPS" ]; then
  # 压缩包里自带一份默认 server.properties，重复安装时把玩家原来的换回来
  cp -f "$OLD_PROPS" "$SERVER_DIR/server.properties"
  log "已恢复原有 server.properties（端口等仍按本次参数更新）"
fi

BIN_FILE=$(file -b "$SERVER_DIR/bedrock_server" 2>/dev/null || echo "")
case "$ARCH:$BIN_FILE" in
  aarch64:*x86-64*) die "官方 Linux 服务端只有 x86_64 版，当前是 aarch64，跑不起来。请换 x86_64 机器。" ;;
esac

# ---- glibc 兼容层 ----
need_compat() {
  local out
  out=$(ldd "$SERVER_DIR/bedrock_server" 2>&1 || true)
  echo "$out" | grep -q "not found"
}

install_compat() {
  local debs base list deb pre url tmpstaging
  COMPAT_BASE=""
  DEB=""
  for base in \
      "https://mirrors.aliyun.com/debian" \
      "https://mirrors.tuna.tsinghua.edu.cn/debian" \
      "https://deb.debian.org/debian" \
      "https://mirrors.ustc.edu.cn/debian"; do
    list=$(http_text "$base/pool/main/g/glibc/" 2>/dev/null || true)
    [ -n "$list" ] || continue
    for pre in '2\.36' '2\.31' '2\.28'; do
      DEB=$(printf '%s' "$list" | grep -oE "libc6_${pre}[^\"]*_amd64\.deb" | sort -uV | tail -1 || true)
      DEB=$(sed 's/&#43;/+/g; s/&amp;/\&/g' <<< "${DEB:-}")
      [ -n "$DEB" ] && { COMPAT_BASE="$base"; break 2; }
    done
  done
  [ -n "$DEB" ] || return 1

  url="$COMPAT_BASE/pool/main/g/glibc/$DEB"
  log "下载兼容库 $DEB（约 3 MB）"
  tmpstaging=$(mktemp -d /tmp/glibc-compat.XXXXXX)
  download_file "$url" "$tmpstaging/libc6.deb" || { rm -rf "$tmpstaging"; return 1; }

  # 纯 Python 解 .deb（ar + tar.xz），不依赖 ar / dpkg
  log "解出兼容库 …"
  "$PYBIN" - "$tmpstaging/libc6.deb" "$GLIBC_DIR/lib64" <<'PYEOF' || { rm -rf "$tmpstaging"; return 1; }
import io, os, posixpath, sys, tarfile

deb, dest = sys.argv[1], sys.argv[2]
LIBDIR = "lib/x86_64-linux-gnu/"
WANT = ["libc.so.6", "libm.so.6", "libpthread.so.0", "libdl.so.2", "librt.so.1",
        "libmvec.so.1", "libutil.so.1", "libresolv.so.2", "libnss_files.so.2",
        "libnss_dns.so.2", "ld-linux-x86-64.so.2"]

data = open(deb, "rb").read()
if data[:8] != b"!<arch>\n":
    sys.exit("不是 deb 包")
i, payload = 8, None
while i + 60 <= len(data):
    hdr = data[i:i + 60]
    name = hdr[:16].decode("utf-8", "replace").strip().rstrip("/")
    size = int(hdr[48:58].decode("ascii", "replace").strip() or 0)
    body = data[i + 60:i + 60 + size]
    if name.startswith("data.tar"):
        payload = body
        break
    i += 60 + size + (size % 2)
if payload is None:
    sys.exit("deb 里没有 data.tar")

os.makedirs(dest, exist_ok=True)

with tarfile.open(fileobj=io.BytesIO(payload), mode="r:*") as tar:
    members = {}
    for m in tar.getmembers():
        key = m.name[2:] if m.name.startswith("./") else m.name.lstrip("/")
        members[key] = m

    def resolve(name, depth=0):
        if depth > 8:
            return None
        m = members.get(name)
        if m is None:
            return None
        if m.isfile():
            f = tar.extractfile(m)
            return f.read() if f else None
        if m.issym():
            t = m.linkname
            if t.startswith("/"):
                t = t[1:]
            else:
                t = posixpath.normpath(posixpath.join(posixpath.dirname(name), t))
            return resolve(t, depth + 1)
        return None

    ok = 0
    for f in WANT:
        blob = resolve(LIBDIR + f)
        if blob is None:
            print("  缺少 " + f, file=sys.stderr)
            continue
        p = os.path.join(dest, f)
        with open(p, "wb") as out:
            out.write(blob)
        os.chmod(p, 0o755)
        ok += 1
if ok < len(WANT):
    sys.exit("兼容库不完整（%d/%d）" % (ok, len(WANT)))
PYEOF

  rm -rf "$tmpstaging"
  # 服务端按 /proc/self/exe 找 data/，用 ld.so 启动时指向兼容层目录，补个软链
  rm -rf "$GLIBC_DIR/lib64/data"
  [ -d "$SERVER_DIR/data" ] && ln -s "$SERVER_DIR/data" "$GLIBC_DIR/lib64/data" 2>/dev/null || true
  return 0
}

if [ "$ARCH" = "x86_64" ] && need_compat; then
  warn "系统 glibc $GLIBC_VER 太旧，官方服务端需要 2.26+"
  if ask "安装一份独立的 glibc 兼容层（约 3MB，不改动系统库）？" y; then
    if [ -x "$GLIBC_DIR/lib64/ld-linux-x86-64.so.2" ] && \
       ! "$GLIBC_DIR/lib64/ld-linux-x86-64.so.2" --library-path "$GLIBC_DIR/lib64" --list "$SERVER_DIR/bedrock_server" 2>&1 | grep -q "not found"; then
      log "兼容层已存在，直接复用"
    else
      rm -rf "$GLIBC_DIR/lib64"
      install_compat || die "兼容层安装失败。这款老系统建议直接换 Ubuntu 22.04 / Debian 12"
    fi
    if out=$("$GLIBC_DIR/lib64/ld-linux-x86-64.so.2" --library-path "$GLIBC_DIR/lib64" --list "$SERVER_DIR/bedrock_server" 2>&1) && ! echo "$out" | grep -q "not found"; then
      log "兼容层就绪：$GLIBC_DIR"
    else
      die "兼容层验证失败：$out"
    fi
  else
    die "没有 glibc 兼容层，该版本服务端无法在本机运行"
  fi
else
  log "系统 glibc 版本满足要求，无需兼容层"
fi

# ---------------- 七、配置 ----------------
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
# 重复安装时保留玩家已经在面板里改过的玩法/安全设置，只强制更新端口和名字
REINSTALL=0
[ -n "$OLD_PROPS" ] && REINSTALL=1
set_default_prop() {
  if [ "$REINSTALL" = "1" ] && grep -qE "^[#]?$1=" "$PROPS" 2>/dev/null; then
    return 0
  fi
  set_prop "$1" "$2"
}
set_prop "server-port" "$MC_PORT"
set_prop "server-portv6" "$((MC_PORT + 1))"
set_default_prop "server-name" "$SERVER_NAME"
set_default_prop "gamemode" "survival"
set_default_prop "difficulty" "easy"
set_default_prop "max-players" "10"
set_default_prop "online-mode" "false"
set_default_prop "allow-cheats" "true"
set_default_prop "allow-list" "false"
set_default_prop "view-distance" "16"
set_default_prop "tick-distance" "4"
set_default_prop "level-name" "BedrockWorld"
if [ "$(printf '%s\n' "$MC_VERSION" 1.21.90 | sort -V | sed -n 1p)" = "1.21.90" ]; then
  set_prop "transport" "nethernet"
  set_prop "server-udp-ports" "$MC_PORT"
fi
log "已写入 server.properties（端口 $MC_PORT）"

# ---------------- 八、服务 ----------------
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

# ---------------- 九、面板 ----------------
step "八、部署网页管理面板"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f "$SCRIPT_DIR/app.py" ] && [ -f "$SCRIPT_DIR/static/index.html" ]; then
  cp -f "$SCRIPT_DIR/app.py" "$PANEL_DIR/app.py"
  cp -f "$SCRIPT_DIR/static/index.html" "$PANEL_DIR/static/index.html"
  log "使用本地文件部署"
else
  log "从仓库下载面板文件：$REPO_RAW"
  for i in 1 2 3; do
    http_text "$REPO_RAW/app.py" > "$PANEL_DIR/app.py" && [ -s "$PANEL_DIR/app.py" ] && break
    sleep 2
  done
  for i in 1 2 3; do
    http_text "$REPO_RAW/static/index.html" > "$PANEL_DIR/static/index.html" && [ -s "$PANEL_DIR/static/index.html" ] && break
    sleep 2
  done
  [ -s "$PANEL_DIR/app.py" ] && [ -s "$PANEL_DIR/static/index.html" ] || die "下载面板文件失败，请检查网络或仓库地址"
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
Environment=MC_USER=$BDS_USER
Environment=PANEL_DIR=$PANEL_DIR
Environment=PANEL_PORT=$PANEL_PORT
Environment=BDS_MIRROR=$BDS_MIRROR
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
systemctl restart "$MC_SERVICE" || true
echo "  等待服务端启动（约 15 秒）…"
for i in $(seq 1 15); do
  sleep 1
  BOOT_LOG=$(journalctl -u "$MC_SERVICE" -n 40 --no-pager -o cat 2>/dev/null || true)
  case "$BOOT_LOG" in *"Server started"*) break ;; esac
done
if systemctl is-active --quiet "$MC_SERVICE"; then
  log "服务端已启动"
else
  warn "服务端可能启动失败，日志："
  journalctl -u "$MC_SERVICE" -n 15 --no-pager | sed 's/^/    /'
  ask "仍要继续安装面板吗？" y || die "已中止"
fi

systemctl restart "$PANEL_SERVICE" || true
for i in $(seq 1 10); do
  sleep 1
  systemctl is-active --quiet "$PANEL_SERVICE" && break
done
if systemctl is-active --quiet "$PANEL_SERVICE"; then
  if have curl && curl -fsS --max-time 5 "http://127.0.0.1:${PANEL_PORT}/" >/dev/null 2>&1; then
    log "面板已启动（http://127.0.0.1:${PANEL_PORT}）"
  else
    log "面板进程已启动"
  fi
else
  warn "面板启动异常，可稍后用 journalctl -u $PANEL_SERVICE 查看"
fi

# ---------------- 十、防火墙 ----------------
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
PUBIP=$(curl -fsS --max-time 8 https://api.ipify.org 2>/dev/null || \
        curl -fsS --max-time 8 https://ifconfig.me 2>/dev/null || \
        hostname -I 2>/dev/null | awk '{print $1}')
[ -n "${PUBIP:-}" ] || PUBIP="<服务器公网IP>"

PANEL_PASS="（见 $PANEL_DIR/初始密码.txt）"
for i in $(seq 1 10); do
  [ -f "$PANEL_DIR/初始密码.txt" ] && break
  sleep 1
done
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
