#!/bin/sh
# ============================================================
# manage.sh — nodeHub 节点运维菜单 · 兼容入口 (远程优先自更新)
#
# 每次运行先尝试从 NODEHUB_URL 拉取最新 manage.py (内容三关校验:
#   非空 + #! 开头 + python3 语法校验), 成功则替换 ~/manage.py 并执行;
#   拉取/校验失败自动回退本地副本 (同目录 > ~/manage.py > /tmp/manage.py),
#   运维能力不因资源站故障而失效 (短超时 ≤15s, 不阻塞运维)。
# 逃生门: MANAGE_LOCAL=1 跳过远程拉取, 直接用本地副本 (离线排障/开发调试)。
#
# 用法 (历史用法完全不变):
#   交互模式:   sh manage.sh              (显示菜单)
#   非交互模式: sh manage.sh <子命令>     (unlock|check|status|restart|ssl|logs|update|reinstall|help)
#
# exec 替换进程: 退出码 / TTY 交互 / 输出 均原样透传
# 方案: plans/unlock/manage-unlock-retest.md
# ============================================================

command -v python3 >/dev/null 2>&1 || {
    echo "❌ python3 不可用, 请先安装: apt install -y python3 (或 yum install -y python3)" >&2
    exit 1
}

_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P) 2>/dev/null || _dir=$(dirname -- "$0")

# 本地定位 (兜底链; 校验非空 + #! 开头, 与 proxyInstall.sh FetchValidated 同口径)
_find_local_py() {
    for _cand in "${_dir}/manage.py" "${HOME}/manage.py" /tmp/manage.py; do
        if [ -s "$_cand" ] && [ "$(head -c 2 "$_cand" 2>/dev/null)" = "#!" ]; then
            printf '%s' "$_cand"
            return 0
        fi
    done
    return 1
}

_py=""

# ---- 远程优先: 从 NODEHUB_URL 拉取最新 manage.py (MANAGE_LOCAL=1 跳过) ----
if [ "${MANAGE_LOCAL:-0}" != "1" ]; then
    # 读 NODEHUB_URL (与 unlockCheck.sh LoadEnv 同口径; 无 scheme 自动补 https://)
    [ -f "${HOME}/.env" ] && . "${HOME}/.env"
    [ -f "${HOME}/node.env" ] && . "${HOME}/node.env"
    case "${NODEHUB_URL:-}" in
        http*) ;;
        '')   ;;
        *)    NODEHUB_URL="https://${NODEHUB_URL}" ;;
    esac

    if [ -n "${NODEHUB_URL:-}" ]; then
        _tmp="/tmp/manage.py.fetch.$$"
        _fetched=0
        # 短超时下载 (wget 优先, curl 兜底; 一次性尝试, 失败不阻塞)
        if command -v wget >/dev/null 2>&1; then
            wget --timeout=15 --tries=1 -qO "$_tmp" "${NODEHUB_URL}/manage.py" 2>/dev/null && _fetched=1
        elif command -v curl >/dev/null 2>&1; then
            # -f: HTTP 4xx/5xx 直接失败, 不落错误页 (防 404 HTML 过内容校验)
            curl -fsS --connect-timeout 10 --max-time 15 -o "$_tmp" "${NODEHUB_URL}/manage.py" 2>/dev/null && _fetched=1
        fi

        # 内容三关校验: 非空 + #! 开头 + python3 语法 (py_compile, 拦截坏文件
        # 覆盖本地副本; 编译产物 __pycache__ 落 /tmp, 不污染 ~)
        if [ "$_fetched" = "1" ] && [ -s "$_tmp" ] \
           && [ "$(head -c 2 "$_tmp" 2>/dev/null)" = "#!" ] \
           && python3 -m py_compile "$_tmp" 2>/dev/null; then
            chmod 755 "$_tmp"
            if mv -f "$_tmp" "${HOME}/manage.py" 2>/dev/null; then
                _py="${HOME}/manage.py"
                echo "ℹ️ 已拉取远程 manage.py → ${HOME}/manage.py (资源站最新版)" >&2
            else
                rm -f "$_tmp"
            fi
        else
            rm -f "$_tmp"
        fi
        [ -n "$_py" ] || echo "⚠️ 远程 manage.py 拉取/校验失败 (${NODEHUB_URL}/manage.py), 使用本地副本 (MANAGE_LOCAL=1 可跳过远程)" >&2
    fi
fi

# ---- 本地兜底 ----
if [ -z "$_py" ]; then
    _py=$(_find_local_py) || {
        echo "❌ 未找到 manage.py (期望与 manage.sh 同目录, 或位于 ~/manage.py)" >&2
        echo "   重新部署: 重跑 proxyInstall.sh (Step 4.6), 或从 NODEHUB_URL 手动下载" >&2
        exit 1
    }
fi

exec python3 "$_py" "$@"
