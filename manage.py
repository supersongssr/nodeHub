#!/usr/bin/env python3
# -*- coding: utf-8 -*-
# ============================================================
# manage.py — nodeHub 节点运维菜单 (手动控制 / 故障自检 / 基础功能)
# 由 manage.sh 改造而来: Python 3 标准库实现, 零第三方依赖
#   (下载 urllib 替代 wget/curl, JSON 解析 json 替代 jq,
#    磁盘/内存 shutil + /proc 替代 df/awk)
# 兼容入口: manage.sh (薄包装, 定位本文件后 exec python3 转发,
#   历史用法 `sh manage.sh <子命令>` 不变)
#
# 用法:
#   交互模式:   python3 manage.py            (显示菜单)
#   非交互模式: python3 manage.py <子命令> [参数]
#
# 子命令:
#   unlock            重新测试流媒体解锁 (清缓存后重跑 unlockCheck.sh)
#   check             节点故障自检 (服务/端口/配置/证书/磁盘/网络)
#   status            查看节点状态摘要
#   restart <svc>     重启服务 (xray|nginx|stat|cron|all)
#   ssl               手动同步 SSL 证书并重载服务
#   logs <name>       查看日志 (agent|monitor|unlock|xray|nginx)
#   update            从 NODEHUB_URL 更新本地脚本
#   reinstall         重新运行 proxyInstall.sh
#   help              显示帮助
#
# 约定: 与项目其它脚本一致, 颜色 + emoji 输出;
#       systemctl/ss/openssl 等系统工具仍按需调用 (与 shell 版相同)
# ============================================================

import base64
import contextlib
import datetime
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import time
import urllib.parse
import urllib.request

RUN_VERSION = "v1.0.0-" + time.strftime("%Y%m%d")

HOME = os.path.expanduser("~")

# ============================================================
# 颜色 (ANSI) — 非终端时自动降级为无色
# ============================================================
if sys.stdout.isatty():
    C_RESET = "\033[0m";   C_BOLD = "\033[1m"
    C_RED = "\033[31m";    C_GREEN = "\033[32m";  C_YELLOW = "\033[33m"
    C_BLUE = "\033[34m";   C_CYAN = "\033[36m";   C_GRAY = "\033[90m"
else:
    C_RESET = C_BOLD = C_RED = C_GREEN = C_YELLOW = C_BLUE = C_CYAN = C_GRAY = ""


# ============================================================
# 输出工具
# ============================================================
def msg(s=""):
    print(s, flush=True)


def title(s):
    bar = "═" * 40
    msg(f"{C_BOLD}{C_CYAN}{bar}{C_RESET}{C_BOLD} {s} {C_CYAN}{bar}{C_RESET}")


def section(s):
    msg()
    msg(f"{C_BOLD}{C_BLUE}▶ {s}{C_RESET}")


def ok(s):
    msg(f"  {C_GREEN}✓{C_RESET} {s}")


def fail(s):
    msg(f"  {C_RED}✗{C_RESET} {s}")


def warn(s):
    msg(f"  {C_YELLOW}!{C_RESET} {s}")


def info(s):
    msg(f"  {C_GRAY}·{C_RESET} {s}")


def die(s):
    sys.stderr.write(f"{C_RED}❌ {s}{C_RESET}\n")
    sys.stderr.flush()
    sys.exit(1)


def ask(prompt=""):
    """读一行输入; EOF 视为空串 (shell read 在管道下的近似行为)"""
    try:
        return input(prompt).strip()
    except EOFError:
        return ""


def confirm(prompt):
    """确认提示, 默认拒绝"""
    ans = ask(f"{C_YELLOW}{prompt} [y/N] {C_RESET}")
    return ans.lower() in ("y", "yes")


def pause():
    try:
        input(f"\n{C_GRAY}按回车返回菜单...{C_RESET}")
    except (EOFError, KeyboardInterrupt):
        raise SystemExit(0)


# ============================================================
# 子进程工具
# ============================================================
def run_cmd(args):
    """运行命令, 返回 (returncode, stdout); 命令不存在返回 (127, '')"""
    try:
        p = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                           text=True, errors="replace")
        return p.returncode, p.stdout or ""
    except FileNotFoundError:
        return 127, ""


def run_cmd_combined(args):
    """运行命令, stdout+stderr 合并捕获 (对齐 shell 的 2>&1)"""
    try:
        p = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                           text=True, errors="replace")
        return p.returncode, p.stdout or ""
    except FileNotFoundError:
        return 127, ""


def run_ok(args):
    """运行命令, 仅关心是否成功 (stderr 丢弃)"""
    try:
        return subprocess.run(args, stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL).returncode == 0
    except FileNotFoundError:
        return False


def systemctl(*args):
    """systemctl 静默调用, 返回退出码"""
    try:
        return subprocess.run(["systemctl", *args], stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL).returncode
    except FileNotFoundError:
        return 127


# ============================================================
# 服务/系统状态
# ============================================================
def svc_exists(svc):
    """服务是否存在 (unit 文件)"""
    if os.path.isfile(f"/etc/systemd/system/{svc}.service"):
        return True
    if os.path.isfile(f"/lib/systemd/system/{svc}.service"):
        return True
    rc, out = run_cmd(["systemctl", "list-unit-files"])
    if rc == 0:
        for line in out.splitlines():
            if line.startswith(svc + ".service"):
                return True
    return False


def svc_active(svc):
    """服务是否 active"""
    rc, out = run_cmd(["systemctl", "is-active", svc])
    return out.strip() == "active"


def svc_state(svc):
    """服务 is-active 原始状态, 失败时 'unknown'"""
    rc, out = run_cmd(["systemctl", "is-active", svc])
    return out.strip() or "unknown"


