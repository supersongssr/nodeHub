#!/usr/bin/env bats
# ============================================================
# test_node_agent_log_policy.bats — 日志策略自愈 (EnsureJournaldCap / EnsureLogrotate) + CleanLogs 文案
# 覆盖 (plans/log-clean-root-fix.md §2D):
#   T1 journald drop-in 缺失 → 写入 SystemMaxUse=150M + restart 一次 + vacuum 到 cap, info 不推 TG
#   T2 幂等: 二次运行零动作 (不重启)
#   T3 FileDescriptorStoreMax=0 (旧 systemd) → 不重启, 仍 vacuum
#   T4 写入失败 → warn 一次; 持续失败静默; 恢复 info
#   T5 LOG_CLEAN_JOURNAL_MB=0 → 完全跳过
#   T6 JOURNALD_MAX_USE_MB ≥ 阈值 → 强制回落阈值 × 3/4
#   T7 logrotate 规则 00- 前缀最先加载接管发行版 nginx 规则 (不再让位去重) + 旧文件迁移 + cron.d 幂等
#   T8 EnsureLogrotate 巡检模式不装包 (返回 1, 不调 apt-get); 参数 1 时才装
#   T9 CleanLogs 文案按触发源分流 (journald / 文件)
#   T10-T14 EnsureNginxTuning: proxy.conf access_log off + worker_connections 上调 + nginx -t 回滚 + 关闭开关
#
# 隔离: HOME=mktemp; /etc、/run/systemd/system、/var/log/journal 在被测函数库里 sed 重定向到临时目录
#       (测试机常为 root, chmod 挡不住, 必须改路径); systemctl/journalctl/logrotate/apt-get 全桩
# ============================================================

load 'test_helper'

AGENT_SRC="${PROJECT_ROOT}/nodeAgent.sh"
STUB_BIN=""
CALLS=""        # 桩调用记录
TG_LOG=""
WRAPPER=""

setup() {
    TEST_TMPDIR="$(mktemp -d)"
    export HOME="${TEST_TMPDIR}"
    STUB_BIN="${TEST_TMPDIR}/bin";  mkdir -p "$STUB_BIN"
    CALLS="${TEST_TMPDIR}/calls.log"
    TG_LOG="${TEST_TMPDIR}/tg.log"

    # ---- 被测函数库: 去掉 Main + 把 /etc、/run/systemd/system、/var/log/journal 重定向到临时根 ----
    sed -e 's/^Main "\$@"$/: # Main disabled for test/' \
        -e "s#/etc/#${TEST_TMPDIR}/etc/#g" \
        -e "s#/run/systemd/system#${TEST_TMPDIR}/run/systemd/system#g" \
        -e "s#/var/log/journal#${TEST_TMPDIR}/var/log/journal#g" \
        "$AGENT_SRC" > "${TEST_TMPDIR}/agent.lib.sh"
    WRAPPER="${TEST_TMPDIR}/run.sh"
    cat > "$WRAPPER" <<'EOF'
#!/bin/sh
. "$1"; shift
set +e
"$@"
_rc=$?
trap - EXIT   # 清除 nodeAgent 的 OnError EXIT trap
exit $_rc
EOF

    export TG_NOTIFY_THROTTLE=0
    export TELEGRAM_BOT_TOKEN="test-token"
    export TELEGRAM_CHAT_ID="test-chat"
    export CALLS TG_LOG
    : > "$CALLS"
    # PATH 不含 sbin: 测试机真实的 /usr/sbin/logrotate 不得被 command -v 命中
    export PATH="${STUB_BIN}:/usr/bin:/bin"

    # ---- curl stub: 记录 TG 调用 ----
    cat > "${STUB_BIN}/curl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${TG_LOG:?}"
exit 0
EOF
    # ---- systemctl stub: 记录 argv; show 按 FDMAX 应答; restart 按 RESTART_RC ----
    cat > "${STUB_BIN}/systemctl" <<'EOF'
#!/bin/sh
printf 'systemctl %s\n' "$*" >> "${CALLS:?}"
case "$*" in
    "show systemd-journald -p FileDescriptorStoreMax") echo "FileDescriptorStoreMax=${FDMAX:-4224}" ;;
esac
exit "${RESTART_RC:-0}"
EOF
    cat > "${STUB_BIN}/journalctl" <<'EOF'
