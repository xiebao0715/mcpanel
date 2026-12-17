#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Minecraft 基岩版服务器管理面板
单文件、仅标准库：服务控制 / 世界管理 / 配置 / 版本升级 / 控制台
"""
import hashlib
import hmac
import json
import os
import re
import secrets
import shutil
import subprocess
import sys
import tarfile
import threading
import time
import zipfile
from http.server import BaseHTTPRequestHandler, HTTPServer
from socketserver import ThreadingMixIn
from urllib.parse import urlparse, parse_qs

try:                                   # Python 3.7+
    from http.server import ThreadingHTTPServer
except ImportError:                    # Python 3.6（CentOS 7 自带）
    class ThreadingHTTPServer(ThreadingMixIn, HTTPServer):
        daemon_threads = True
        allow_reuse_address = True

BASE = os.environ.get("PANEL_DIR", "/opt/mcpanel")
MC = os.environ.get("MC_DIR", "/opt/bedrock")
PROPS = os.path.join(MC, "server.properties")
FIFO = os.path.join(MC, "console.fifo")
WORLDS = os.path.join(MC, "worlds")
BACKUPS = os.path.join(BASE, "backups")
DOWNLOADS = os.path.join(BASE, "downloads")
STATIC = os.path.join(BASE, "static")
CONFIG = os.path.join(BASE, "config.json")
PLAYSTATS = os.path.join(BASE, "players.json")
RUNTIME = os.path.join(BASE, "runtime.json")
SERVICE = os.environ.get("MC_SERVICE", "bedrock")
MC_USER = os.environ.get("MC_USER", "bedrock")
PYTHON = sys.executable or "python3"
KEEP_ON_UPGRADE = {"worlds", "server.properties", "allowlist.json", "permissions.json", "logs"}
PERMS = os.path.join(MC, "permissions.json")
ALLOW = os.path.join(MC, "allowlist.json")
VERSIONS_JSON = "https://raw.githubusercontent.com/Bedrock-OSS/BDS-Versions/main/versions.json"
VERSION_META = "https://raw.githubusercontent.com/Bedrock-OSS/BDS-Versions/main/linux/%s.json"
VERSIONS_SOURCES = [
    VERSIONS_JSON,
    "https://cdn.jsdelivr.net/gh/Bedrock-OSS/BDS-Versions@main/versions.json",
    "https://ghfast.top/https://raw.githubusercontent.com/Bedrock-OSS/BDS-Versions/main/versions.json",
]
BDS_MIRROR = os.environ.get("BDS_MIRROR", "https://mirrors.coreyun.net").rstrip("/")

TOKENS = {}
FAILS = {}
JOBS = {}
LOCK = threading.Lock()


# ---------------------------------------------------------------- 基础工具
def run(cmd, timeout=60, input_text=None):
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                           universal_newlines=True, timeout=timeout, input=input_text)
        return p.returncode, p.stdout or ""
    except subprocess.TimeoutExpired:
        return 124, "timeout"
    except Exception as e:  # noqa
        return 1, str(e)


def read_json(path, default):
    try:
        with open(path, "r", encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return default


def write_json(path, data):
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False, indent=2)
    os.replace(tmp, path)


def ensure_dirs():
    for d in (BASE, BACKUPS, DOWNLOADS, STATIC):
        os.makedirs(d, exist_ok=True)


def svc_active():
    rc, out = run(["systemctl", "is-active", SERVICE], 10)
    return out.strip() or "unknown"


def svc_since():
    rc, out = run(["systemctl", "show", "-p", "ActiveEnterTimestamp", SERVICE], 10)
    m = re.search(r"=(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})", out)
    return m.group(1) if m else ""


def journal(lines=200, since_ts=None):
    cmd = ["journalctl", "-u", SERVICE, "--no-pager", "-o", "cat"]
    if since_ts:
        cmd += ["--since", "@%d" % int(since_ts)]
    else:
        cmd += ["-n", str(int(lines))]
    rc, out = run(cmd, 25)
    return [l for l in out.splitlines() if l.strip()]


def read_props():
    data = {}
    if not os.path.exists(PROPS):
        return data
    with open(PROPS, "r", encoding="utf-8", errors="replace") as f:
        for line in f:
            line = line.rstrip("\n")
            if not line or line.lstrip().startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            data[k.strip()] = v.strip()
    return data


def write_props(new_vals):
    """在保留注释与顺序的前提下更新键值。"""
    lines = []
    seen = set()
    if os.path.exists(PROPS):
        with open(PROPS, "r", encoding="utf-8", errors="replace") as f:
            lines = f.read().splitlines()
    out = []
    for line in lines:
        s = line.strip()
        if s and not s.startswith("#") and "=" in s:
            k = s.split("=", 1)[0].strip()
            if k in new_vals:
                out.append("%s=%s" % (k, str(new_vals[k])))
                seen.add(k)
                continue
        out.append(line)
    for k, v in new_vals.items():
        if k not in seen:
            out.append("%s=%s" % (k, str(v)))
    with open(PROPS, "w", encoding="utf-8") as f:
        f.write("\n".join(out) + "\n")
    # 服务端以专用用户运行
    run(["chown", "%s:%s" % (MC_USER, MC_USER), PROPS], 10)


def _fifo_send(payload):
    """非阻塞写控制台管道：服务端没在跑时立即失败，而不是把线程卡死。"""
    if not os.path.exists(FIFO):
        return "控制台管道不存在（服务未启动过？）"
    try:
        fd = os.open(FIFO, os.O_WRONLY | os.O_NONBLOCK)
    except OSError as e:
        return "写入控制台失败: %s（服务端可能没在运行）" % e
    try:
        os.write(fd, payload.encode())
    except OSError as e:
        return "写入控制台失败: %s" % e
    finally:
        os.close(fd)
    return None


def console(cmd, wait=1.2):
    """向服务器控制台发送命令，返回这段时间新增的日志。"""
    err = _fifo_send(cmd + "\n")
    if err:
        return [err]
    ts = int(time.time())
    time.sleep(wait)
    return journal(since_ts=ts)


def current_version():
    info = read_json(RUNTIME, {})
    if info.get("version"):
        return info["version"]
    for line in reversed(journal(400)):
        m = re.search(r"Version:\s*([0-9.]+)", line)
        if m:
            return m.group(1)
    return "未知"


def players():
    """从最近的日志中重建当前在线玩家。"""
    joined = {}
    for line in journal(4000):
        m = re.search(r"Player (connected|disconnected):\s*([^,\n]+)", line)
        if m:
            name = m.group(2).strip()
            if m.group(1) == "connected":
                joined[name] = True
            else:
                joined.pop(name, None)
    return sorted(joined.keys())


def read_list(path):
    try:
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
        return data if isinstance(data, list) else []
    except Exception:
        return []


def write_list(path, data):
    write_json(path, data)
    run(["chown", "%s:%s" % (MC_USER, MC_USER), path], 10)


def _line_ts(line):
    m = re.match(r"\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})", line)
    if not m:
        return None
    try:
        return time.mktime(time.strptime(m.group(1), "%Y-%m-%d %H:%M:%S"))
    except Exception:
        return None


def update_play_stats():
    """增量解析日志，累计每个 XUID 的游玩时长与最后在线时间。"""
    st = read_json(PLAYSTATS, {"processed": 0, "players": {}})
    db = st.setdefault("players", {})
    last_ts = st.get("processed", 0)
    changed = False

    def close(info, ts):
        if info.get("session"):
            info["total"] = info.get("total", 0) + max(0, ts - info["session"])
            info["session"] = None

    for line in journal(8000):
        ts = _line_ts(line)
        if ts is None:
            continue
        if "Server started." in line:
            if ts > last_ts:
                for info in db.values():
                    close(info, ts)
                last_ts = ts
                changed = True
            continue
        m = re.search(r"Player connected:\s*([^,]+),\s*xuid:\s*([^,\s]+)", line)
        if m:
            name, xuid = m.group(1).strip(), m.group(2).strip()
            info = db.setdefault(xuid, {"name": name, "total": 0, "session": None, "last": 0})
            info["name"] = name
            if ts > last_ts:
                close(info, ts)
                info["session"] = ts
                info["last"] = ts
                last_ts = ts
                changed = True
            continue
        m = re.search(r"Player disconnected:\s*([^,]+),\s*xuid:\s*([^,\s]+)", line)
        if m:
            xuid = m.group(2).strip()
            info = db.setdefault(xuid, {"name": m.group(1).strip(), "total": 0, "session": None, "last": 0})
            if ts > last_ts:
                close(info, ts)
                info["last"] = ts
                last_ts = ts
                changed = True
    if changed:
        st["processed"] = last_ts
        write_json(PLAYSTATS, st)
    return st


def fmt_duration(sec):
    sec = int(sec or 0)
    if sec <= 0:
        return "—"
    h, m = sec // 3600, (sec % 3600) // 60
    if h:
        return "%d 小时 %d 分" % (h, m)
    return "%d 分钟" % m if m else "不到 1 分钟"


def fmt_last(ts, online):
    if online:
        return "在线中"
    if not ts:
        return "—"
    delta = time.time() - ts
    if delta < 90:
        return "刚刚"
    if delta < 3600:
        return "%d 分钟前" % int(delta // 60)
    if delta < 86400:
        return "%d 小时前" % int(delta // 3600)
    if delta < 86400 * 6:
        return "%d 天前" % int(delta // 86400)
    return time.strftime("%m-%d %H:%M", time.localtime(ts))


def known_players():
    """合并日志统计、权限文件与白名单，生成玩家列表。"""
    st = update_play_stats()
    db = st.get("players", {})
    online = set(players())
    perms = {p.get("xuid"): p.get("permission") for p in read_list(PERMS)}
    allow = {a.get("xuid") for a in read_list(ALLOW)}

    out = []
    for xuid, info in db.items():
        name = info.get("name") or xuid
        sess = max(0, time.time() - info["session"]) if info.get("session") else 0
        total = info.get("total", 0) + sess
        is_on = name in online
        out.append({
            "name": name,
            "xuid": xuid,
            "online": is_on,
            "permission": perms.get(xuid, "member"),
            "allowlisted": xuid in allow,
            "last_seen": info.get("last", 0),
            "last_text": fmt_last(info.get("last", 0), is_on),
            "play_seconds": int(total),
            "play_text": fmt_duration(total),
        })
    for name in online:
        if not any(p["name"] == name for p in out):
            out.append({"name": name, "xuid": "", "online": True, "permission": "member",
                        "allowlisted": False, "last_seen": time.time(), "last_text": "在线中",
                        "play_seconds": 0, "play_text": "—"})
    out.sort(key=lambda x: (not x["online"], -(x["play_seconds"] or 0), x["name"].lower()))
    return out


def apply_permission(name, xuid, perm):
    """在线玩家用控制台指令即时生效；离线玩家只能改文件 + 重启，服务端只在启动时读权限。"""
    items = [p for p in read_list(PERMS)
             if p.get("xuid") != xuid and str(p.get("xuid")) != str(xuid)]
    has_xuid = bool(re.fullmatch(r"\d+", str(xuid or "")))
    if perm in ("operator", "visitor") and has_xuid:
        items.append({"permission": perm, "xuid": str(xuid)})

    online = name in players()
    cmd = {"operator": "op %s", "member": "deop %s"}.get(perm)
    if online and cmd:
        out = console(cmd % _q(name), 1.2)
        bad = any(("ERROR" in l and ("Syntax error" in l or "No targets" in l or "Unknown" in l))
                  for l in out)
        if not bad:
            write_list(PERMS, items)
            return ("已即时生效（管理员）" if perm == "operator" else "已即时生效（普通玩家）"), True
    # 离线或指令失败：文件 + 重启
    run(["systemctl", "stop", SERVICE], 120)
    write_list(PERMS, items)
    run(["systemctl", "start", SERVICE], 120)
    time.sleep(6)
    ok = svc_active() == "active"
    label = {"operator": "管理员", "member": "普通玩家", "visitor": "访客"}[perm]
    if not ok:
        return "服务器重启失败，请到概览页查看日志", False
    return "已设为%s，服务器已重启生效" % label, True


GAMERULES = [
    ("dofiretick", "火焰蔓延", "bool"),
    ("tntexplodes", "TNT 爆炸", "bool"),
    ("domobspawning", "生物生成", "bool"),
    ("mobgriefing", "生物破坏", "bool"),
    ("doentitydrops", "实体掉落战利品", "bool"),
    ("domobloot", "生物战利品", "bool"),
    ("dotiledrops", "方块掉落", "bool"),
    ("naturalregeneration", "自然生命恢复", "bool"),
    ("doweathercycle", "天气更替", "bool"),
    ("dodaylightcycle", "昼夜更替", "bool"),
    ("keepinventory", "保留物品栏", "bool"),
    ("doimmediaterespawn", "立即重生", "bool"),
    ("showcoordinates", "显示坐标", "bool"),
    ("showdaysplayed", "显示游玩天数", "bool"),
    ("locatorbar", "定位栏", "bool"),
    ("commandblocksenabled", "命令方块", "bool"),
    ("recipesunlock", "配方解锁", "bool"),
    ("respawnblocksexplode", "重生方块爆炸", "bool"),
    ("showrecipemessages", "显示配方消息", "bool"),
    ("dolimitedcrafting", "限制合成", "bool"),
    ("pvp", "玩家互相伤害", "bool"),
    ("randomtickspeed", "随机刻速度", "int"),
    ("spawnradius", "重生半径", "int"),
    ("playerssleepingpercentage", "跳过夜晚所需玩家百分比", "int"),
]


def console_batch(lines, wait=2.5):
    """一次把多条指令塞进控制台，再统一取回输出。"""
    err = _fifo_send("\n".join(lines) + "\n")
    if err:
        return []
    ts = int(time.time())
    time.sleep(wait)
    return journal(since_ts=ts)


def read_gamerules():
    lines = ["gamerule %s" % k for k, _l, _t in GAMERULES]
    out = console_batch(lines)
    vals = {}
    for line in out:
        m = re.search(r"([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(\S+)", line)
        if m:
            vals[m.group(1).lower()] = m.group(2)
    res = []
    for key, label, typ in GAMERULES:
        v = vals.get(key)
        if v is None:
            continue
        res.append({"key": key, "label": label, "type": typ,
                    "value": v.lower() if v.lower() in ("true", "false") else v})
    return res


def proc_stats():
    rc, out = run(["pgrep", "-f", "bedrock_server"], 10)
    pids = [p for p in out.split() if p.isdigit()]
    if not pids:
        return {"mem_mb": 0, "cpu": 0}
    rc, out = run(["ps", "-o", "rss=,pcpu=", "-p", pids[0]], 10)
    parts = out.split()
    if len(parts) >= 2:
        return {"mem_mb": round(int(parts[0]) / 1024), "cpu": round(float(parts[1]))}
    return {"mem_mb": 0, "cpu": 0}


def human(n):
    for unit in ("B", "KB", "MB", "GB"):
        if n < 1024 or unit == "GB":
            return "%.1f %s" % (n, unit) if unit != "B" else "%d B" % n
        n /= 1024.0


def world_size(path):
    total = 0
    for root, _dirs, files in os.walk(path):
        for f in files:
            try:
                total += os.path.getsize(os.path.join(root, f))
            except OSError:
                pass
    return total


def safe_name(name):
    return re.sub(r"[^A-Za-z0-9_.\-\u4e00-\u9fa5 ]", "_", (name or "")).strip()[:64]


# ---------------------------------------------------------------- 认证
def load_config():
    cfg = read_json(CONFIG, {})
    if not cfg.get("salt"):
        cfg["salt"] = secrets.token_hex(16)
    if not cfg.get("secret"):
        cfg["secret"] = secrets.token_hex(32)
    if not cfg.get("password_hash"):
        pwd = secrets.token_urlsafe(9)
        cfg["password_hash"] = hashlib.sha256((cfg["salt"] + pwd).encode()).hexdigest()
        cfg["initial_password"] = pwd
        with open(os.path.join(BASE, "初始密码.txt"), "w", encoding="utf-8") as f:
            f.write("面板登录密码：%s\n（登录后可在面板右上角修改）\n" % pwd)
        os.chmod(os.path.join(BASE, "初始密码.txt"), 0o600)
    if not cfg.get("port"):
        cfg["port"] = int(os.environ.get("PANEL_PORT", "8899"))
    write_json(CONFIG, cfg)
    os.chmod(CONFIG, 0o600)
    return cfg


def check_password(cfg, pwd):
    h = hashlib.sha256((cfg["salt"] + (pwd or "")).encode()).hexdigest()
    return hmac.compare_digest(h, cfg["password_hash"])


def issue_token(cfg):
    t = secrets.token_urlsafe(32)
    exp = time.time() + 7 * 86400
    with LOCK:
        TOKENS[t] = exp
    return t


def token_ok(cfg, token):
    if not token:
        return False
    with LOCK:
        exp = TOKENS.get(token)
        if not exp:
            return False
        if exp < time.time():
            TOKENS.pop(token, None)
            return False
    return True


# ---------------------------------------------------------------- 任务（版本升级等）
def job_new(kind, title):
    jid = secrets.token_hex(6)
    JOBS[jid] = {"id": jid, "kind": kind, "title": title, "state": "running",
                 "progress": 0, "message": "准备中…", "started": time.time()}
    return jid


def job_set(jid, **kw):
    if jid in JOBS:
        JOBS[jid].update(kw)


def http_text(url, timeout=30):
    """抓文本：有 curl 用 curl，其次 wget，最后 python（老机器常常没 wget）。"""
    if shutil.which("curl"):
        rc, out = run(["curl", "-fsSL", "--connect-timeout", "15",
                       "--max-time", str(timeout), url], timeout + 10)
        if rc == 0 and out.strip():
            return out
    if shutil.which("wget"):
        rc, out = run(["wget", "-q", "-O", "-", "--timeout=%d" % timeout, url], timeout + 10)
        if rc == 0 and out.strip():
            return out
    rc, out = run([PYTHON, "-c",
                   "import sys,urllib.request;"
                   "sys.stdout.write(urllib.request.urlopen(sys.argv[1],timeout=%d)"
                   ".read().decode('utf-8','replace'))" % timeout, url], timeout + 10)
    if rc == 0 and out.strip():
        return out
    raise RuntimeError("获取 %s 失败" % url)


def fetch_json(url, timeout=30):
    return json.loads(http_text(url, timeout))


def mirror_zip_url(version):
    return BDS_MIRROR.rstrip("/") + "/dl/Bedrock/" + version + \
        "/Linux%E7%89%88/bedrock-server-" + version + ".zip"


def download_file(url, dest, expected_size, jid):
    if os.path.exists(dest) and expected_size and os.path.getsize(dest) == expected_size:
        return
    if shutil.which("curl"):
        args = ["curl", "-fsSL", "--connect-timeout", "20",
                "--speed-limit", "8000", "--speed-time", "60"]
        if os.path.exists(dest):
            args += ["-C", "-"]
        args += ["-o", dest, url]
    elif shutil.which("wget"):
        args = ["wget", "-q", "-c", "--timeout=60", "--tries=2", "-O", dest, url]
    else:
        raise RuntimeError("系统里没有 curl 也没有 wget，无法下载")
    proc = subprocess.Popen(args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    while proc.poll() is None:
        if expected_size:
            try:
                pct = int(os.path.getsize(dest) * 100 / expected_size)
            except OSError:
                pct = 0
            job_set(jid, progress=min(90, pct), message="下载中 %d%%（%s / %s）" %
                    (min(pct, 100), human(os.path.getsize(dest) if os.path.exists(dest) else 0),
                     human(expected_size)))
        time.sleep(1)
    if proc.returncode != 0:
        raise RuntimeError("下载失败（退出码 %s）" % proc.returncode)


def sha1_of(path):
    h = hashlib.sha1()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def sha256_of(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def mirror_meta(version):
    """GitHub 不可达时，从国内镜像拿版本下载信息。"""
    body = http_text("%s/api/v1/types/BEDROCK/versions/%s?limit=10&offset=0" % (BDS_MIRROR, version))
    for build in json.loads(body).get("builds", []):
        if not str(build.get("uuid", "")).endswith("linux"):
            continue
        for f in build.get("files", []):
            if str(f.get("url", "")).endswith(".zip"):
                return {"download_url": f["url"], "sha256": f.get("sha256"),
                        "size_in_bytes": f.get("size")}
    raise RuntimeError("镜像上没有版本 %s" % version)


def do_upgrade(version, jid):
    try:
        job_set(jid, message="读取版本信息…", progress=2)
        try:
            meta = fetch_json(VERSION_META % version)
        except Exception:  # noqa
            meta = mirror_meta(version)
        url = meta["download_url"]
        sha1, sha256 = meta.get("sha1"), meta.get("sha256")
        size = meta.get("size_in_bytes")

        dest = os.path.join(DOWNLOADS, "bedrock-server-%s.zip" % version)
        job_set(jid, message="下载服务端 %s …" % version, progress=5)
        last_err = None
        for u in (mirror_zip_url(version), url):
            try:
                download_file(u, dest, size, jid)   # 断点续传：两个源内容相同，可以接着下
                last_err = None
                break
            except Exception as e:  # noqa
                last_err = e
                job_set(jid, message="换个下载源重试…", progress=5)
        if last_err is not None:
            raise RuntimeError("下载失败：%s" % last_err)

        job_set(jid, message="校验文件…", progress=91)
        if sha1 and sha1_of(dest) != sha1:
            raise RuntimeError("SHA1 校验失败，已中止（可删除下载文件后重试）")
        if not sha1 and sha256 and sha256_of(dest) != sha256:
            raise RuntimeError("SHA256 校验失败，已中止（可删除下载文件后重试）")

        job_set(jid, message="停止服务器…", progress=93)
        run(["systemctl", "stop", SERVICE], 120)

        job_set(jid, message="备份当前世界…", progress=94)
        ts = time.strftime("%Y%m%d-%H%M%S")
        bpath = os.path.join(BACKUPS, "upgrade-%s-%s.tar.gz" % (version, ts))
        with tarfile.open(bpath, "w:gz") as tar:
            for item in ("worlds", "server.properties", "allowlist.json"):
                p = os.path.join(MC, item)
                if os.path.exists(p):
                    tar.add(p, arcname=item)

        job_set(jid, message="解压新版本…", progress=95)
        tmp = "/tmp/bds_upgrade"
        shutil.rmtree(tmp, ignore_errors=True)
        os.makedirs(tmp)
        with zipfile.ZipFile(dest) as z:
            z.extractall(tmp)

        job_set(jid, message="替换服务端文件…", progress=97)
        for item in os.listdir(tmp):
            if item in KEEP_ON_UPGRADE:
                continue
            target = os.path.join(MC, item)
            if os.path.isdir(target):
                shutil.rmtree(target)
            elif os.path.exists(target):
                os.remove(target)
            shutil.move(os.path.join(tmp, item), target)
        shutil.rmtree(tmp, ignore_errors=True)
        run(["chown", "-R", "%s:%s" % (MC_USER, MC_USER), MC], 120)
        for f, mode in (("start.sh", "750"), ("stop.sh", "750"), ("bedrock_server", "755")):
            fp = os.path.join(MC, f)
            if os.path.exists(fp):
                os.chmod(fp, int(mode, 8))

        job_set(jid, message="启动服务器…", progress=99)
        run(["systemctl", "start", SERVICE], 120)
        time.sleep(8)
        if svc_active() != "active":
            tail = "\n".join(journal(12))
            raise RuntimeError("新版本启动失败，已停止。最后日志：\n" + tail[-600:])
        write_json(RUNTIME, {"version": version, "installed_at": time.strftime("%Y-%m-%d %H:%M:%S")})
        job_set(jid, state="done", progress=100,
                message="已安装 %s 并启动（世界、配置、白名单已保留）" % version)
    except Exception as e:  # noqa
        job_set(jid, state="error", progress=100, message=str(e))
        if svc_active() != "active":
            run(["systemctl", "start", SERVICE], 120)


# ---------------------------------------------------------------- HTTP
class Handler(BaseHTTPRequestHandler):
    server_version = "MCBotPanel/1.0"
    cfg = None

    def log_message(self, fmt, *args):
        pass

    # -- 响应工具
    def send_json(self, obj, code=200):
        body = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def send_file(self, path, ctype="application/octet-stream", download_name=None):
        if not os.path.isfile(path):
            return self.send_json({"error": "文件不存在"}, 404)
        size = os.path.getsize(path)
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(size))
        if download_name:
            self.send_header("Content-Disposition", 'attachment; filename="%s"' % download_name)
        self.end_headers()
        with open(path, "rb") as f:
            shutil.copyfileobj(f, self.wfile)

    def body_json(self):
        n = int(self.headers.get("Content-Length") or 0)
        if not n:
            return {}
        try:
            return json.loads(self.rfile.read(n).decode())
        except Exception:
            return {}

    def authed(self):
        return token_ok(self.cfg, self.headers.get("X-Token"))

    def need_auth(self):
        if not self.authed():
            self.send_json({"error": "未登录"}, 401)
            return False
        return True

    # -- GET
    def do_GET(self):
        u = urlparse(self.path)
        q = parse_qs(u.query)
        p = u.path
        try:
            if p in ("/", "/index.html"):
                return self.send_file(os.path.join(STATIC, "index.html"), "text/html; charset=utf-8")
            if p.startswith("/api/"):
                if p == "/api/status":
                    return self.api_status()
                if not self.need_auth():
                    return
                if p == "/api/logs":
                    n = int(q.get("lines", ["120"])[0])
                    return self.send_json({"lines": journal(min(max(n, 10), 500))})
                if p == "/api/gamerules":
                    return self.send_json({"rules": read_gamerules()})
                if p == "/api/config":
                    return self.send_json({"props": read_props()})
                if p == "/api/players":
                    return self.send_json({
                        "players": known_players(),
                        "online_mode": read_props().get("online-mode"),
                        "allow_list": read_props().get("allow-list"),
                    })
                if p == "/api/worlds":
                    return self.api_worlds()
                if p == "/api/backups":
                    return self.api_backups()
                if p == "/api/backup/download":
                    name = os.path.basename(q.get("name", [""])[0])
                    return self.send_file(os.path.join(BACKUPS, name), "application/gzip", name)
                if p == "/api/versions":
                    return self.api_versions()
                if p == "/api/jobs":
                    jid = q.get("id", [""])[0]
                    return self.send_json(JOBS.get(jid, {"error": "任务不存在"}))
                return self.send_json({"error": "not found"}, 404)
            return self.send_json({"error": "not found"}, 404)
        except BrokenPipeError:
            pass
        except Exception as e:  # noqa
            return self.send_json({"error": str(e)}, 500)

    # -- POST
    def do_POST(self):
        u = urlparse(self.path)
        q = parse_qs(u.query)
        p = u.path
        try:
            if p == "/api/login":
                return self.api_login()
            if not self.need_auth():
                return
            if p == "/api/players/permission":
                return self.api_set_permission()
            if p == "/api/players/kick":
                return self.api_kick()
            if p == "/api/players/allowlist":
                return self.api_allowlist()
            if p == "/api/power":
                return self.api_power()
            if p == "/api/console":
                d = self.body_json()
                return self.send_json({"lines": console(str(d.get("cmd", ""))[:200])})
            if p == "/api/config":
                return self.api_save_config()
            if p == "/api/gamerules":
                d = self.body_json()
                vals = d.get("values") or {}
                cmds = []
                for key, label, typ in GAMERULES:
                    if key not in vals:
                        continue
                    v = str(vals[key]).strip().lower()
                    if typ == "bool" and v not in ("true", "false"):
                        continue
                    if typ == "int" and not re.fullmatch(r"-?\d{1,6}", v):
                        continue
                    cmds.append("gamerule %s %s" % (key, v))
                if not cmds:
                    return self.send_json({"error": "没有需要修改的规则"}, 400)
                console_batch(cmds, 1.2)
                return self.send_json({"ok": True, "applied": len(cmds)})
            if p == "/api/password":
                return self.api_password()
            if p == "/api/world/activate":
                return self.api_world_activate()
            if p == "/api/world/backup":
                return self.api_world_backup()
            if p == "/api/world/delete":
                return self.api_world_delete()
            if p == "/api/world/upload":
                return self.api_world_upload(q)
            if p == "/api/backup/delete":
                return self.api_backup_delete()
            if p == "/api/version/install":
                return self.api_version_install()
            return self.send_json({"error": "not found"}, 404)
        except BrokenPipeError:
            pass
        except Exception as e:  # noqa
            return self.send_json({"error": str(e)}, 500)

    # ------------------------------------------------------------ 接口实现
    def api_login(self):
        d = self.body_json()
        ip = self.client_address[0]
        cnt, ts = FAILS.get(ip, (0, 0))
        if cnt >= 8 and time.time() - ts < 300:
            return self.send_json({"error": "尝试次数过多，请 5 分钟后再试"}, 429)
        if check_password(self.cfg, d.get("password", "")):
            FAILS.pop(ip, None)
            return self.send_json({"token": issue_token(self.cfg)})
        FAILS[ip] = (cnt + 1, time.time())
        return self.send_json({"error": "密码错误"}, 401)

    def api_password(self):
        d = self.body_json()
        if not check_password(self.cfg, d.get("old", "")):
            return self.send_json({"error": "原密码错误"}, 400)
        new = d.get("new", "")
        if len(new) < 6:
            return self.send_json({"error": "新密码至少 6 位"}, 400)
        self.cfg["password_hash"] = hashlib.sha256((self.cfg["salt"] + new).encode()).hexdigest()
        self.cfg.pop("initial_password", None)
        write_json(CONFIG, self.cfg)
        with LOCK:
            TOKENS.clear()
        return self.send_json({"ok": True})

    def api_status(self):
        props = read_props()
        st = svc_active()
        return self.send_json({
            "active": st == "active",
            "state": st,
            "since": svc_since(),
            "version": current_version(),
            "players": players(),
            "max_players": props.get("max-players", "10"),
            "mem_mb": proc_stats()["mem_mb"],
            "cpu": proc_stats()["cpu"],
            "server_name": props.get("server-name", ""),
            "port": props.get("server-port", "19132"),
            "gamemode": props.get("gamemode", ""),
            "difficulty": props.get("difficulty", ""),
            "transport": props.get("transport", ""),
            "online_mode": props.get("online-mode", ""),
            "allow_list": props.get("allow-list", ""),
            "disk": self.disk(),
        })

    def disk(self):
        rc, out = run(["df", "-h", "/"], 10)
        try:
            return out.splitlines()[-1].split()[3] + " 可用"
        except Exception:
            return ""

    def api_set_permission(self):
        d = self.body_json()
        name = str(d.get("name", "")).strip()
        xuid = str(d.get("xuid", "")).strip()
        perm = str(d.get("permission", "member"))
        if not name or perm not in ("member", "operator", "visitor"):
            return self.send_json({"error": "参数不合法"}, 400)
        note, ok = apply_permission(name, xuid, perm)
        return self.send_json({"ok": ok, "note": note, "state": svc_active()})

    def api_kick(self):
        d = self.body_json()
        name = str(d.get("name", "")).strip()
        if not name:
            return self.send_json({"error": "缺少玩家名"}, 400)
        lines = console("kick %s" % _q(name), 1.0)
        return self.send_json({"ok": True, "lines": lines})

    def api_allowlist(self):
        d = self.body_json()
        name = str(d.get("name", "")).strip()
        xuid = str(d.get("xuid", "")).strip()
        add = bool(d.get("add"))
        if not name:
            return self.send_json({"error": "缺少玩家名"}, 400)
        items = [a for a in read_list(ALLOW) if a.get("xuid") != xuid and a.get("name") != name]
        if add:
            items.append({"name": name, "xuid": xuid, "ignoresPlayerLimit": False})
        write_list(ALLOW, items)
        console("allowlist %s %s" % ("add" if add else "remove", _q(name)), 1.0)
        return self.send_json({"ok": True, "allowlisted": add})

    def api_power(self):
        d = self.body_json()
        act = d.get("action")
        mapping = {"start": ["systemctl", "start", SERVICE],
                   "stop": ["systemctl", "stop", SERVICE],
                   "restart": ["systemctl", "restart", SERVICE]}
        if act not in mapping:
            return self.send_json({"error": "未知操作"}, 400)
        rc, out = run(mapping[act], 120)
        time.sleep(1.5)
        return self.send_json({"ok": rc == 0, "state": svc_active(), "output": out[-400:]})

    def api_save_config(self):
        d = self.body_json()
        props = d.get("props") or {}
        allowed = None
        cur = read_props()
        if not d.get("force"):
            # 白名单式更新：只接受已存在的键，防止塞入任意内容
            allowed = set(cur.keys())
        upd = {k: v for k, v in props.items()
               if isinstance(k, str) and isinstance(v, (str, int, float, bool))
               and (allowed is None or k in allowed) and not re.search(r"[\r\n]", str(v))}
        if not upd:
            return self.send_json({"error": "没有可更新的配置"}, 400)
        write_props(upd)
        if d.get("restart"):
            run(["systemctl", "restart", SERVICE], 120)
            time.sleep(2)
        return self.send_json({"ok": True, "updated": upd, "state": svc_active()})

    def api_worlds(self):
        items = []
        if os.path.isdir(WORLDS):
            for name in sorted(os.listdir(WORLDS)):
                path = os.path.join(WORLDS, name)
                if not os.path.isdir(path):
                    continue
                lvl = os.path.join(path, "levelname.txt")
                display = name
                if os.path.exists(lvl):
                    try:
                        display = open(lvl, encoding="utf-8", errors="replace").read().strip() or name
                    except Exception:
                        pass
                items.append({
                    "name": name,
                    "display": display,
                    "size": human(world_size(path)),
                    "mtime": time.strftime("%Y-%m-%d %H:%M", time.localtime(os.path.getmtime(path))),
                    "active": name == read_props().get("level-name"),
                })
        return self.send_json({"worlds": items, "level_name": read_props().get("level-name")})

    def api_backups(self):
        items = []
        if os.path.isdir(BACKUPS):
            for name in sorted(os.listdir(BACKUPS), reverse=True):
                path = os.path.join(BACKUPS, name)
                if os.path.isfile(path):
                    items.append({"name": name, "size": human(os.path.getsize(path)),
                                  "mtime": time.strftime("%Y-%m-%d %H:%M",
                                                         time.localtime(os.path.getmtime(path)))})
        return self.send_json({"backups": items})

    def api_world_activate(self):
        d = self.body_json()
        name = safe_name(d.get("name", ""))
        if not name or not os.path.isdir(os.path.join(WORLDS, name)):
            return self.send_json({"error": "世界不存在"}, 400)
        write_props({"level-name": name})
        run(["systemctl", "restart", SERVICE], 120)
        time.sleep(6)
        ok = svc_active() == "active"
        if not ok:
            return self.send_json({"error": "切换后服务器启动失败，请查看日志", "state": "failed"}, 500)
        return self.send_json({"ok": True, "level_name": name, "state": "active"})

    def api_world_backup(self):
        d = self.body_json()
        name = safe_name(d.get("name", ""))
        src = os.path.join(WORLDS, name)
        if not name or not os.path.isdir(src):
            return self.send_json({"error": "世界不存在"}, 400)
        ts = time.strftime("%Y%m%d-%H%M%S")
        out = os.path.join(BACKUPS, "%s-%s.tar.gz" % (name, ts))
        with tarfile.open(out, "w:gz") as tar:
            tar.add(src, arcname=name)
        return self.send_json({"ok": True, "file": os.path.basename(out),
                               "size": human(os.path.getsize(out))})

    def api_world_delete(self):
        d = self.body_json()
        name = safe_name(d.get("name", ""))
        if not name:
            return self.send_json({"error": "参数错误"}, 400)
        if name == read_props().get("level-name"):
            return self.send_json({"error": "当前正在使用的世界不能删除"}, 400)
        target = os.path.join(WORLDS, name)
        if not os.path.isdir(target):
            return self.send_json({"error": "世界不存在"}, 400)
        shutil.rmtree(target)
        return self.send_json({"ok": True})

    def api_world_upload(self, q):
        name = safe_name(q.get("name", [""])[0])
        if not name:
            return self.send_json({"error": "缺少世界名"}, 400)
        if name == read_props().get("level-name"):
            return self.send_json({"error": "不能覆盖正在使用的世界，请先换一个名字"}, 400)
        n = int(self.headers.get("Content-Length") or 0)
        if n <= 0 or n > 2 * 1024 ** 3:
            return self.send_json({"error": "文件大小不合法"}, 400)
        tmp = os.path.join(BASE, "upload.tmp")
        left = n
        with open(tmp, "wb") as f:
            while left > 0:
                chunk = self.rfile.read(min(1 << 20, left))
                if not chunk:
                    break
                f.write(chunk)
                left -= len(chunk)
        stage = os.path.join(BASE, "upload_stage")
        shutil.rmtree(stage, ignore_errors=True)
        os.makedirs(stage, exist_ok=True)
        try:
            if zipfile.is_zipfile(tmp):
                with zipfile.ZipFile(tmp) as z:
                    z.extractall(stage)
            else:
                with tarfile.open(tmp, "r:*") as t:
                    try:
                        t.extractall(stage, filter="data")
                    except TypeError:
                        t.extractall(stage)
            # 在解压结果里找 level.dat 所在目录（兼容多套了一层文件夹、带 __MACOSX 等情况）
            found, depth = None, 99
            for root, _dirs, files in os.walk(stage):
                if "level.dat" in files:
                    d = root[len(stage):].count(os.sep)
                    if d < depth:
                        found, depth = root, d
            if not found:
                has_region = any("region" in d for _r, ds, _f in os.walk(stage) for d in ds)
                raise RuntimeError("压缩包里没有 level.dat" +
                                   ("，而且看到 region 目录——这像是 Java 版存档，基岩版用不了" if has_region else ""))
            if not os.path.isdir(os.path.join(found, "db")):
                raise RuntimeError("这个世界里没有 db 目录，不像基岩版存档（Java 版存档用不了）")
            target = os.path.join(WORLDS, name)
            if os.path.isdir(target):
                shutil.rmtree(target)
            shutil.copytree(found, target)
        except RuntimeError as e:
            return self.send_json({"error": str(e)}, 400)
        finally:
            os.remove(tmp)
            shutil.rmtree(stage, ignore_errors=True)
        run(["chown", "-R", "%s:%s" % (MC_USER, MC_USER), target], 60)
        return self.send_json({"ok": True, "name": name})

    def api_backup_delete(self):
        d = self.body_json()
        name = os.path.basename(d.get("name", ""))
        path = os.path.join(BACKUPS, name)
        if name and os.path.isfile(path):
            os.remove(path)
            return self.send_json({"ok": True})
        return self.send_json({"error": "文件不存在"}, 404)

    def api_versions(self):
        cached = read_json(os.path.join(BASE, "versions_cache.json"), {})
        if cached.get("time", 0) < time.time() - 600 or not cached.get("data"):
            data = None
            for src in VERSIONS_SOURCES:
                try:
                    data = fetch_json(src)
                    break
                except Exception:  # noqa
                    continue
            if data:
                cached = {"time": time.time(), "data": data}
                write_json(os.path.join(BASE, "versions_cache.json"), cached)
            elif not cached.get("data"):
                try:                       # 最后退路：国内镜像的版本列表
                    body = http_text("%s/api/v1/types/BEDROCK/versions" % BDS_MIRROR)
                    vers = json.loads(body).get("game_versions", [])
                    listed = list(reversed(vers))
                    cached = {"time": time.time(),
                              "data": {"linux": {"stable": vers[0] if vers else "",
                                                 "preview": "",
                                                 "versions": listed}}}
                    write_json(os.path.join(BASE, "versions_cache.json"), cached)
                except Exception as e:  # noqa
                    return self.send_json({"error": "获取版本列表失败: %s" % e}, 502)
        lin = cached["data"].get("linux", {})
        versions = list(reversed(lin.get("versions", [])))[:60]
        return self.send_json({
            "current": current_version(),
            "stable": lin.get("stable"),
            "preview": lin.get("preview"),
            "versions": versions,
        })

    def api_version_install(self):
        d = self.body_json()
        ver = str(d.get("version", ""))
        if not re.fullmatch(r"[0-9][0-9.]*", ver):
            return self.send_json({"error": "版本号不合法"}, 400)
        for j in JOBS.values():
            if j["state"] == "running":
                return self.send_json({"error": "已有安装任务在进行"}, 409)
        jid = job_new("upgrade", "安装版本 %s" % ver)
        threading.Thread(target=do_upgrade, args=(ver, jid), daemon=True).start()
        return self.send_json({"job": jid})


def main():
    ensure_dirs()
    cfg = load_config()
    Handler.cfg = cfg
    port = int(os.environ.get("PANEL_PORT", cfg.get("port", 8899)))
    srv = ThreadingHTTPServer(("0.0.0.0", port), Handler)
    print("面板已启动: http://0.0.0.0:%d" % port, flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