# 部分站点 (如 api.ip.sb) 拦截默认 Python-urllib UA → 对齐 curl 默认 UA,
# 与 wget/curl 版行为一致
HTTP_USER_AGENT = "curl/7.88.1"


def _build_request(url):
    """URL → Request; 内嵌 userinfo (https://user:pass@host) 转 Basic Auth 头
    (wget/curl 原生支持 URL 凭据, urllib 需手动展开, 行为对齐)"""
    headers = {"User-Agent": HTTP_USER_AGENT}
    parts = urllib.parse.urlsplit(url)
    if parts.username or parts.password:
        user = urllib.parse.unquote(parts.username or "")
        pwd = urllib.parse.unquote(parts.password or "")
        cred = base64.b64encode(f"{user}:{pwd}".encode()).decode("ascii")
        host = parts.hostname or ""
        if parts.port:
            host = f"{host}:{parts.port}"
        clean = parts._replace(netloc=host).geturl()
        headers["Authorization"] = f"Basic {cred}"
        return urllib.request.Request(clean, headers=headers)
    return urllib.request.Request(url, headers=headers)


def http_get(url, timeout=30, tries=1):
    """GET 返回响应字节; 带 --tries 等效重试, 全部失败抛最后异常"""
    last_exc = None
    for _ in range(max(1, tries)):
        try:
            with urllib.request.urlopen(_build_request(url), timeout=timeout) as resp:
                return resp.read()
        except Exception as e:  # noqa: BLE001 — URLError/timeout/HTTPError 统一重试
            last_exc = e
    raise last_exc


@contextlib.contextmanager
def force_ipv4():
    """临时限制 getaddrinfo 仅返回 IPv4 (对齐 curl -4)"""
    orig = socket.getaddrinfo

    def _ipv4_only(*args, **kwargs):
        return [r for r in orig(*args, **kwargs) if r[0] == socket.AF_INET]

    socket.getaddrinfo = _ipv4_only
    try:
        yield
    finally:
        socket.getaddrinfo = orig


def read_text(path):
    """读文本文件, 不存在返回 None"""
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read()
    except OSError:
        return None


def read_json(path):
    """读 JSON, 任何失败返回 None (对齐 jq 失败时的静默跳过)"""
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


def tail_lines(path, n=50):
    """文件尾部 n 行; 不存在返回 None (对齐 `[ -f ] && tail`)"""
    text = read_text(path)
    if text is None:
        return None
    return text.splitlines()[-n:]


def jq_default(value, default):
    """模拟 jq 的 `//`: 仅 null/false 视为缺失取默认值"""
    return default if value is None or value is False else value


# ============================================================
# 环境加载 — 尽力而为, 缺失不致命 (菜单/查看类操作仍可用)
# 产出: CFG.node_id / root_domain / nodehub_url / api_url / api_token /
#       net_card / node_port / panel_detected
# ============================================================
class Cfg:
    node_id = ""
    root_domain = ""
    nodehub_url = ""
    api_url = ""
    api_token = ""
    net_card = ""
    node_port = "443"
    panel_detected = ""


CFG = Cfg()


def parse_env_file(path, into):
    """解析 KEY=VALUE 格式 env 文件 (兼容 export 前缀/引号/注释)"""
    text = read_text(path)
    if text is None:
        return
    for line in text.splitlines():
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        if s.startswith("export "):
            s = s[len("export "):].lstrip()
        if "=" not in s:
            continue
        key, val = s.split("=", 1)
        key, val = key.strip(), val.strip()
        if len(val) >= 2 and val[0] == val[-1] and val[0] in "\"'":
            val = val[1:-1]
        into[key] = val


def normalize_url(url):
    """URL 标准化加 https:// (已带 http/https 的保持原样)"""
    if url and not url.startswith(("http://", "https://")):
        url = "https://" + url
    return url


def default_route_iface():
    """默认路由网卡 (ip route show default 第 5 列), 失败返回空"""
    rc, out = run_cmd(["ip", "route", "show", "default"])
    if rc == 0 and out:
        parts = out.splitlines()[0].split()
        if len(parts) >= 5:
            return parts[4]
    return ""


def load_env():
    kv = {}
    # node.env 后加载, 同名键覆盖 .env (对齐 shell 顺序 source)
    for name in (".env", "node.env"):
        parse_env_file(os.path.join(HOME, name), kv)

    CFG.nodehub_url = normalize_url(kv.get("NODEHUB_URL", ""))
    CFG.api_url = normalize_url(kv.get("API_URL", ""))
    CFG.api_token = kv.get("API_TOKEN", "")
    CFG.node_id = kv.get("node_id") or kv.get("NODE_ID") or ""
    CFG.net_card = kv.get("net_card") or default_route_iface()
    CFG.panel_detected = kv.get("panel_detected", "")
    CFG.root_domain = kv.get("root_domain", "")
    CFG.node_port = kv.get("node_port") or "443"

    # node.json 覆盖 root_domain / node_port (对齐 jq '.xxx // empty' 非空才取)
    node_json = read_json(os.path.join(HOME, "node.json"))
    if isinstance(node_json, dict):
        rd = node_json.get("root_domain")
        if rd:
            CFG.root_domain = str(rd)
        nport = node_json.get("node_port")
        if nport:
            CFG.node_port = str(nport)