#!/bin/sh
printf 'journalctl %s\n' "$*" >> "${CALLS:?}"
# 模拟 vacuum: 清空 VACUUM_TARGET 指向的假 journal 文件 (测试里指向单个文件)
case "$*" in --vacuum-size=*) [ -n "${VACUUM_TARGET:-}" ] && : > "$VACUUM_TARGET" ;; esac
exit 0
EOF
    # ---- logrotate stub: --debug 恒通过 ----
    cat > "${STUB_BIN}/logrotate" <<'EOF'
#!/bin/sh
printf 'logrotate %s\n' "$*" >> "${CALLS:?}"
exit 0
EOF
    cat > "${STUB_BIN}/apt-get" <<'EOF'
#!/bin/sh
printf 'apt-get %s\n' "$*" >> "${CALLS:?}"
exit 0
EOF
    chmod +x "${STUB_BIN}"/*

    mkdir -p "${TEST_TMPDIR}/run/systemd/system" "${TEST_TMPDIR}/etc"
    export ETC="${TEST_TMPDIR}/etc"
    # ---- nginx stub: -t 受 NGINX_T_RC 控制, -s reload 受 NGINX_RELOAD_RC 控制 ----
    cat > "${STUB_BIN}/nginx" <<'EOF'
#!/bin/sh
printf 'nginx %s\n' "$*" >> "${CALLS:?}"
case "$1" in
    -t) exit "${NGINX_T_RC:-0}" ;;
    -s) [ "$2" = "reload" ] && exit "${NGINX_RELOAD_RC:-0}" ;;
esac
exit 0
EOF
    chmod +x "${STUB_BIN}/nginx"
    export JD_CONF="${TEST_TMPDIR}/etc/systemd/journald.conf.d/99-nodehub.conf"
    export LR_RULE="${TEST_TMPDIR}/etc/logrotate.d/00-nodehub"
    export LR_LEGACY="${TEST_TMPDIR}/etc/logrotate.d/nodehub"
    export LR_CRON="${TEST_TMPDIR}/etc/cron.d/nodehub-logrotate"
}

run_fn() { sh ${BATS_TRACE:-} "$WRAPPER" "${TEST_TMPDIR}/agent.lib.sh" "$@"; }
calls() { grep -c "^$1" "$CALLS" 2>/dev/null || true; }
tg_count() { [ -f "$TG_LOG" ] && grep -c -- "text=" "$TG_LOG" || echo 0; }

# EnsureNginxTuning 测试夹具: 模拟发行版 nginx.conf (worker_connections 768) + 面板 proxy.conf (两个 server 块, 无 access_log off)
make_nginx_tree() {
    mkdir -p "$ETC/nginx/conf.d"
    cat > "$ETC/nginx/nginx.conf" <<'EOF'
user www-data;
worker_processes auto;
pid /run/nginx.pid;
events {
	worker_connections 768;
}
http {
	access_log /var/log/nginx/access.log;
	include /etc/nginx/conf.d/*.conf;
}
EOF
    cat > "$ETC/nginx/conf.d/proxy.conf" <<'EOF'
server {
    listen 80;
    server_name .xxti.top;
    return 301 https://$host$request_uri;
}
server {
    listen 443 ssl;
    server_name .xxti.top;
    location / {
        proxy_pass http://127.0.0.1:10013;
    }
}
EOF
}

# ---------------------------------------------------------------- T1
@test "T1 journald drop-in 缺失: 写入 150M + 重启一次 + vacuum, info 不推 TG" {
    mkdir -p "${TEST_TMPDIR}/var/log/journal"
    unset LOG_CLEAN_JOURNAL_MB JOURNALD_MAX_USE_MB
    run_fn EnsureJournaldCap
    [ "$status" -eq 0 ]
    [ -f "$JD_CONF" ]
    grep -qx "SystemMaxUse=150M" "$JD_CONF"
    grep -q "^\[Journal\]" "$JD_CONF"
    [ "$(calls 'systemctl restart systemd-journald')" -eq 1 ]
    [ "$(calls 'journalctl --vacuum-size=150M')" -eq 1 ]
    grep -q "\[info\].*journald 上限已配置.*已重启 journald 生效" "$HOME/nodeLogs"
    [ "$(tg_count)" -eq 0 ]
    [ "$(cat "$HOME/nodeAgent.journald.state")" = "ok" ]
}

# ---------------------------------------------------------------- T2
@test "T2 幂等: drop-in 已一致时零动作" {
    mkdir -p "${TEST_TMPDIR}/var/log/journal"
    unset LOG_CLEAN_JOURNAL_MB JOURNALD_MAX_USE_MB
    run_fn EnsureJournaldCap
    run_fn EnsureJournaldCap
    [ "$(calls 'systemctl restart systemd-journald')" -eq 1 ]
    [ "$(calls 'journalctl --vacuum-size=150M')" -eq 1 ]
    grep -q "\[debug\].*journald 上限 SystemMaxUse=150M 已就位" "$HOME/nodeLogs"
}

# ---------------------------------------------------------------- T3
@test "T3 无 fd store (FileDescriptorStoreMax=0): 不重启 journald, 仍 vacuum" {
    mkdir -p "${TEST_TMPDIR}/var/log/journal"
    export FDMAX=0
    run_fn EnsureJournaldCap
    [ -f "$JD_CONF" ]
    [ "$(calls 'systemctl restart systemd-journald')" -eq 0 ]
    [ "$(calls 'journalctl --vacuum-size=150M')" -eq 1 ]
    grep -q "未重启 journald" "$HOME/nodeLogs"
}

@test "T3b 无持久 journal: 落配置但不重启不 vacuum" {
    unset FDMAX
    run_fn EnsureJournaldCap
    [ -f "$JD_CONF" ]
    [ "$(calls 'systemctl restart systemd-journald')" -eq 0 ]
    [ "$(calls 'journalctl')" -eq 0 ]
}

# ---------------------------------------------------------------- T4
@test "T4 写入失败: warn 一次, 持续失败静默, 恢复 info" {
    mkdir -p "${TEST_TMPDIR}/var/log/journal"
    rmdir "$ETC" && : > "$ETC"            # /etc 变成普通文件 → mkdir -p 失败 (root 下 chmod 挡不住)
    run_fn EnsureJournaldCap
    [ "$status" -eq 0 ]
    [ ! -f "$JD_CONF" ]
    [ "$(tg_count)" -eq 1 ]
    grep -q "\[warn\].*journald 上限配置写入失败" "$HOME/nodeLogs"
    run_fn EnsureJournaldCap
    [ "$(tg_count)" -eq 1 ]
    grep -q "\[debug\].*持续写入失败" "$HOME/nodeLogs"

    rm -f "$ETC" && mkdir -p "$ETC"        # 恢复 → info 留痕
    run_fn EnsureJournaldCap
    [ "$(tg_count)" -eq 1 ]
    grep -q "\[info\].*journald 上限已配置" "$HOME/nodeLogs"
    [ "$(cat "$HOME/nodeAgent.journald.state")" = "ok" ]
}

# ---------------------------------------------------------------- T5
@test "T5 LOG_CLEAN_JOURNAL_MB=0: 完全跳过" {
    mkdir -p "${TEST_TMPDIR}/var/log/journal"
    export LOG_CLEAN_JOURNAL_MB=0
    run_fn EnsureJournaldCap
    [ ! -f "$JD_CONF" ]
    [ "$(calls 'systemctl')" -eq 0 ]
}

# ---------------------------------------------------------------- T6
@test "T6 上限 ≥ 阈值时强制回落为阈值 × 3/4" {
    export LOG_CLEAN_JOURNAL_MB=400 JOURNALD_MAX_USE_MB=500
    run_fn EnsureJournaldCap
    grep -qx "SystemMaxUse=300M" "$JD_CONF"
    export JOURNALD_MAX_USE_MB=100
    run_fn EnsureJournaldCap
    grep -qx "SystemMaxUse=100M" "$JD_CONF"
    [ "$(calls 'systemctl restart systemd-journald')" -eq 0 ]   # 无持久 journal 不重启
}

# ---------------------------------------------------------------- T7
@test "T7 logrotate 规则: 00- 前缀最先加载接管发行版 nginx 规则 (不让位) + 旧文件迁移 + cron.d 幂等" {
    mkdir -p "$ETC/cron.d"
    unset LOG_CLEAN_JOURNAL_MB

    # 发行版 nginx 规则 (daily 无 maxsize) 与旧版 nodehub 规则 (字母序在 nginx 后, 曾让位) 同时存在
    mkdir -p "$ETC/logrotate.d"
    printf '/var/log/nginx/*.log {\n daily\n}\n' > "$ETC/logrotate.d/nginx"
    printf '/var/log/xray/*.log %s/nodeLogs {\n daily\n maxsize 100M\n}\n' "$HOME" > "$LR_LEGACY"

    run_fn EnsureLogrotate
    [ "$status" -eq 0 ]
    # 00-nodehub 仍全量接管 nginx + xray (不再让位 → 每小时 maxsize 对 nginx 生效)
    head -1 "$LR_RULE" | grep -q "^/var/log/nginx/\*.log /var/log/xray/\*.log .*nodeLogs {$"
    grep -q "^    maxsize 100M$" "$LR_RULE"
    [ ! -f "$LR_LEGACY" ]                     # 旧规则文件迁移清理
    grep -qx "17 \* \* \* \* root .*logrotate .*logrotate.conf >/dev/null 2>&1" "$LR_CRON"
    grep -q "已部署/修复: 规则+调度" "$HOME/nodeLogs"
    [ "$(calls 'apt-get')" -eq 0 ]        # 巡检模式不装包
    [ "$(tg_count)" -eq 0 ]

    # 再跑一次: 内容一致零变更 (仅 debug 留痕)
    before=$(grep -c "已部署/修复" "$HOME/nodeLogs")
    run_fn EnsureLogrotate
    [ "$(grep -c "已部署/修复" "$HOME/nodeLogs")" -eq "$before" ]
    grep -q "\[debug\].*logrotate 规则与每小时调度已就位" "$HOME/nodeLogs"
    [ "$(cat "$HOME/nodeAgent.logrotate.state")" = "ok" ]
}

# ---------------------------------------------------------------- T8
@test "T8 logrotate 未安装: 巡检模式不装 (返回 1); 参数 1 才 apt-get" {
    rm -f "${STUB_BIN}/logrotate"
    run sh "$WRAPPER" "${TEST_TMPDIR}/agent.lib.sh" EnsureLogrotate
    [ "$status" -eq 1 ]
    [ "$(calls 'apt-get')" -eq 0 ]
    [ "$(tg_count)" -eq 0 ]
    run sh "$WRAPPER" "${TEST_TMPDIR}/agent.lib.sh" EnsureLogrotate 1
    [ "$status" -eq 1 ]                      # 桩不产生二进制 → 安装后仍缺失 → fail
    [ "$(calls 'apt-get install -y logrotate')" -eq 1 ]
    [ "$(cat "$HOME/nodeAgent.logrotate.state")" = "fail" ]
}

# ---------------------------------------------------------------- T9
@test "T9 CleanLogs 文案按触发源分流" {
    mkdir -p "$ETC/cron.d"
    unset LOG_CLEAN_JOURNAL_MB
    export LOG_CLEAN_MAX_MB=0 LOG_CLEAN_PATHS="${TEST_TMPDIR}/none-*.log"
    mkdir -p "${TEST_TMPDIR}/var/log/journal"
    head -c 2097152 /dev/zero > "${TEST_TMPDIR}/var/log/journal/system.journal"
    export LOG_CLEAN_JOURNAL_MB=1 VACUUM_TARGET="${TEST_TMPDIR}/var/log/journal/system.journal"

    run_fn CleanLogs
    [ "$status" -eq 0 ]
    [ "$(tg_count)" -eq 1 ]
    cat "$TG_LOG" | grep -q "journald 超限\|journald 超 1MB"
    cat "$TG_LOG" | grep -q "· journald 越线 — 正常由 nodeAgent EnsureJournaldCap"
    cat "$TG_LOG" | grep -q "systemd-analyze cat-config systemd/journald.conf"
    cat "$TG_LOG" | grep -v "· 文件越线"
    cat "$TG_LOG" | grep -v "apt-get install -y logrotate;$"   # 旧静态建议不再出现

    # 文件越线 → 源头减量建议, 且就地调用 EnsureLogrotate 1
    export LOG_CLEAN_MAX_MB=1 LOG_CLEAN_PATHS="${TEST_TMPDIR}/big.log" LOG_CLEAN_JOURNAL_MB=0
    head -c 2097152 /dev/zero > "${TEST_TMPDIR}/big.log"
    : > "$TG_LOG"
    run_fn CleanLogs
    [ "$(tg_count)" -eq 1 ]
    cat "$TG_LOG" | grep -q "· 文件越线 — 正常由 EnsureLogrotate"
    cat "$TG_LOG" | grep -q "access_log off 源头减量"
    cat "$TG_LOG" | grep -q "logrotate 规则/每小时调度缺失或失效, 已自动部署修复"
    [ ! -s "${TEST_TMPDIR}/big.log" ]
    [ -f "$LR_RULE" ] && [ -f "$LR_CRON" ]
}

# ------------------------------------------- EnsureNginxTuning (源头减量自愈)
# ---------------------------------------------------------------- T10
@test "T10 源头减量: proxy.conf 插 access_log off + worker_connections 768→10240 + 补 rlimit + reload" {
    make_nginx_tree
    unset NGINX_ACCESS_LOG_OFF NGINX_WORKER_CONNECTIONS
    run_fn EnsureNginxTuning
    [ "$status" -eq 0 ]
    [ "$(grep -c 'access_log off;' "$ETC/nginx/conf.d/proxy.conf")" -eq 2 ]   # 每个 server 块一行
    grep -q "worker_connections 10240;" "$ETC/nginx/nginx.conf"
    grep -q "worker_rlimit_nofile 20480;" "$ETC/nginx/nginx.conf"
    [ -f "$ETC/nginx/conf.d/proxy.conf.nodehub-bak" ]
    [ -f "$ETC/nginx/nginx.conf.nodehub-bak" ]
    [ "$(calls 'nginx -t')" -eq 1 ]
    [ "$(calls 'nginx -s reload')" -eq 1 ]
    grep -q "\[info\].*nginx 源头减量已应用.*已 reload 生效" "$HOME/nodeLogs"
    [ "$(tg_count)" -eq 0 ]                                    # info 不推 TG
    [ "$(cat "$HOME/nodeAgent.nginx.state")" = "ok" ]
}

# ---------------------------------------------------------------- T11
@test "T11 源头减量幂等: 已就位时零动作" {
    make_nginx_tree
    unset NGINX_ACCESS_LOG_OFF NGINX_WORKER_CONNECTIONS
    run_fn EnsureNginxTuning
    run_fn EnsureNginxTuning
    [ "$(calls 'nginx -t')" -eq 1 ]
    [ "$(calls 'nginx -s reload')" -eq 1 ]
    grep -q "\[debug\].*nginx access_log off / worker_connections 已就位" "$HOME/nodeLogs"
}

# ---------------------------------------------------------------- T12
@test "T12 nginx -t 失败: 整体回滚 + warn 一次 + 持续静默 + 恢复 info" {
    make_nginx_tree
    export NGINX_T_RC=1
    run_fn EnsureNginxTuning
    [ "$(grep -c 'access_log off;' "$ETC/nginx/conf.d/proxy.conf")" -eq 0 ]   # 回滚
    grep -q "worker_connections 768;" "$ETC/nginx/nginx.conf"
    [ "$(calls 'nginx -s reload')" -eq 0 ]                                    # 校验失败不 reload
    [ "$(tg_count)" -eq 1 ]
    grep -q "\[warn\].*nginx 源头减量写入失败" "$HOME/nodeLogs"
    [ "$(cat "$HOME/nodeAgent.nginx.state")" = "fail" ]

    run_fn EnsureNginxTuning
    [ "$(tg_count)" -eq 1 ]
    grep -q "\[debug\].*持续写入失败" "$HOME/nodeLogs"

    unset NGINX_T_RC
    run_fn EnsureNginxTuning
    [ "$(tg_count)" -eq 1 ]
    grep -q "\[info\].*nginx 源头减量已应用" "$HOME/nodeLogs"
    [ "$(cat "$HOME/nodeAgent.nginx.state")" = "ok" ]
}

# ---------------------------------------------------------------- T13
@test "T13 关闭开关 / 无配置文件 / 未装 nginx → 跳过" {
    make_nginx_tree
    export NGINX_ACCESS_LOG_OFF=0 NGINX_WORKER_CONNECTIONS=0
    run_fn EnsureNginxTuning
    [ "$(calls 'nginx')" -eq 0 ]                               # 无修改不校验不 reload
    grep -q "worker_connections 768;" "$ETC/nginx/nginx.conf"
    [ ! -f "$ETC/nginx/conf.d/proxy.conf.nodehub-bak" ]

    # 未装 nginx → 静默跳过 (state ok)
    rm "${STUB_BIN}/nginx"
    rm -rf "$ETC/nginx"
    run_fn EnsureNginxTuning
    grep -q "\[debug\].*未安装 nginx" "$HOME/nodeLogs"
    [ "$(cat "$HOME/nodeAgent.nginx.state")" = "ok" ]
}

# ---------------------------------------------------------------- T14
@test "T14 worker_connections 已达标: 只补 access_log off, 不动 nginx.conf" {
    make_nginx_tree
    sed -i 's/worker_connections 768;/worker_connections 20480;/' "$ETC/nginx/nginx.conf"
    unset NGINX_ACCESS_LOG_OFF NGINX_WORKER_CONNECTIONS
    run_fn EnsureNginxTuning
    grep -q "worker_connections 20480;" "$ETC/nginx/nginx.conf"
    [ ! -f "$ETC/nginx/nginx.conf.nodehub-bak" ]              # 未动 nginx.conf 无备份
    [ "$(grep -c 'access_log off;' "$ETC/nginx/conf.d/proxy.conf")" -eq 2 ]
    [ "$(calls 'nginx -s reload')" -eq 1 ]
}
