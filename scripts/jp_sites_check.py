#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
jp_sites_check.py — 服务器 IPv4 对日本电商网站支持检测

检测本机 IPv4 出口是否被以下日本网站支持(未屏蔽)。这些站点会对
海外 IP / 数据中心 IP / 滥用过的 IP 返回 403 拦截页(而非站点正常页面):

  * Sofmap ソフマップ          https://www.sofmap.com/
  * Toranoana とらのあな       https://ecs.toranoana.jp/
  * Animate アニメイト通販     https://www.animate-onlineshop.jp/
  * Gamers ゲーマーズ          https://www.gamers.co.jp/
  * Melonbooks メロンブックス  https://www.melonbooks.co.jp/

判定逻辑(基于 2026-11 实测指纹校准):
  * HTTP 403/406/429/451          → no (被屏蔽; 4xx 拦截是最强信号)
  * 2xx + 站点拦截页指纹          → no (以 200 伪装的拦截/维护页)
  * 2xx + 标题含站点正常标识      → yes (已验证)
  * 2xx 但标题无站点标识          → yes (未验证; 403 才是屏蔽信号,
                                    200 说明未拦截, 标识缺失多为改版)
  * 网络错误/超时/5xx             → unknown (不可断言是屏蔽还是网络问题)

实测拦截页指纹(数据中心 IP):
  animate   403 "アクセス制限のお知らせ / Access Restricted"
  gamers    403 标题 "メンテナンスのお知らせ" / "404 - ドキュメントが見つかりません"(多变, 以状态码为准)
  melonbooks 403 标题 "海外からのアクセス制限につきまして"

依赖: 仅 Python3 标准库 (与 unlockCheck 系列脚本同口径, 目标 py3.6+)。
所有连接强制 IPv4 (AF_INET), 不测 IPv6。

用法:
  python3 jp_sites_check.py                     # 全站检测, 人类可读报告
  python3 jp_sites_check.py --json              # JSON 输出到 stdout
  python3 jp_sites_check.py --site melonbooks   # 只测指定站点(可多次)
  python3 jp_sites_check.py --proxy http://127.0.0.1:7890   # 经代理测其他出口

输出:
  * 人类可读报告 → stdout
  * JSON 结果    → /tmp/jp_sites_check_result.json (--output 覆盖, 置空禁用)
  * --json 时 JSON 亦打印到 stdout (报告转 stderr)

退出码:
  0 = 检测完成(混合 yes/no 不影响); 1 = 全部站点 unknown(疑似断网); 2 = 用法错误