# ============================================================
# 子命令 1: 重新测试流媒体解锁
# 清除 /tmp 下的检测缓存 → 重跑 unlockCheck.sh (强制刷新结果)
# ============================================================
def action_unlock_check(args):
    title("🔓 流媒体解锁检测")

    # 定位 unlockCheck.sh: 优先 ~/unlockCheck.sh, 回退 /tmp/unlockCheck.sh, 再回退下载
    script = ""
    for cand in (os.path.join(HOME, "unlockCheck.sh"), "/tmp/unlockCheck.sh"):
        if os.path.isfile(cand) and os.path.getsize(cand) > 0:
            with open(cand, "rb") as f:
                if f.read(2) == b"#!":
                    script = cand
                    break

    if not script:
        if not CFG.nodehub_url:
            fail("未找到 unlockCheck.sh 且 NODEHUB_URL 为空, 无法下载")
            return 1
        warn(f"本地未找到 unlockCheck.sh, 从 {CFG.nodehub_url} 下载...")
        try:
            data = http_get(f"{CFG.nodehub_url}/unlockCheck.sh", timeout=30, tries=3)
            with open("/tmp/unlockCheck.sh", "wb") as f:
                f.write(data)
            os.chmod("/tmp/unlockCheck.sh", 0o755)
            script = "/tmp/unlockCheck.sh"
        except Exception:
            fail("下载 unlockCheck.sh 失败")
            return 1

    # 清除检测缓存, 强制重新探测 (与 unlockCheck.sh RunUnlockCheck 的缓存文件一一对应)
    section("清除检测缓存")
    for f in (
        "/tmp/media_unlock.txt", "/tmp/media_unlock_clean.txt",
        "/tmp/media_check.txt", "/tmp/media_check_clean.txt",
        "/tmp/check_google_scholar_unlock.json",
        "/tmp/notebooklm_check_result.json",
    ):
        if os.path.isfile(f):
            os.remove(f)
            ok(f"已删除 {os.path.basename(f)}")

    section("执行 unlockCheck.sh (后台, 输出 → /tmp/unlockCheck.out)")
    info(f"脚本: {script}")
    info("提示: 流媒体检测耗时 1-3 分钟, 请耐心等待")

    out = open("/tmp/unlockCheck.out", "w", encoding="utf-8", errors="replace")
    try:
        # start_new_session ≈ nohup: 脱离当前终端的信号组, 后台独立运行
        proc = subprocess.Popen(["sh", script], stdout=out,
                                stderr=subprocess.STDOUT, start_new_session=True)
    finally:
        out.close()
    ok(f"已启动 (PID={proc.pid})")

    ans = ask(f"\n{C_CYAN}是否等待检测完成并查看结果? [Y/n] {C_RESET}")
    if ans in ("n", "N"):
        info("检测后台运行中, 稍后查看: tail -f /tmp/unlockCheck.out")
        return 0

    info(f"等待中 (PID={proc.pid}) ...")
    proc.wait()  # 忽略退出码, 对齐 shell `wait ... || true`

    # why: unlockCheck.sh 的 stdout/stderr 只有 log 行 (上报/配置刷新/
    #   完成提示), 真正的解锁测试结果由 RunUnlockCheck 重定向落盘到
    #   /tmp/media_unlock.txt (check.unlock.media) 与 /tmp/media_check.txt
    #   (yeahwu/check) — 展示原始输出 (含 ANSI 颜色, 与官方检测脚本观感
    #   一致); tail 日志只能看到"脚本运行结束的内容"
    # 注: _clean.txt 仅是解析用去色副本; 管道/重定向 (非 tty) 下展示时
    #   自动去色, 避免色码噪音落盘
    section("流媒体检测结果 (check.unlock.media)")
    _dump_if_nonempty("/tmp/media_unlock.txt",
                      "无结果 (/tmp/media_unlock.txt 不存在或为空, 检测可能失败)")

    section("流媒体检测结果 (TikTok/BiliBili/iQIYI)")
    _dump_if_nonempty("/tmp/media_check.txt",
                      "无结果 (/tmp/media_check.txt 不存在或为空, 检测可能失败)")

    section("运行日志 (尾部, 含解析汇总/上报结果)")
    lines = tail_lines("/tmp/unlockCheck.out", 20)
    if lines is None:
        warn("无输出文件")
    else:
        for line in lines:
            msg(line)
    return 0


ANSI_SGR_RE = re.compile(r"\x1b\[[0-9;]*m")


def _dump_if_nonempty(path, empty_warn):
    """[ -s ] 校验后原样输出文件内容 (对齐 cat), 否则告警;
    非 tty (管道/重定向) 时去除 ANSI 色码, 避免色码噪音落盘"""
    text = read_text(path) if os.path.isfile(path) and os.path.getsize(path) > 0 else None
    if text:
        if not sys.stdout.isatty():
            text = ANSI_SGR_RE.sub("", text)
        sys.stdout.write(text)
        sys.stdout.flush()
    else:
        warn(empty_warn)


# ============================================================
# 子命令 2: 节点故障自检 (核心诊断功能)
# 统计 ok / fail 计数, 末尾给出汇总; 异常时返回 False (main 转非零退出码,
# 便于 cron/监控调用)
# ============================================================
class Checker:
    def __init__(self):
        self.n_ok = 0
        self.n_fail = 0

    def ok(self, s):
        ok(s)
        self.n_ok += 1

    def fail(self, s):
        fail(s)
        self.n_fail += 1

    def warn(self, s):
        warn(s)
        self.n_ok += 1


def check_svc(ck, svc, note=""):
    """单个服务检查, note=说明(面板管理类可跳过)"""
    suffix = f" ({note})" if note else ""
    if svc_exists(svc):
        if svc_active(svc):
            ck.ok(f"{svc} 服务运行中 (active){suffix}")
        else:
            ck.fail(f"{svc} 服务未运行 (状态: {svc_state(svc)}) → systemctl restart {svc}")
    else:
        ck.warn(f"{svc} 服务未安装{suffix}")


def read_meminfo():
    """(/proc/meminfo) → (MemTotal_kb, MemAvailable_kb), 失败 None"""
    try:
        with open("/proc/meminfo", encoding="utf-8") as f:
            vals = {}
            for line in f:
                key, _, rest = line.partition(":")
                vals[key] = int(rest.split()[0])
        if "MemTotal" in vals and "MemAvailable" in vals:
            return vals["MemTotal"], vals["MemAvailable"]
    except (OSError, ValueError, IndexError):
        pass
    return None


