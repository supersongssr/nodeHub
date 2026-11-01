#!/bin/sh
# ============================================================
# manage.sh — nodeHub 节点运维菜单 · 兼容入口 (薄包装)
#
# 菜单主体已改造为 manage.py (python3 标准库实现, 零第三方依赖),
# 本脚本仅负责定位 manage.py 并转发, 历史用法完全不变:
#   交互模式:   sh manage.sh              (显示菜单)
#   非交互模式: sh manage.sh <子命令>     (unlock|check|status|restart|ssl|logs|update|reinstall|help)
#
# exec 替换进程: 退出码 / TTY 交互 / 输出 均原样透传
# ============================================================

# 定位 manage.py: 本脚本同目录 > ~/manage.py > /tmp/manage.py
# (校验非空 + #! 开头, 与 proxyInstall.sh FetchValidated script 同口径)
_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P) 2>/dev/null || _dir=$(dirname -- "$0")
_py=""
for _cand in "${_dir}/manage.py" "${HOME}/manage.py" /tmp/manage.py; do
    if [ -s "$_cand" ] && [ "$(head -c 2 "$_cand" 2>/dev/null)" = "#!" ]; then
        _py="$_cand"; break
    fi
done

[ -n "$_py" ] || {
    echo "❌ 未找到 manage.py (期望与 manage.sh 同目录, 或位于 ~/manage.py)" >&2
    echo "   重新部署: 重跑 proxyInstall.sh (Step 4.6), 或从 NODEHUB_URL 手动下载" >&2
    exit 1
}

command -v python3 >/dev/null 2>&1 || {
    echo "❌ python3 不可用, 请先安装: apt install -y python3 (或 yum install -y python3)" >&2
    exit 1
}

exec python3 "$_py" "$@"