"""

import argparse
import html as html_lib
import http.client
import ipaddress
import json
import os
import random
import re
import socket
import ssl
import sys
import time
from datetime import datetime
from urllib import error as urlerror
from urllib import request as urlrequest

SCRIPT_VERSION = "1.0.0"
DEFAULT_RESULT_FILE = "/tmp/jp_sites_check_result.json"
DEFAULT_TIMEOUT = 15
DEFAULT_RETRIES = 1
MAX_BODY_SCAN = 64 * 1024  # 拦截指纹只扫描前 64KB, 防大页面拖慢匹配

# ============================================================
# 站点配置
# ok_markers    仅匹配 <title>(正常页标题含品牌词)
# block_markers 站点专属拦截指纹(标题+正文均匹配; 通用指纹见下)
# ============================================================
SITES = [
    {
        "key": "sofmap",
        "name": "Sofmap ソフマップ",
        "url": "https://www.sofmap.com/",
        "ok_markers": ["ソフマップ", "sofmap"],
        "block_markers": [],
    },
    {
        "key": "toranoana",
        "name": "Toranoana とらのあな",
        "url": "https://ecs.toranoana.jp/",
        "ok_markers": ["とらのあな", "toranoana"],
        "block_markers": [],
    },
    {
        "key": "animate",
        "name": "Animate アニメイト通販",
        "url": "https://www.animate-onlineshop.jp/",
        "ok_markers": ["アニメイト", "animate"],
        "block_markers": ["アクセス制限のお知らせ", "access restricted"],
    },
    {
        "key": "gamers",
        "name": "Gamers ゲーマーズ",
        "url": "https://www.gamers.co.jp/",
        "ok_markers": ["ゲーマーズ", "gamers"],
        # gamers 拦截页以 403 下发且页面多变; 200 伪装场景靠这两个标题兜底
        "block_markers": ["メンテナンスのお知らせ", "404 - ドキュメントが見つかりません"],
    },
    {
        "key": "melonbooks",
        "name": "Melonbooks メロンブックス",
        "url": "https://www.melonbooks.co.jp/",
        "ok_markers": ["メロンブックス", "melonbooks"],
        "block_markers": ["海外からのアクセス制限"],
    },
]

# 通用拦截指纹 —— 仅匹配 <title>(正文误报风险高, 正文只匹配站点专属指纹)
GENERIC_BLOCK_MARKERS = [
    "access denied",
    "access restricted",
    "forbidden",
    "海外からのアクセス制限",
    "not available in your country",
    "access from overseas",
]

# 403 系状态码 = 站点 WAF 主动拒绝
BLOCK_STATUS = {403, 406, 429, 451}

USER_AGENTS = [
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/121.0.0.0 Safari/537.36",
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:121.0) Gecko/20100101 Firefox/121.0",
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10.15; rv:121.0) Gecko/20100101 Firefox/121.0",
]

# 出口 IPv4 探测服务(尽力而为, 全挂不算失败)
IP_DETECT_SERVICES = [
    "https://api.ipify.org?format=json",
    "https://api.ip.sb/ip",
]

# ============================================================
# 强制 IPv4 的 HTTP(S) 连接 (同 notebooklm_unlock_checker.py 方案)
# ============================================================


class IPv4HTTPConnection(http.client.HTTPConnection):
    def connect(self):
        addr_infos = socket.getaddrinfo(
            self.host, self.port or 80, socket.AF_INET, socket.SOCK_STREAM
        )
        if not addr_infos:
            raise OSError("no IPv4 address for %s" % self.host)
        af, socktype, proto, _canon, sa = addr_infos[0]
        sock = socket.socket(af, socktype, proto)
        sock.settimeout(self.timeout)
        if self.source_address:
            sock.bind(self.source_address)
        sock.connect(sa)
        self.sock = sock


class IPv4HTTPSConnection(http.client.HTTPSConnection):
    def connect(self):
        addr_infos = socket.getaddrinfo(
            self.host, self.port or 443, socket.AF_INET, socket.SOCK_STREAM
        )
        if not addr_infos:
            raise OSError("no IPv4 address for %s" % self.host)
        af, socktype, proto, _canon, sa = addr_infos[0]
        sock = socket.socket(af, socktype, proto)
        sock.settimeout(self.timeout)
        if self.source_address:
            sock.bind(self.source_address)
        sock.connect(sa)
        self.sock = sock
        if self._tunnel_host:
            self._tunnel()
            server_hostname = self._tunnel_host
        else:
            server_hostname = self.host
        self.sock = self._context.wrap_socket(
            self.sock, server_hostname=server_hostname
        )


class IPv4HTTPHandler(urlrequest.HTTPHandler):
    def http_open(self, req):
        return self.do_open(IPv4HTTPConnection, req)


class IPv4HTTPSHandler(urlrequest.HTTPSHandler):
    def https_open(self, req):
        return self.do_open(IPv4HTTPSConnection, req)


def build_opener(proxy=None):
    handlers = [IPv4HTTPHandler(), IPv4HTTPSHandler()]
    if proxy:
        handlers.append(urlrequest.ProxyHandler({"http": proxy, "https": proxy}))
    else:
        handlers.append(urlrequest.ProxyHandler({}))  # 忽略环境变量代理, 保证测的是本机直连出口
    return urlrequest.build_opener(*handlers)


# ============================================================
# 页面解析
# ============================================================


def decode_body(body, content_type):
    """按 Content-Type charset 解码; sofmap 为 Shift_JIS, 逐级回退"""
    charset = None
    if content_type:
        m = re.search(r"charset=[\"']?([\w\-]+)", content_type, re.IGNORECASE)
        if m:
            charset = m.group(1).lower()
    candidates = []
    if charset:
        candidates.append(charset)
    candidates += ["utf-8", "shift_jis"]
    for enc in candidates:
        try:
            return body.decode(enc)
        except (UnicodeDecodeError, LookupError):
            continue
    return body.decode("utf-8", errors="replace")


def extract_title(page_text):
    m = re.search(r"<title[^>]*>(.*?)</title>", page_text, re.IGNORECASE | re.DOTALL)
    if not m:
        return ""
    title = html_lib.unescape(m.group(1))
    return re.sub(r"\s+", " ", title).strip()


def match_marker(haystack_lower, markers):
    for marker in markers:
        if marker.lower() in haystack_lower:
            return marker
    return None


# ============================================================
# 检测
# ============================================================


def probe_site(opener, site, timeout, retries):
    """单站点探测 → {status: yes/no/unknown, ...detail}"""
    result = {
        "name": site["name"],
        "url": site["url"],
        "status": "unknown",
        "http_status": None,
        "final_url": None,
        "title": "",
        "matched": "",
        "detail": "",
        "elapsed_ms": None,
    }

    last_err = ""
    for attempt in range(retries + 1):
        if attempt:
            time.sleep(2)  # 重试间隔
        req = urlrequest.Request(
            site["url"],
            headers={
                "User-Agent": random.choice(USER_AGENTS),
                "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
                "Accept-Language": "ja,en;q=0.8",
            },
        )
        start = time.time()
        try:
            resp = opener.open(req, timeout=timeout)
            body = resp.read(MAX_BODY_SCAN)
            code, final_url, ctype = (
                resp.status if hasattr(resp, "status") else resp.getcode(),
                resp.geturl(),
                resp.headers.get("Content-Type", ""),
            )
        except urlerror.HTTPError as e:
            # 4xx/5xx 会抛 HTTPError —— 本身就是一次完整响应
            try:
                body = e.read(MAX_BODY_SCAN)
            except Exception:
                body = b""
            code, final_url, ctype = e.code, e.geturl() or site["url"], e.headers.get(
                "Content-Type", ""
            ) if e.headers else ""
        except Exception as e:  # 网络/超时/TLS/DNS
            last_err = describe_net_error(e)
            continue

        result["elapsed_ms"] = int((time.time() - start) * 1000)
        result["http_status"] = code
        result["final_url"] = final_url

        page = decode_body(body, ctype)
        result["title"] = extract_title(page)
        title_lower = result["title"].lower()
        body_lower = page.lower()

        # ---- 1. 拦截状态码(最强信号, 不重试 —— 重试只会捶 WAF) ----
        if code in BLOCK_STATUS:
            result["status"] = "no"
            # 站点专属指纹扫标题+正文(animate 拦截页无 <title>, 指纹在正文);
            # 通用指纹仅扫标题(正文误报风险高)
            result["matched"] = (
                match_marker(title_lower + "\n" + body_lower, site["block_markers"])
                or match_marker(title_lower, GENERIC_BLOCK_MARKERS)
                or ""
            )
            result["detail"] = "HTTP %d 拦截%s" % (
                code,
                "(指纹: %s)" % result["matched"] if result["matched"] else "(无拦截页正文)",
            )
            return result

        # ---- 2. 5xx/其他 4xx → 不可断言, 允许重试 ----
        if code >= 500 or (400 <= code < 500):
            last_err = "HTTP %d" % code
            continue

        # ---- 3. 2xx/3xx(重定向已被 follow) ----
        site_block = match_marker(
            title_lower + "\n" + body_lower, site["block_markers"]
        ) or match_marker(title_lower, GENERIC_BLOCK_MARKERS)
        if site_block:
            result["status"] = "no"
            result["matched"] = site_block
            result["detail"] = "拦截页指纹: %s" % site_block
            return result

        ok = match_marker(title_lower, site["ok_markers"])
        result["matched"] = ok or ""
        if ok:
            result["status"] = "yes"
            result["detail"] = "HTTP %d, 标题验证通过" % code
        else:
            result["status"] = "yes"
            result["detail"] = "HTTP %d, 标题未匹配品牌词(疑似正常, 请复核标题)" % code
        return result

    # 全部尝试均网络失败
    result["status"] = "unknown"
    result["detail"] = "网络错误: %s" % last_err
    return result


def describe_net_error(e):
    """网络错误归一化为人类可读短语"""
    reason = getattr(e, "reason", None)
    inner = reason if reason is not None else e
    if isinstance(inner, socket.gaierror):
        return "DNS 解析失败"
    if isinstance(inner, (socket.timeout, TimeoutError)):
        return "超时"
    if isinstance(inner, ConnectionResetError):
        return "连接被重置"
    if isinstance(inner, ConnectionRefusedError):
        return "连接被拒绝"
    if isinstance(inner, ssl.SSLError):
        return "TLS 错误(%s)" % str(getattr(inner, "reason", inner))[:80]
    if isinstance(inner, OSError):
        return "连接失败(%s)" % str(inner)[:80]
    return str(inner)[:120] or e.__class__.__name__


def detect_egress_ipv4(opener, timeout):
    """尽力而为探测出口 IPv4; 失败返回 None(不算检测失败)"""
    for svc in IP_DETECT_SERVICES:
        try:
            req = urlrequest.Request(
                svc, headers={"User-Agent": random.choice(USER_AGENTS)}
            )
            resp = opener.open(req, timeout=min(timeout, 10))
            text = resp.read(512).decode("utf-8", errors="replace").strip()
            if svc.endswith("json"):
                text = json.loads(text).get("ip", "")
            ipaddress.IPv4Address(text)  # 必须是合法 IPv4
            return text
        except Exception:
            continue
    return None


# ============================================================
# 报告
# ============================================================

ICON = {"yes": "✅", "no": "❌", "unknown": "❓"}
LABEL = {"yes": "支持", "no": "被屏蔽", "unknown": "未知"}
COLOR = {"yes": "\033[32m", "no": "\033[31m", "unknown": "\033[33m"}
RESET = "\033[0m"


def render_report(egress_ip, results, color=True, stream=sys.stdout):
    c = lambda s: s  # noqa: E731
    def paint(status, text):
        if not color:
            return text
        return COLOR[status] + text + RESET

    w = stream.write
    w("=" * 68 + "\n")
    w(" 日本电商网站 IPv4 支持检测  jp_sites_check.py v%s\n" % SCRIPT_VERSION)
    w("=" * 68 + "\n")
    w(" 出口 IPv4 : %s\n" % (egress_ip or "探测失败(不代表站点不可达)"))
    w("-" * 68 + "\n")
    for i, (site, res) in enumerate(results, 1):
        w(" [%d/%d] %s\n" % (i, len(results), res["name"]))
        w("       URL    : %s\n" % site["url"])
        w(
            "       结果   : %s\n"
            % paint(res["status"], "%s %s" % (ICON[res["status"]], LABEL[res["status"]]))
        )
        if res["http_status"] is not None:
            extra = ""
            if res["elapsed_ms"] is not None:
                extra = ", %dms" % res["elapsed_ms"]
            w("       HTTP   : %d%s\n" % (res["http_status"], extra))
        if res["title"]:
            w("       标题   : %s\n" % res["title"][:80])
        if res["final_url"] and res["final_url"] != site["url"]:
            w("       跳转   : %s\n" % res["final_url"])
        w("       说明   : %s\n" % (res["detail"] or "-"))
    summary = {s: sum(1 for _, r in results if r["status"] == s) for s in ICON}
    w("-" * 68 + "\n")
    w(
        " 汇总: 支持 %d / 被屏蔽 %d / 未知 %d  (共 %d)\n"
        % (summary["yes"], summary["no"], summary["unknown"], len(results))
    )
    w("=" * 68 + "\n")


def build_result_json(egress_ip, results):
    summary = {s: sum(1 for _, r in results if r["status"] == s) for s in ICON}
    return {
        "script": "jp_sites_check.py",
        "version": SCRIPT_VERSION,
        "timestamp": datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
        "egress_ipv4": egress_ip,
        "summary": {
            "supported": summary["yes"],
            "blocked": summary["no"],
            "unknown": summary["unknown"],
            "total": len(results),
        },
        "results": {
            site["key"]: dict(res, supported={"yes": True, "no": False}.get(res["status"]))
            for site, res in results
        },
    }


# ============================================================
# 入口
# ============================================================


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="服务器 IPv4 对日本电商网站(sofmap/toranoana/animate/gamers/melonbooks)支持检测",
        formatter_class=argparse.ArgumentDefaultsHelpFormatter,
    )
    parser.add_argument("--json", action="store_true", help="JSON 输出到 stdout(报告转 stderr)")
    parser.add_argument(
        "--site", action="append", dest="sites", metavar="KEY",
        choices=[s["key"] for s in SITES],
        help="只检测指定站点(可多次, 默认全部)",
    )
    parser.add_argument("--timeout", type=int, default=DEFAULT_TIMEOUT, help="单次请求超时(秒)")
    parser.add_argument("--retries", type=int, default=DEFAULT_RETRIES, help="失败重试次数")
    parser.add_argument("--proxy", metavar="URL", help="经 HTTP 代理检测(测其他出口)")
    parser.add_argument(
        "--output", default=DEFAULT_RESULT_FILE, metavar="PATH",
        help="结果 JSON 落盘路径(置空 '' 禁用)",
    )
    parser.add_argument("--no-color", action="store_true", help="禁用颜色输出")
    args = parser.parse_args(argv)

    # 非 UTF-8 locale(POSIX/C cron 环境)下打印日文标题不炸
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(errors="replace")
        except Exception:
            pass

    selected = [s for s in SITES if not args.sites or s["key"] in args.sites]
    opener = build_opener(args.proxy)

    egress_ip = detect_egress_ipv4(opener, args.timeout)
    results = []
    for site in selected:
        results.append((site, probe_site(opener, site, args.timeout, args.retries)))
        if site is not selected[-1]:
            time.sleep(random.uniform(0.8, 1.6))  # 站点间隔, 降低 WAF 联防特征

    payload = build_result_json(egress_ip, results)
    if args.output:
        try:
            with open(args.output, "w", encoding="utf-8") as f:
                json.dump(payload, f, ensure_ascii=False, indent=2)
        except OSError as e:
            print("警告: 结果落盘失败 %s: %s" % (args.output, e), file=sys.stderr)

    color = not args.no_color
    if args.json:
        json.dump(payload, sys.stdout, ensure_ascii=False, indent=2)
        sys.stdout.write("\n")
        render_report(egress_ip, results, color=color, stream=sys.stderr)
    else:
        render_report(egress_ip, results, color=color, stream=sys.stdout)
        if args.output:
            print(" JSON 结果: %s" % args.output)

    # 全 unknown + 出口探测失败 → 疑似本机断网, 与"站点屏蔽"区分开
    if all(res["status"] == "unknown" for _, res in results) and not egress_ip:
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