def cert_enddate(pem):
    """openssl 读证书到期时间字符串, 失败返回空"""
    if not shutil.which("openssl"):
        return ""
    rc, out = run_cmd(["openssl", "x509", "-enddate", "-noout", "-in", pem])
    if rc != 0:
        return ""
    for line in out.splitlines():
        if line.startswith("notAfter="):
            return line.split("=", 1)[1].strip()
    return ""


def cert_days_left(end_str):
    """到期字符串 → 剩余天数 (floor, 对齐 shell 整数除法); 解析失败 None

    openssl 恒定输出 "... GMT", Python 原生解析彻底规避 shell 版
    GNU date/busybox date 的跨平台问题, 故 checkend 回退仅在解析
    意外失败时兜底
    """
    s = " ".join(end_str.split())
    if s.endswith("GMT"):
        s = s[:-3].strip()
    try:
        dt = datetime.datetime.strptime(s, "%b %d %H:%M:%S %Y")
    except ValueError:
        return None
    dt = dt.replace(tzinfo=datetime.timezone.utc)
    return (dt - datetime.datetime.now(datetime.timezone.utc)).days


def action_self_check(args):
    title("🩺 节点故障自检")
    ck = Checker()

    # ---- 1. 系统资源 ----
    section("[1/8] 系统资源")

    # 磁盘 (shutil.disk_usage 替代 df -BG, 百分比与阈值判断口径不变)
    try:
        u = shutil.disk_usage("/")
        pct = u.used * 100 // u.total
        used, avail = f"{u.used // 1024 ** 3}G", f"{u.free // 1024 ** 3}G"
        if pct >= 90:
            ck.fail(f"磁盘 / 已用 {pct}% (仅剩 {avail}), 可能导致服务/日志写入失败")
        elif pct >= 80:
            ck.warn(f"磁盘 / 已用 {pct}% (剩余 {avail}), 建议清理")
        else:
            ck.ok(f"磁盘 / 已用 {pct}% (已用 {used} 剩余 {avail})")
    except OSError:
        ck.fail("无法读取磁盘使用率")

    # 内存
    mem = read_meminfo()
    if mem:
        total, avail_kb = mem
        pct = round((total - avail_kb) * 100 / total)
        if pct >= 90:
            ck.fail(f"内存使用 {pct}% (接近耗尽), 可能触发 OOM")
        elif pct >= 80:
            ck.warn(f"内存使用 {pct}% (偏高)")
        else:
            ck.ok(f"内存使用 {pct}% ({(total - avail_kb) / 1048576:.0f}/{total / 1048576:.0f} GB)")
    else:
        ck.fail("无法读取内存信息")

    # 负载
    loadavg = read_text("/proc/loadavg")
    load = " ".join(loadavg.split()[:3]) if loadavg else ""
    if load:
        ck.ok(f"系统负载: {load}")
    else:
        ck.fail("无法读取负载")

    # ---- 2. 核心服务 ----
    section("[2/8] 核心服务")
    check_svc(ck, "xray", "代理核心, 必须运行")
    # nginx 在面板模式下由面板管理, 仅无面板时视为必需
    if CFG.panel_detected:
        check_svc(ck, "nginx", f"面板 {CFG.panel_detected} 管理, 仅供参考")
    else:
        check_svc(ck, "nginx", "TLS 入口, 必须运行")
    check_svc(ck, "stat_client", "ServerStatus 探针")
    check_svc(ck, "cron")
    check_svc(ck, "crond")

    # ---- 3. 端口监听 ----
    section("[3/8] 端口监听")
    _, listening = run_cmd(["ss", "-tlnp"])

    def port_open(port):
        return re.search(rf":{port}\b", listening) is not None

    if port_open(CFG.node_port):
        ck.ok(f"端口 {CFG.node_port} 正在监听")
    else:
        ck.fail(f"端口 {CFG.node_port} 未监听 → 客户端将无法连接 (检查 xray/nginx 是否启动)")
    # 80 端口 (ACME/重定向, 非必需)
    if port_open(80):
        ck.ok("端口 80 正在监听")
    else:
        ck.warn("端口 80 未监听 (通常不影响, ACME/重定向用)")

    # ---- 4. xray 配置校验 ----
    section("[4/8] Xray 配置")
    if os.access("/usr/local/bin/xray", os.X_OK) and os.path.isfile("/usr/local/etc/xray/config.json"):
        _, xtest = run_cmd_combined(
            ["/usr/local/bin/xray", "run", "-test", "-config", "/usr/local/etc/xray/config.json"])
        if "configuration ok" in xtest.lower():
            ck.ok("xray config.json 校验通过")
        else:
            ck.fail("xray 配置校验失败 → /usr/local/bin/xray run -test -c /usr/local/etc/xray/config.json")
            for line in xtest.splitlines()[-3:]:
                info(f"      {line}")
    else:
        ck.fail("xray 二进制或配置缺失 (/usr/local/bin/xray | /usr/local/etc/xray/config.json)")

    # ---- 5. 配置文件完整性 ----
    section("[5/8] 配置文件")

    def check_file(path, desc):
        if os.path.isfile(path) and os.path.getsize(path) > 0:
            ck.ok(f"{desc}: {path}")
        else:
            ck.fail(f"{desc} 缺失或为空: {path}")

    check_file(os.path.join(HOME, ".env"), "用户配置")
    check_file(os.path.join(HOME, "node.env"), "节点状态")
    node_json_path = os.path.join(HOME, "node.json")
    if os.path.isfile(node_json_path):
        if read_json(node_json_path) is not None:
            ck.ok("node.json: 有效 JSON")
        else:
            ck.fail("node.json: 损坏 (非合法 JSON) → python3 -m json.tool ~/node.json")
    else:
        ck.fail("node.json 不存在 → 节点可能未完成注册")
    check_file(os.path.join(HOME, "config.json"), "xray 配置 (主目录副本)")

    # ---- 6. SSL 证书 ----
    section("[6/8] SSL 证书")
    if CFG.root_domain:
        pem = f"/etc/ssl/{CFG.root_domain}.pem"
        key = f"/etc/ssl/{CFG.root_domain}.key"
        if os.path.isfile(pem) and os.path.getsize(pem) > 0 \
                and os.path.isfile(key) and os.path.getsize(key) > 0:
            ck.ok(f"证书文件存在: {CFG.root_domain}.pem / .key")
            # 过期天数: Python 原生解析 GMT 时间 (规避 GNU/busybox date 差异),
            # 意外解析失败时回退 openssl -checkend 跨平台判定
            end = cert_enddate(pem)
            if end:
                days = cert_days_left(end)
                if days is None:
                    if run_ok(["openssl", "x509", "-checkend", "604800", "-noout", "-in", pem]):
                        ck.ok(f"证书剩余 >7 天 (到期: {end})")
                    elif run_ok(["openssl", "x509", "-checkend", "0", "-noout", "-in", pem]):
                        ck.warn(f"证书即将过期, 剩余不足 7 天 (到期: {end}) → manage.py ssl")
                    else:
                        ck.fail(f"证书已过期或校验失败 (到期: {end}) → 手动同步: manage.py ssl")
                elif days <= 0:
                    ck.fail(f"证书已过期 (到期: {end}) → 手动同步: manage.py ssl")
                elif days <= 7:
                    ck.warn(f"证书即将过期, 剩余 {days} 天 (到期: {end})")
                else:
                    ck.ok(f"证书剩余 {days} 天 (到期: {end})")
        else:
            ck.fail(f"证书文件缺失: {pem} 或 {key} → manage.py ssl")
    else:
        ck.warn("root_domain 为空, 跳过证书检查 (node.json 缺失或未配置域名)")

    # ---- 7. 定时任务 ----
    section("[7/8] 定时任务 (cron)")
    crontab = read_text("/etc/crontab")
    if crontab is not None:
        if "nodeMonitor.sh" in crontab:
            ck.ok("nodeMonitor.sh 已注册 (每分钟流量采样)")
        else:
            ck.fail("/etc/crontab 缺少 nodeMonitor.sh 条目 → 流量统计将停止")
        if "nodeAgent.sh" in crontab:
            ck.ok("nodeAgent.sh 已注册 (每小时状态上报 + SSL 同步)")
        else:
            ck.fail("/etc/crontab 缺少 nodeAgent.sh 条目 → 节点将停止上报")
    else:
        ck.fail("/etc/crontab 不存在 → cron 未正确安装")

    # nodeMonitor 最近采样活跃度 (采样时间现持久化在 ~/nodeMonitor.json 的 last_time)
    mon = read_json(os.path.join(HOME, "nodeMonitor.json"))
    if isinstance(mon, dict):
        mt = mon.get("last_time")
        if isinstance(mt, (int, float)):
            diff = int(time.time()) - int(mt)
            if diff <= 300:
                ck.ok(f"nodeMonitor 最近采样 {diff}s 前 (正常)")
            else:
                ck.fail(f"nodeMonitor 最近采样在 {diff}s 前 (>5分钟, 流量采集可能停滞)")

    # ---- 8. 网络连通性 ----
    section("[8/8] 网络连通性")
    # 公网出口 (force_ipv4 对齐 curl -4)
    try:
        with force_ipv4():
            body = http_get("https://api.ip.sb", timeout=8)
        pub = body.decode("utf-8", "replace").strip()
    except Exception:
        pub = ""
    if pub:
        ck.ok(f"公网出口 IPv4: {pub}")
    else:
        ck.fail("无法访问公网 (api.ip.sb) → 检查网络/防火墙")

    # 面板 API
    if CFG.api_url:
        try:
            http_get(CFG.api_url, timeout=8)
            ck.ok(f"面板 API 可达: {CFG.api_url}")
        except Exception:
            ck.fail(f"面板 API 不可达: {CFG.api_url}")
    else:
        ck.warn("API_URL 未配置, 跳过面板连通性检查")

    # NODEHUB_URL
    if CFG.nodehub_url:
        try:
            http_get(f"{CFG.nodehub_url}/nodeAgent.sh", timeout=8)
            ck.ok(f"资源站可达: {CFG.nodehub_url}")
        except Exception:
            ck.fail(f"资源站不可达: {CFG.nodehub_url} (脚本/证书将无法更新)")

    # ---- 汇总 ----
    section("自检汇总")
    if ck.n_fail == 0:
        msg(f"{C_GREEN}{C_BOLD}✅ 全部通过: {ck.n_ok} 项检查正常, 未发现异常{C_RESET}")
    else:
        msg(f"{C_RED}{C_BOLD}❌ 发现 {ck.n_fail} 项异常{C_RESET} "
            f"{C_GRAY}(另 {ck.n_ok} 项正常/警告){C_RESET}")
        msg(f"{C_GRAY}提示: 异常项后已附修复命令, 可逐一执行{C_RESET}")
    return 0 if ck.n_fail == 0 else 1


# ============================================================
# 子命令 3: 查看节点状态
# ============================================================
def action_status(args):
    title("📊 节点状态")

    section("节点标识")
    if CFG.node_id:
        info(f"node_id: {CFG.node_id}")
    else:
        warn("node_id: 未配置 (节点可能未注册)")
    info(f"root_domain: {CFG.root_domain or '未配置'}")
    info(f"node_port: {CFG.node_port}")
    info(f"net_card: {CFG.net_card or '未知'}")
    info(f"面板: {CFG.panel_detected or '无 (独立模式)'}")

    # node.json 关键字段
    node_json = read_json(os.path.join(HOME, "node.json"))
    if isinstance(node_json, dict):
        section("node.json 摘要")
        info(f"node_ids: {jq_default(node_json.get('node_ids'), '无')}")
        info(f"v2_name:  {jq_default(node_json.get('v2_name'), '无')}")
        info(f"node_level: {jq_default(node_json.get('node_level'), '无')}")

    # 实时流量 (nodeMonitor.json) — 数字/字符串已分离, 直取字段
    mon = read_json(os.path.join(HOME, "nodeMonitor.json"))
    if isinstance(mon, dict):
        section("流量统计 (nodeMonitor.json)")
        info(f"当前速率: {jq_default(mon.get('mbps'), 0)} Mbps")
        info(f"峰值速率: {jq_default(mon.get('max_mbps'), 0)} Mbps")
        info(f"采样时间: {jq_default(mon.get('ts'), '未知')}")

    # 服务状态一览
    section("服务状态")
    for svc in ("xray", "nginx", "stat_client", "cron"):
        if svc_exists(svc):
            state = svc_state(svc)
            if state == "active":
                ok(f"{svc}: active")
            else:
                fail(f"{svc}: {state}")
    return 0


# ============================================================
# 子命令 4: 重启服务
# ============================================================
RESTART_TARGETS = {
    "xray": ("xray",),
    "nginx": ("nginx",),
    "stat": ("stat_client",),
    "cron": ("cron",),
    "all": ("xray", "nginx", "stat_client", "cron"),
}


def action_restart(args):
    target = args[0] if args else ""

    if not target:
        title("🔄 重启服务")
        msg(f"  {C_CYAN}1){C_RESET} xray         (代理核心)")
        msg(f"  {C_CYAN}2){C_RESET} nginx        (TLS 入口)")
        msg(f"  {C_CYAN}3){C_RESET} stat_client  (ServerStatus 探针)")
        msg(f"  {C_CYAN}4){C_RESET} cron         (定时任务)")
        msg(f"  {C_CYAN}5){C_RESET} all          (xray + nginx + stat_client + cron)")
        choice = ask(f"{C_YELLOW}选择 [1-5]: {C_RESET}")
        target = {"1": "xray", "2": "nginx", "3": "stat", "4": "cron", "5": "all"}.get(choice, "")
        if not target:
            warn("已取消")
            return 0

    svcs = RESTART_TARGETS.get(target)
    if svcs is None:
        die(f"未知服务: {target} (支持: xray|nginx|stat|cron|all)")

    title(f"🔄 重启服务: {target}")
    for svc in svcs:
        if svc_exists(svc):
            if systemctl("restart", svc) == 0:
                time.sleep(1)
                if svc_active(svc):
                    ok(f"{svc} 已重启 (active)")
                else:
                    fail(f"{svc} 重启后仍未 active → journalctl -u {svc} -n 20")
            else:
                fail(f"{svc} 重启失败")
        else:
            warn(f"{svc} 未安装, 跳过")
    return 0


# ============================================================
# 子命令 5: 手动同步 SSL 证书
# 镜像 nodeAgent.sh SyncSSL 逻辑: 下载 + 校验 + reload nginx / restart xray
# ============================================================
def action_sync_ssl(args):
    title("🔔 同步 SSL 证书")

    if not CFG.root_domain:
        die("root_domain 为空 (node.json 未配置域名), 无法同步")
    if not CFG.nodehub_url:
        die("NODEHUB_URL 未配置, 无法下载证书")
    # 注: shell 版此处检查 wget — urllib 下载无需外部命令, 该检查已移除

    os.makedirs("/etc/ssl", exist_ok=True)
    key_file = f"/etc/ssl/{CFG.root_domain}.key"
    pem_file = f"/etc/ssl/{CFG.root_domain}.pem"
    updated = False

    section(f"下载 {CFG.root_domain} 证书")
    for ext in ("key", "pem"):
        dest = f"/etc/ssl/{CFG.root_domain}.{ext}"
        info(f"下载 {CFG.root_domain}.{ext} ...")
        try:
            data = http_get(f"{CFG.nodehub_url}/ssl/{CFG.root_domain}.{ext}", timeout=30, tries=2)
        except Exception:
            fail(f"{CFG.root_domain}.{ext} 下载失败 ({CFG.nodehub_url}/ssl/{CFG.root_domain}.{ext})")
            continue
        # wget -N 等效语义: 内容有变化才落盘 (mtime 变化即视为有更新;
        # 对比范围 key+pem, 比 shell 版仅看 pem mtime 略宽, 避免漏报)
        try:
            with open(dest, "rb") as f:
                old = f.read()
        except OSError:
            old = None
        if old != data:
            with open(dest, "wb") as f:
                f.write(data)
            updated = True
        ok(f"{CFG.root_domain}.{ext} 下载完成")

    # 权限
    for path, mode in ((key_file, 0o600), (pem_file, 0o644)):
        try:
            os.chmod(path, mode)
        except OSError:
            pass

    # 格式校验
    section("证书校验")

    def file_contains(path, needle):
        try:
            with open(path, "rb") as f:
                return needle in f.read()
        except OSError:
            return False

    if file_contains(pem_file, b"BEGIN CERTIFICATE"):
        ok(f"{CFG.root_domain}.pem 格式正确")
    else:
        fail(f"{CFG.root_domain}.pem 不含 CERTIFICATE (源文件可能损坏)")
    if file_contains(key_file, b"PRIVATE KEY"):
        ok(f"{CFG.root_domain}.key 格式正确")
    else:
        fail(f"{CFG.root_domain}.key 不含 PRIVATE KEY (源文件可能损坏)")

    # 过期天数
    end = cert_enddate(pem_file)
    if end:
        info(f"证书到期: {end}")

    # 重载服务让新证书生效
    section("重载服务")
    if shutil.which("nginx") and svc_exists("nginx"):
        if run_ok(["nginx", "-t"]):
            if systemctl("reload", "nginx") == 0:
                ok("nginx 已 reload")
            else:
                warn("nginx reload 失败 (尝试 restart)")
                if systemctl("restart", "nginx") == 0:
                    ok("nginx 已 restart")
        else:
            warn("nginx -t 校验失败, 跳过 reload")
    else:
        info("nginx 未安装/未管理, 跳过")

    # xray (Xray-core) 不支持 SIGHUP 热重载 —— 收到 SIGHUP 会直接退出 (与 nginx 不同)。
    # 旧 xray.service 曾配置 ExecReload=/bin/kill -HUP, `systemctl reload xray` 会把 xray
    # 杀死; 而 reload 退出码恒为 0 (systemd 只看 kill 命令是否执行成功), 旧 "reload 失败
    # 回退 restart" 判断永不触发 (死代码) → 静默停机。新 service 已无 ExecReload, reload 会
    # 直接报错。两种情况下 reload 都不可用, 统一改用 restart + is-active 健康校验。
    # 秒级断连可接受 (证书每天才更新一次)。
    if svc_exists("xray"):
        if systemctl("restart", "xray") == 0:
            # restart 后轮询最多 5s 等 active (is-active 偶有滞后)
            for _ in range(5):
                time.sleep(1)
                if svc_active("xray"):
                    break
            if svc_active("xray"):
                ok("xray 已 restart 并通过健康校验 (active)")
            else:
                fail("xray restart 后 is-active 非 active — 请检查 config.json / 证书")
        else:
            fail("xray restart 失败 — 请检查 xray.service / config.json / 证书格式")

    section("完成")
    if updated:
        ok("证书已更新并重载服务")
    else:
        info("证书未变化 (已是最新)")
    return 0


# ============================================================
# 子命令 6: 查看日志
# ============================================================
LOG_FILES = {
    "agent": ("~/nodeLogs", "nodeLogs"),
    "monitor": ("/tmp/nodeMonitor.log", "/tmp/nodeMonitor.log"),
    "unlock": ("/tmp/unlockCheck.out", "/tmp/unlockCheck.out"),
}


def _log_targets():
    msg(f"  {C_CYAN}agent{C_RESET}    ~/nodeLogs (nodeAgent 上报日志)")
    msg(f"  {C_CYAN}monitor{C_RESET}  /tmp/nodeMonitor.log (流量采样)")
    msg(f"  {C_CYAN}unlock{C_RESET}   /tmp/unlockCheck.out (解锁检测)")
    msg(f"  {C_CYAN}xray{C_RESET}     journalctl -u xray")
    msg(f"  {C_CYAN}nginx{C_RESET}    journalctl -u nginx")


def action_logs(args):
    which = args[0] if args else ""

    if not which:
        title("📜 查看日志")
        _log_targets()
        which = ask(f"{C_YELLOW}选择日志 [输入名称, 默认 agent]: {C_RESET}") or "agent"

    n_lines = 50
    if which in LOG_FILES:
        display, path = LOG_FILES[which]
        real = os.path.expanduser(path)
        title(f"📜 {display} (尾部 {n_lines} 行)")
        lines = tail_lines(real, n_lines)
        if lines is None:
            warn(f"{display} 不存在")
        else:
            for line in lines:
                msg(line)
    elif which in ("xray", "nginx"):
        title(f"📜 journalctl -u {which} (尾部 {n_lines} 行)")
        try:
            p = subprocess.run(["journalctl", "-u", which, "--no-pager", "-n", str(n_lines)],
                               stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                               text=True, errors="replace")
            if p.returncode != 0:
                warn("journalctl 不可用")
            else:
                sys.stdout.write(p.stdout)
        except FileNotFoundError:
            warn("journalctl 不可用")
    else:
        _log_targets()
        die(f"未知日志: {which}")
    return 0


# ============================================================
# 子命令 7: 更新本地脚本 (从 NODEHUB_URL 重新下载)
# ============================================================
def action_update(args):
    title("📥 更新本地脚本")
    if not CFG.nodehub_url:
        die("NODEHUB_URL 未配置, 无法下载")

    for name in ("nodeAgent.sh", "nodeMonitor.sh", "unlockCheck.sh"):
        info(f"更新 {name} ...")
        dest = os.path.join(HOME, name)
        try:
            data = http_get(f"{CFG.nodehub_url}/{name}", timeout=30, tries=3)
            with open(dest, "wb") as f:
                f.write(data)
            os.chmod(dest, 0o755)
            if os.path.getsize(dest) > 0:
                ok(f"{name} 更新成功 ({os.path.getsize(dest)} bytes)")
            else:
                fail(f"{name} 更新后为空")
        except Exception:
            fail(f"{name} 下载失败")

    if confirm("是否重启 cron 以立即应用 nodeAgent/nodeMonitor 更新?"):
        if systemctl("restart", "cron") == 0 or systemctl("restart", "crond") == 0:
            ok("cron 已重启")
        else:
            warn("cron 重启失败")
    return 0


# ============================================================
# 子命令 8: 重新安装代理
# ============================================================
def action_reinstall(args):
    title("♻️  重新安装代理 (proxyInstall.sh)")
    warn("此操作将重新注册节点并重装 xray/nginx, 可能短暂中断服务!")

    if not CFG.nodehub_url:
        die("NODEHUB_URL 未配置, 无法下载 proxyInstall.sh")

    if not confirm("确认要重新安装吗?"):
        info("已取消")
        return 0

    section("下载并执行 proxyInstall.sh")
    try:
        data = http_get(f"{CFG.nodehub_url}/proxyInstall.sh", timeout=60, tries=3)
        with open("/tmp/proxyInstall.sh", "wb") as f:
            f.write(data)
    except Exception:
        die("proxyInstall.sh 下载失败")
    os.chmod("/tmp/proxyInstall.sh", 0o755)
    ok("proxyInstall.sh 下载完成, 开始执行")
    try:
        rc = subprocess.run(["sh", "/tmp/proxyInstall.sh"], cwd="/tmp").returncode
    except (FileNotFoundError, OSError):
        rc = 1
    return rc  # 透传安装器退出码 (对齐 shell 版行为)


# ============================================================
# 交互式菜单
# ============================================================
def show_menu():
    msg()
    title(f"nodeHub 节点运维菜单 {RUN_VERSION}")
    node_line = f"节点: {CFG.node_id or '未配置'}"
    if CFG.root_domain:
        node_line += f" | {CFG.root_domain}"
    msg(f"  {C_GRAY}{node_line}{C_RESET}")
    msg()
    msg(f"  {C_CYAN} 1{C_RESET}) 🔓 流媒体解锁检测")
    msg(f"  {C_CYAN} 2{C_RESET}) 🩺 节点故障自检")
    msg(f"  {C_CYAN} 3{C_RESET}) 📊 查看节点状态")
    msg(f"  {C_CYAN} 4{C_RESET}) 🔄 重启服务")
    msg(f"  {C_CYAN} 5{C_RESET}) 🔔 同步 SSL 证书")
    msg(f"  {C_CYAN} 6{C_RESET}) 📜 查看日志")
    msg(f"  {C_CYAN} 7{C_RESET}) 📥 更新本地脚本")
    msg(f"  {C_CYAN} 8{C_RESET}) ♻️  重新安装代理")
    msg(f"  {C_CYAN} q{C_RESET}) 🚪 退出")
    msg()


MENU_ACTIONS = {
    "1": action_unlock_check,
    "2": action_self_check,
    "3": action_status,
    "4": action_restart,
    "5": action_sync_ssl,
    "6": action_logs,
    "7": action_update,
    "8": action_reinstall,
}


def menu_loop():
    while True:
        show_menu()
        opt = ask(f"{C_BOLD}{C_YELLOW}请选择: {C_RESET}")
        if opt in ("q", "Q", "quit", "exit"):
            msg(f"{C_GREEN}再见 👋{C_RESET}")
            break
        if not opt:
            continue
        handler = MENU_ACTIONS.get(opt)
        if handler is None:
            warn(f"无效选择: {opt}")
        else:
            handler([])
        pause()


# ============================================================
# 帮助
# ============================================================
def usage():
    sys.stdout.write(f"""nodeHub 运维菜单 {RUN_VERSION}

用法:
  python3 manage.py              交互式菜单
  python3 manage.py <子命令>     非交互执行单个操作

子命令:
  unlock            重新测试流媒体解锁 (清缓存重跑)
  check             节点故障自检 (服务/端口/配置/证书/磁盘/网络)
  status            查看节点状态摘要
  restart <svc>     重启服务 (xray|nginx|stat|cron|all)
  ssl               手动同步 SSL 证书并重载服务
  logs <name>       查看日志 (agent|monitor|unlock|xray|nginx)
  update            从 NODEHUB_URL 更新本地脚本
  reinstall         重新运行 proxyInstall.sh
  help              显示本帮助

示例:
  python3 manage.py check                 # 一键自检
  python3 manage.py restart xray          # 重启 xray
  python3 manage.py logs xray             # 查看 xray 日志
  python3 manage.py ssl                   # 手动同步证书

退出码:
  check 子命令: 全部通过返回 0, 存在异常返回 1 (可用于监控告警)
""")


# ============================================================
# 入口
# ============================================================
# root 检查 (大多数操作需要 root, 仅查看/帮助不需要)
NEED_ROOT = {"restart", "ssl", "update", "reinstall", "unlock"}

SUBCOMMANDS = {
    "unlock": action_unlock_check,
    "check": action_self_check,
    "status": action_status,
    "restart": action_restart,
    "ssl": action_sync_ssl,
    "logs": action_logs,
    "update": action_update,
    "reinstall": action_reinstall,
}


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    load_env()

    if not argv:
        # 无参数: 启动交互菜单 (需 TTY)
        if not sys.stdin.isatty():
            usage()
            msg()
            die("非交互环境请使用子命令 (见上方帮助), 例如: python3 manage.py check")
        menu_loop()
        return 0

    cmd, rest = argv[0], argv[1:]
    if cmd in ("-h", "--help", "help"):
        usage()
        return 0
    if cmd in NEED_ROOT and os.geteuid() != 0:
        die("需要 root 权限")

    handler = SUBCOMMANDS.get(cmd)
    if handler is None:
        usage()
        msg()
        die(f"未知子命令: {cmd}")
    rc = handler(rest)
    # 各子命令返回退出码 (check: 全部通过 0 / 存在异常 1); None 视为 0
    return 0 if rc is None else int(rc)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        print(f"\n{C_GREEN}再见 👋{C_RESET}")
        sys.exit(130)
    except BrokenPipeError:
        # 管道下游提前关闭 (如 `... | head`): 静默退出不刷堆栈;
        # stdout 重定向 devnull, 抑制解释器收尾 flush 的二次 BrokenPipeError
        os.dup2(os.open(os.devnull, os.O_WRONLY), sys.stdout.fileno())
        sys.exit(141)  # 128 + SIGPIPE, 与 shell 工具管道约定一致
