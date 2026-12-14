#!/bin/sh
# ============================================================
# nodeAgent.sh — V2 瘦节点状态上报脚本
# 职责: 采集网卡原始 rx/tx 字节数 + 服务器运行时间 + vnstat 7日流量历史，上报至面板;
#       每周期 (小时) 后台异步检测 node_port 大陆 tcping 是否被墙 (借 tcpingCheck.py 模块,
#       tcp.ping.pe 三网+厂商+海外对照, 交叉验证区分端口级/IP级封锁 — 不阻断主流程),
#       跑完自动上报 ServerStatus (POST /api/v1/status/tcping, 节点被墙判定主数据源);
#       被墙处置 (换端口重装等) 由远程面板基于推送数据统一下发, 节点端不自愈换端口 (must),
#       Telegram 通知仅在【被墙状态迁移】时发送一次 (详见 TcpingPortCheck);
#       CDN 模式节点 (~/node.json v2_name 含 cdn, 如 xhttp-cdn / xhttp-cdn-hy2) 不发被墙通知
#       (套 CDN 即已知 IP 被墙, IP 被墙则端口必被墙), 反之检测到大陆恢复可达时发一次解封通知
#       (提示可换回直连, 与监控侧 "非CDN在线节点才判被墙 / CDN 只判解封" 口径对齐);
#       vnstat 运行状态巡检 — 服务未运行/数据停更时按状态迁移发一次 Telegram 告警
#       (2026-07-09 事故: vnstat.service 静默停摆 83 天无人知晓, 面板历史只见 "-");
#       日志自动清理 (CleanLogs) — 每轮上报前巡检 nginx/xray/自身日志与 journald
#       体积, 超阈值自动截断 + Telegram 提醒 (2026-10-29 事故: 未装 logrotate,
#       nginx access.log 9 天刷 5.1G 写满 9.7G 根盘致服务异常)
#       磁盘水位巡检 (CheckDiskUsage) — 根分区使用率超阈值 (DISK_CLEAN_USAGE_PCT,
#       默认 85%) 时对 /var/log 全目录大文件 (> DISK_CLEAN_LOG_MAX_MB, 默认 100MB)
#       紧急截断 + journald/apt 缓存收缩 + Telegram 告警 (2026-10-29 事故:
#       198.12.124.74 ss-server fd 泄漏错误死循环, syslog/daemon.log 各 11G
#       写满 30G 根盘; CleanLogs 白名单未覆盖 rsyslog 家族, 本巡检按水位兜底)
#       日志策略自愈 (EnsureJournaldCap / EnsureLogrotate / EnsureNginxTuning) — 每轮上报前幂等巡检:
#       journald SystemMaxUse 钉在巡检阈值之下 (默认 150M < 200M); logrotate 规则用 00- 前缀最先
#       加载接管 nginx/xray (发行版自带规则 daily 无 maxsize 且先加载, 让位去重则每小时调度失效);
#       nginx 代理站点 access_log off 源头减量 + worker_connections 上调 (防 [alert] 洪水刷爆 error.log);
#       根治 2026-11-30 多节点「journald 超 200MB」反复告警 (journald 默认上限 = 根盘 10%,
#       vacuum 后继续增长必然再次越线), CleanLogs 退化为纯安全网
# 约束: 严禁在节点端进行流量计算、单位换算或清零操作
# ============================================================

set -eu

# ============================================================
# 脚本身份 (供 Telegram 通知标注来源: 脚本路径)
# ============================================================
_SCRIPT_PATH="$0"
_SCRIPT_NAME="${0##*/}"

# ============================================================
# Telegram 通知 — 收敛到 log() 内统一触发
#   * 默认仅 error 等级推送; 通过 .env 设置 TG_NOTIFY_LEVEL 调整
#     可选: debug / info / warn / error (阈值越低越宽松)
#   * 节流: _TG_THROTTLE_SEC 内只推送一次 (防 cron 高频刷屏), 设 0 关闭
#   * 兼容旧版 .env: 未配置 TELEGRAM_BOT_TOKEN / TG_BOT_TOKEN 则静默跳过
#   * 变量优先级: TELEGRAM_BOT_TOKEN > TG_BOT_TOKEN (chat 同理)
#   * 论坛群 (开启话题/topic 的 supergroup) 支持 TG_MESSAGE_THREAD_ID 路由到
#     指定话题; 未配置 (缺失) 时默认 13; 显式置空 (TG_MESSAGE_THREAD_ID=) 才不传
#     该参数 (消息落 General/默认话题), 兼容普通群
# ============================================================
TG_NOTIFY_LEVEL="${TG_NOTIFY_LEVEL:-warn}"
_TG_THROTTLE_SEC="${TG_NOTIFY_THROTTLE:-1800}"   # 默认 30 分钟

# 日志等级 → 数值 (便于阈值比较)
_LogLevelNum() {
    case "$1" in
        error) echo 4 ;;
        warn)  echo 3 ;;
        info)  echo 2 ;;
        debug) echo 1 ;;
        *)     echo 0 ;;
    esac
}

# 解析节点 IP (供 Telegram 通知标注来源), 不发起网络请求
_TgNodeIp() {
    for _cand in "${node_ip:-}" "${_ip:-}" "${NODE_IP:-}"; do
        [ -n "$_cand" ] && { echo "$_cand"; return 0; }
    done
    _cand=$(hostname -I 2>/dev/null | awk '{print $1}')
    [ -z "$_cand" ] && _cand=$(hostname 2>/dev/null || true)
    [ -z "$_cand" ] && _cand="未知"
    echo "$_cand"
}

# ============================================================
# 日志系统 — 等级 >= TG_NOTIFY_LEVEL (默认 error) 时自动推送 Telegram
# ============================================================
log() {
    _level="$1"
    shift
    _message="$*"
    _timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    _color_code="" _emoji=""

    case "$_level" in
        error) _color_code="\033[31m"; _emoji="❌" ;;
        warn)  _color_code="\033[33m"; _emoji="⚠️" ;;
        info)  _color_code="\033[32m"; _emoji="ℹ️" ;;
        debug) _color_code="\033[36m"; _emoji="🐛" ;;
        *)     _color_code="\033[0m";  _emoji="📝" ;;
    esac

    _log_message="${_timestamp} [${_level}] ${_emoji} ${_message}"
    printf '%b%s%b\n' "$_color_code" "$_log_message" "\033[0m" >&2
    echo "$_log_message" >> ~/nodeLogs 2>/dev/null || true

    # 收敛入口: 等级达标 → 推送 (含 IP / 脚本路径 / 节点ID / 消息)
    if [ "$(_LogLevelNum "$_level")" -ge "$(_LogLevelNum "${TG_NOTIFY_LEVEL:-error}")" ]; then
        NotifyTG "${_level}" "🚨 [NodeHub] ${_SCRIPT_NAME}
节点ID: ${node_id:-${NODE_ID:-N/A}}
IP: $(_TgNodeIp)
脚本: ${_SCRIPT_PATH}
等级: ${_level}
时间: ${_timestamp}
消息: ${_message}"
    fi
}

# NotifyTG — 实际推送 (含节流, 由 log() 在等级达标时调用)
# 用法: NotifyTG <level> <message>   (level 用于按等级独立节流, 避免 warn 刷屏吞掉后续 error)
NotifyTG() {
    _tg_level="$1"
    _tg_text="$2"
    _tg_token="${TELEGRAM_BOT_TOKEN:-${TG_BOT_TOKEN:-}}"
    _tg_chat="${TELEGRAM_CHAT_ID:-${TG_CHAT_ID:-}}"
    _tg_thread="${TG_MESSAGE_THREAD_ID-13}"   # 论坛群话题 ID: 缺失→默认 13; 显式置空→不传 (兼容普通群)
    # 兼容旧版 .env: 未配置则静默跳过, 不影响主流程
    { [ -z "$_tg_token" ] || [ -z "$_tg_chat" ]; } && return 0

    # 节流: 按等级独立标记文件, 避免 warn 刷屏吞掉同窗口内的 error
    if [ "${_TG_THROTTLE_SEC:-0}" -gt 0 ] 2>/dev/null; then
        _tg_marker="${TMPDIR:-/tmp}/${_SCRIPT_NAME}.tg.${_tg_level}.throttle"
        _now=$(date +%s)
        _last=$(cat "$_tg_marker" 2>/dev/null || echo 0)
        [ $((_now - _last)) -lt "${_TG_THROTTLE_SEC}" ] && return 0
        echo "$_now" > "$_tg_marker" 2>/dev/null || true
    fi

    # 组装 curl 参数 (set -- 重建位置参数, 便于按条件追加 message_thread_id;
    # 函数内位置参数已先行存入 _tg_* 变量, 覆盖安全)
    set -- --data-urlencode "chat_id=${_tg_chat}" \
           --data-urlencode "text=${_tg_text}"
    [ -n "$_tg_thread" ] && set -- "$@" --data-urlencode "message_thread_id=${_tg_thread}"

    curl -sS --connect-timeout 5 --max-time 15 \
        "$@" \
        "https://api.telegram.org/bot${_tg_token}/sendMessage" >/dev/null 2>&1 || true
}

# ============================================================
# ERR Trap — set -e 未捕获失败时统一走 log error → NotifyTG
# 注意: Main() 正常完成时会 trap - EXIT 清除, 故仅在异常时触发
# ============================================================
OnError() {
    _exit_code=$?
    # 节流会自动去重: 若先前 log error 已推送过, 此处 NotifyTG 在窗口内被跳过
    log error "nodeAgent 异常退出 — 退出码=${_exit_code} (set -e 触发, 未捕获的错误)"
    exit "$_exit_code"
}
trap OnError EXIT

# ============================================================
# 读取流量采样结果 ~/nodeMonitor.json
# 取 max_mbps 作为节点带宽峰值上报; 缺失/解析失败时回退为 0, 不阻断上报
# (jq 为 proxyInstall 基线依赖; 字段缺失时 // 0 兴默认值)
# ============================================================
LoadNodeMonitor() {
    _nm=~/nodeMonitor.json
    monitor_max_mbps="${monitor_max_mbps:-0}"

    [ -f "$_nm" ] && command -v jq >/dev/null 2>&1 || return 0

    monitor_max_mbps=$(jq -r '.max_mbps // 0' "$_nm" 2>/dev/null) || monitor_max_mbps=0
    [ -z "$monitor_max_mbps" ] && monitor_max_mbps=0

    log debug "已加载 nodeMonitor.json — max_mbps=${monitor_max_mbps}"
}

# ============================================================
# 环境加载
# ============================================================
LoadEnv() {
    # ~/.env — 用户手工只读配置
    if [ -f ~/.env ]; then
        # shellcheck disable=SC1090
        . ~/.env || { log error "加载 ~/.env 失败"; return 1; }
    else
        log error "~/.env 不存在"
        return 1
    fi

    # ~/node.env — API 分配的可变配置 (注意: monitor_* 已迁移至 ~/nodeMonitor.json, 见 nodeMonitor.sh)
    if [ -f ~/node.env ]; then
        # shellcheck disable=SC1090
        . ~/node.env || { log error "加载 ~/node.env 失败"; return 1; }
    fi

    # ~/nodeMonitor.json — 流量采样结果 (取 max_mbps 作为带宽峰值上报)
    LoadNodeMonitor

    # 必需字段
    _missing=""
    [ -z "${API_TOKEN:-}" ] && _missing="${_missing}  API_TOKEN       — 面板 API 认证 Token\n"
    [ -z "${API_URL:-}" ]   && _missing="${_missing}  API_URL         — 面板 API 地址\n"
    [ -z "${node_id:-}" ]   && _missing="${_missing}  node_id         — 节点 ID (由 proxyInstall.sh 自动分配)\n"
    if [ -n "$_missing" ]; then
        log error "以下必需环境变量未设置:"
        printf "%b" "$_missing" | while IFS= read -r _line; do log error "$_line"; done
        log error "请在 ~/.env 中配置 API_TOKEN / API_URL"
        log error "node_id 由 proxyInstall.sh 自动写入 ~/node.env"
        return 1
    fi

    # URL 标准化
    case "$API_URL" in
        http*) ;;
        *) API_URL="https://${API_URL}" ;;
    esac

    # API_URL 传输安全 (2026-09-28 复审 fix, 与下方 NODEHUB_URL 同口径):
    #   显式 http:// 时 SubmitStatus 每小时把 token=API_TOKEN 放进 POST body 明文
    #   外发 (链路可窃听/可冒充节点上报) — 尊重运维选择不阻断上报, 但必须 warn
    #   (→ TG) 让人知道; 标记文件去重, 改回 https:// 后自动解除, 防每小时刷屏
    _api_marker=~/nodeAgent.apiurl-warned
    case "$API_URL" in
        https://*)
            rm -f "$_api_marker" 2>/dev/null || true
            ;;
        http://*)
            if [ ! -f "$_api_marker" ]; then
                : > "$_api_marker" 2>/dev/null || true
                log warn "API_URL 非 https:// (${API_URL}) — SubmitStatus 每小时将把 API_TOKEN 明文外发 (可被链路窃听/冒充节点上报); 请人工改为 https:// 开头 (修复后告警自动解除, 期间不重复发)"
            fi
            ;;
    esac

    # NODEHUB_URL 传输安全 (must: 资源/CA 分发链路禁止静默走明文 HTTP — 2026-09-20 复审 fix):
    #   本脚本经 NODEHUB_URL 下载自更新/tcpingCheck.py/监控 CA 等资源, curl/wget
    #   对无 scheme 的 URL 一律按 http:// 处理 — CA 信任锚走明文被链路替换后,
    #   推送 TLS 验证形同虚设, MONITOR_KEY (全权) 可被截获.
    #   无 scheme → 自动补全 https:// (与 manage.py / unlockCheck.sh / proxyInstall.sh
    #   同口径); 显式 http:// → 尊重运维选择仅告警. 非 https 一律 log warn (→ TG),
    #   标记文件去重 (修复后自动解除, 再次失配可重新告警; 防每小时刷屏)
    _hub_marker=~/nodeAgent.huburl-warned
    if [ -n "${NODEHUB_URL:-}" ]; then
        case "$NODEHUB_URL" in
            https://*)
                rm -f "$_hub_marker" 2>/dev/null || true
                ;;
            *)
                _hub_orig="${NODEHUB_URL}"
                case "$NODEHUB_URL" in
                    http*) ;;
                    *) NODEHUB_URL="https://${NODEHUB_URL}" ;;
                esac
                if [ ! -f "$_hub_marker" ]; then
                    : > "$_hub_marker" 2>/dev/null || true
                    log warn "NODEHUB_URL 非 https:// (原值: ${_hub_orig}) — 脚本/探测模块/监控 CA 等资源下载将走明文 HTTP, 可被链路篡改替换 (CA 信任锚被换会危及 MONITOR_KEY 推送安全); 无 scheme 已自动补全为 ${NODEHUB_URL}, 显式 http:// 请人工改为 https:// 开头 (修复后告警自动解除, 期间不重复发)"
                fi
                ;;
        esac
    fi

    # 默认网卡
    net_card="${net_card:-eth0}"
}

# ============================================================
# 数据采集 — 原始值，不做任何运算
# ============================================================
CollectRawTraffic() {
    rx_file="/sys/class/net/${net_card}/statistics/rx_bytes"
    tx_file="/sys/class/net/${net_card}/statistics/tx_bytes"

    if [ ! -f "$rx_file" ]; then
        log error "网卡 ${net_card} 的 rx_bytes 文件不存在: ${rx_file}"
        return 1
    fi
    if [ ! -f "$tx_file" ]; then
        log error "网卡 ${net_card} 的 tx_bytes 文件不存在: ${tx_file}"
        return 1
    fi

    # 读取原始字节数 — 直接读取，不做任何换算
    RAW_RX=$(cat "$rx_file")
    RAW_TX=$(cat "$tx_file")

    # 读取服务器运行时间（秒）— 取 /proc/uptime 第一列的整数部分
    SERVER_UPTIME=$(awk '{print int($1)}' /proc/uptime)

    log debug "采集完成 — raw_rx=${RAW_RX} raw_tx=${RAW_TX} uptime=${SERVER_UPTIME}"
}

# ============================================================
# vnstat 运行状态巡检 — 未运行/数据停更时按状态迁移告警一次
# 背景: 2026-07-09 事故 — vnstat.service 因数据库属主被改为 root, vnstat 用户
#       写库失败退出 (默认每 5 分钟保存一次), systemd 重试达限后永久 failed,
#       静默停摆 83 天才被发现; 面板 7 日历史只显示 "-", 无任何主动告警。
# 检测 (两层, 任一命中即判异常):
#   1) 服务/进程层: 有 systemctl → is-active vnstat ≠ active;
#      无 systemctl (容器等) → pgrep 不到 vnstatd 进程
#   2) 数据新鲜度层: 服务在跑但 vnstat 自报 updated 时间 > 15 分钟
#      (3 个保存周期) 未推进 → 疑似写库失败 (即上述事故的故障形态);
#      vnstat 2.x 的 updated 是本地日期时间结构 (非 epoch, 实测 2.6:
#      date:{year,month,day} + time:{hour,minute}), 拼回 "Y-M-D H:M" 交
#      GNU date -d 按系统时区转 epoch (与 vnstat 写入同时区, 无偏差);
#      解析不出 (vnstat 1.x / jq 缺失 / date 不支持 -d) → 静默跳过本层
# 告警语义 (对齐 tcping 被墙通知: 仅状态迁移时发, 不刷屏):
#   * ok → down : log warn (默认阈值 warn 即推送 Telegram, 附处置命令)
#   * down → ok : log info (本地 ~/nodeLogs 留痕; 需 TG_NOTIFY_LEVEL=info 才推送)
#   * 持续 down : 静默去重 — 状态文件 ~/nodeAgent.vnstat.state 记忆, 逐小时不重复告警
# 约束: 只告警不自愈 (处置由人工确认, 与 "被墙不自愈换端口" 同口径, 避免错误属主
#       下反复拉起刷日志); vnstat 未安装 → 静默跳过 (非基线依赖); 恒 return 0 不阻断上报
# ============================================================
CheckVnstatHealth() {
    # vnstat 未安装 → 静默跳过 (与 CollectVnstatTraffic 同口径)
    command -v vnstat >/dev/null 2>&1 || return 0

    _vh_state_f=~/nodeAgent.vnstat.state
    _vh_prev=$(cat "$_vh_state_f" 2>/dev/null || true)
    _vh_reason=""

    # 1) 服务/进程层
    if command -v systemctl >/dev/null 2>&1; then
        _vh_active=$(systemctl is-active vnstat 2>/dev/null || true)
        [ "$_vh_active" = "active" ] \
            || _vh_reason="vnstat 服务未运行 (systemctl is-active vnstat → ${_vh_active:-unknown})"
    else
        pgrep -x vnstatd >/dev/null 2>&1 \
            || _vh_reason="vnstat 服务未运行 (无 systemctl 环境, pgrep vnstatd 未命中)"
    fi

    # 2) 数据新鲜度层 — 仅服务层通过时评估; 取 vnstat 自报 updated (与 dbdir 配置无关)
    if [ -z "$_vh_reason" ]; then
        _vh_upd_txt=$(vnstat --json d 2>/dev/null | jq -r '
            .interfaces[0].updated
            | "\(.date.year)-\(.date.month)-\(.date.day) \(.time.hour):\(.time.minute)"' 2>/dev/null || true)
        _vh_upd=$(date -d "${_vh_upd_txt}:00" +%s 2>/dev/null || true)
        if [ -n "$_vh_upd" ]; then
            _vh_age=$(( $(date +%s) - _vh_upd ))
            [ "$_vh_age" -gt 900 ] \
                && _vh_reason="vnstat 数据已 $((_vh_age / 60)) 分钟未更新 (服务在跑, 疑似写库失败)"
        fi
    fi

    if [ -n "$_vh_reason" ]; then
        printf 'down\n' > "$_vh_state_f" 2>/dev/null || true
        # 仅 ok→down (或首次发现) 告警; 持续 down 静默 (debug 留痕)
        if [ "$_vh_prev" != "down" ]; then
            log warn "vnstat 未在运行 — ${_vh_reason}
处置: systemctl reset-failed vnstat && systemctl start vnstat
      若启动后反复失败, 检查 /var/lib/vnstat 及 vnstat.db 属主 (应为 vnstat:vnstat,
      2026-07-09 事故根因即属主被改为 root 致写库失败)"
        else
            log debug "vnstat 持续异常 (已告警过, 静默): ${_vh_reason}"
        fi
        return 0
    fi

    printf 'ok\n' > "$_vh_state_f" 2>/dev/null || true
    # down → ok 恢复留痕 (info 不推 TG, 防恢复/抖动刷屏; 管理员可调 TG_NOTIFY_LEVEL)
    [ "$_vh_prev" = "down" ] && log info "vnstat 已恢复运行, 流量统计继续采集"
    return 0
}

# ============================================================
# 日志策略自愈 (EnsureJournaldCap + EnsureLogrotate) — 「日志自动清理」反复告警根治
# 方案: plans/log-clean-root-fix.md
# 背景 (2026-11-30 多节点): CleanLogs 反复推送「journald 超 200MB 阈值, 已兜底截断 (209MB→128MB)」。
#   根因: journald 自身默认上限 SystemMaxUse = 根盘 10% (封顶 4G), 远高于本脚本 200MB 巡检阈值;
#   vacuum 不改变 journald 上限 → 继续增长再次越线 → 再 vacuum 再告警 (阈值与上限不一致 = 死循环)。
#   同告警的文件分支另有两处失效: 发行版每日只跑一次 logrotate (maxsize 100M 日内不生效);
#   apt nginx 自带 /etc/logrotate.d/nginx 按字母序先加载, nodehub 规则里的 nginx 路径被判 duplicate
#   跳过 (logrotate 3.21 实测, 退出码 1)。
# 设计:
#   * 每轮上报前幂等巡检 (成本 = 读两个小文件), 内容一致零动作; 不一致才写 (临时文件 + mv 原子落盘)
#   * 自愈在前 (Main: EnsureJournaldCap → EnsureLogrotate → CleanLogs), CleanLogs 阈值/截断逻辑
#     不变, 退化为纯安全网 (理论上不再触发); 告警文案按触发源动态生成
#   * 失败去重: 状态文件 ~/nodeAgent.{journald,logrotate}.state (ok/fail), 仅 ok→fail 迁移 warn 一次,
#     持续失败 debug 静默, 恢复 info (与 CheckVnstatHealth 同口径)
# 约束: 恒 return 0 (EnsureLogrotate 失败返回 1 供调用方拼文案, 自身不阻断); 非 systemd / 无 journalctl
#       / 只读 /etc 均静默降级, 期间 CleanLogs 继续兜底
# ============================================================

# EnsureJournaldCap — journald 持久日志体积上限自愈
#   * drop-in /etc/systemd/journald.conf.d/99-nodehub.conf, 唯一指令 SystemMaxUse=<cap>M
#     (/etc 下 admin 优先; 99- 排最后覆盖其他 drop-in; SystemMaxFileSize 不写, 默认取上限 1/8 ≈ 19M)
#   * cap = JOURNALD_MAX_USE_MB (可选) 否则 LOG_CLEAN_JOURNAL_MB × 3/4 (默认 150M), 且强制 < 阈值 —
#     两数绑定派生, 改阈值不会再失配; LOG_CLEAN_JOURNAL_MB=0 (关闭巡检) 则不接管
#   * 生效: systemctl restart systemd-journald — man systemd-journald.service: 服务 stdout/stderr 流
#     fd 存于 PID 1 fd store, restart 不中断 (stop/start 才会断); 运行时门禁 FileDescriptorStoreMax>0,
#     否则不重启 (配置待下次开机生效, 期间仍靠 vacuum 兜底)
#   * 仅持久 journal (/var/log/journal 存在) 才重启 + 主动 vacuum 到 cap: journald 只在轮转时按上限
#     回收归档, 不主动收缩则本轮 CleanLogs 仍按旧体积越线告警
EnsureJournaldCap() {
    _jc_trip_mb="${LOG_CLEAN_JOURNAL_MB:-200}"
    case "$_jc_trip_mb" in ''|*[!0-9]*) _jc_trip_mb=200 ;; esac
    [ "$_jc_trip_mb" -gt 0 ] || return 0
    _jc_cap_mb="${JOURNALD_MAX_USE_MB:-$((_jc_trip_mb * 3 / 4))}"
    case "$_jc_cap_mb" in ''|*[!0-9]*) _jc_cap_mb=$((_jc_trip_mb * 3 / 4)) ;; esac
    [ "$_jc_cap_mb" -lt "$_jc_trip_mb" ] || _jc_cap_mb=$((_jc_trip_mb * 3 / 4))
    command -v systemctl >/dev/null 2>&1 || return 0
    [ -d /run/systemd/system ] || return 0

    _jc_conf=/etc/systemd/journald.conf.d/99-nodehub.conf
    _jc_want="# NodeHub nodeAgent.sh:EnsureJournaldCap 维护 (幂等覆写, 勿手改; 调整用 .env JOURNALD_MAX_USE_MB)
# journald 持久日志上限, 须低于 LOG_CLEAN_JOURNAL_MB=${_jc_trip_mb} 巡检阈值, 否则反复告警
[Journal]
SystemMaxUse=${_jc_cap_mb}M"
    _jc_state_f=~/nodeAgent.journald.state
    _jc_prev=$(cat "$_jc_state_f" 2>/dev/null || true)

    if [ "$(cat "$_jc_conf" 2>/dev/null)" = "$_jc_want" ]; then
        printf 'ok\n' > "$_jc_state_f" 2>/dev/null || true
        [ "$_jc_prev" = "fail" ] && log info "journald 上限配置已恢复一致: SystemMaxUse=${_jc_cap_mb}M"
        log debug "日志策略巡检: journald 上限 SystemMaxUse=${_jc_cap_mb}M 已就位"
        return 0
    fi

    if ! { mkdir -p "${_jc_conf%/*}" 2>/dev/null \
            && printf '%s\n' "$_jc_want" > "${_jc_conf}.tmp.$$" 2>/dev/null \
            && mv -f "${_jc_conf}.tmp.$$" "$_jc_conf" 2>/dev/null; }; then
        rm -f "${_jc_conf}.tmp.$$" 2>/dev/null || true
        printf 'fail\n' > "$_jc_state_f" 2>/dev/null || true
        if [ "$_jc_prev" != "fail" ]; then
            log warn "journald 上限配置写入失败: ${_jc_conf} (只读 /etc / 权限异常?) — 期间 CleanLogs 仍按 ${_jc_trip_mb}MB 兜底 vacuum, 告警不会停"
        else
            log debug "journald 上限配置持续写入失败 (已告警过, 静默)"
        fi
        return 0
    fi

    _jc_note="无持久 journal (仅 tmpfs), 配置待持久化后生效"
    if [ -d /var/log/journal ]; then
        _jc_fdmax=$(systemctl show systemd-journald -p FileDescriptorStoreMax 2>/dev/null | cut -d= -f2)
        if [ "${_jc_fdmax:-0}" -gt 0 ] 2>/dev/null; then
            if systemctl restart systemd-journald 2>/dev/null; then
                _jc_note="已重启 journald 生效"
            else
                _jc_note="journald 重启失败 (配置已落盘, 下次重启后生效)"
            fi
        else
            _jc_note="无 fd store 的旧 systemd, 未重启 journald (避免断服务 stdout 流), 配置下次重启生效"
        fi
        # journald 仅在轮转时按上限回收归档 → 主动收缩一次, 否则本轮 CleanLogs 仍按旧体积越线
        command -v journalctl >/dev/null 2>&1 && journalctl --vacuum-size="${_jc_cap_mb}M" >/dev/null 2>&1 || true
    fi
    printf 'ok\n' > "$_jc_state_f" 2>/dev/null || true
    log info "journald 上限已配置: ${_jc_conf} SystemMaxUse=${_jc_cap_mb}M (巡检阈值 ${_jc_trip_mb}MB) — ${_jc_note}"
    return 0
}

# _LogrotatePaths — nodehub 规则接管的日志路径 (固定全量, 不再向发行版规则让位)
#   logrotate 对同一 pattern 先加载者生效, 后加载者判 duplicate 跳过 (退出码 1, cron 侧已丢弃);
#   规则文件名用 00- 前缀 (EnsureLogrotate) 保证 nodehub 在 /etc/logrotate.d 的 include 字母序中
#   最先加载 → nodehub 的 daily+maxsize 100M+每小时调度完整生效, 发行版规则被 duplicate 跳过
#   属预期 (其 postrotate 重载对 copytruncate 冗余)。
#   (2026-12-07 节点 1291 事故: 旧逻辑「凡发行版规则提及该目录即让位去重」, 而 apt nginx 自带
#    规则恰是 daily 且无 maxsize → 每小时调度对 nginx 形同虚设, 轮转后 10 小时刷回 540MB 再次
#    越线告警 — 向缺斤短两的规则让位正是本次失效根因)
_LogrotatePaths() {
    printf '%s' "/var/log/nginx/*.log /var/log/xray/*.log ${HOME}/nodeLogs"
}

# EnsureLogrotate [1] — 正规轮转规则 + 每小时调度, 幂等部署 (每轮上报前巡检)
#   * 规则 /etc/logrotate.d/nodehub: daily + maxsize 100M + rotate 7 + compress (写入前 --debug 校验)
#   * 调度 /etc/cron.d/nodehub-logrotate: 每小时执行 logrotate /etc/logrotate.conf — 发行版默认每日一次
#     (cron.daily 或 logrotate.timer), maxsize 只在被调用时检查, 高流量节点 access.log 日增数百 MB
#     日内即破 512MB 兜底阈值; 每小时执行后单文件稳定 ~100-125M。cron.d 默认 PATH 不含 sbin → 写绝对路径
#   * 参数 1 (CleanLogs 发现超限时传入): logrotate 二进制缺失允许 apt-get 安装; 缺省巡检模式不装
#     (避免全部节点无谓跑 apt), 仅在已装时校准规则/调度
#   * 返回: 0 已就位/已修复; 1 未安装 (巡检模式) 或写入/校验失败。自身按状态文件去重告警
#          (巡检模式); 参数 1 模式不在此告警, 由调用方 CleanLogs 拼入告警明细
EnsureLogrotate() {
    _lr_force="${1:-0}"
    _lr_state_f=~/nodeAgent.logrotate.state
    _lr_prev=$(cat "$_lr_state_f" 2>/dev/null || true)

    if ! command -v logrotate >/dev/null 2>&1; then
        if [ "$_lr_force" = "1" ] && command -v apt-get >/dev/null 2>&1; then
            apt-get update -qq >/dev/null 2>&1 || true
            DEBIAN_FRONTEND=noninteractive apt-get install -y logrotate >/dev/null 2>&1 || true
        fi
        command -v logrotate >/dev/null 2>&1 || {
            if [ "$_lr_force" = "1" ]; then
                printf 'fail\n' > "$_lr_state_f" 2>/dev/null || true
            else
                log debug "日志策略巡检: logrotate 未安装 (巡检模式不装, 发现超限时再装)"
            fi
            return 1
        }
    fi

    # 00- 前缀: /etc/logrotate.d 按 include 字母序加载, logrotate 对同一 pattern 先加载者生效
    # (后加载者判 duplicate 跳过) → 00-nodehub 必先于 apt 自带 nginx 规则加载, nginx 日志才能完整
    # 吃到本规则的 maxsize 100M + 每小时调度; 旧文件名 nodehub (字母序在 nginx 之后) 的 nginx 路径
    # 曾被 duplicate 跳过 — 残留旧文件即清理迁移
    _lr_rule=/etc/logrotate.d/00-nodehub
    rm -f /etc/logrotate.d/nodehub 2>/dev/null || true
    _lr_want="$(_LogrotatePaths) {
    daily
    rotate 7
    missingok
    notifempty
    compress
    delaycompress
    copytruncate
    maxsize 100M
}"
    _lr_fixed=""
    _lr_ok=1
    if [ "$(cat "$_lr_rule" 2>/dev/null)" != "$_lr_want" ]; then
        if mkdir -p /etc/logrotate.d 2>/dev/null \
            && printf '%s\n' "$_lr_want" > "${_lr_rule}.tmp.$$" 2>/dev/null \
            && logrotate --debug "${_lr_rule}.tmp.$$" >/dev/null 2>&1 \
            && mv -f "${_lr_rule}.tmp.$$" "$_lr_rule" 2>/dev/null; then
            _lr_fixed="规则"
        else
            rm -f "${_lr_rule}.tmp.$$" 2>/dev/null || true
            _lr_ok=0
        fi
    fi

    # 每小时调度 (有 cron.d 的标准 cron/crond 布局才部署)
    _lr_bin=$(command -v logrotate)
    _lr_cron=/etc/cron.d/nodehub-logrotate
    _lr_cron_want="# NodeHub nodeAgent.sh:EnsureLogrotate 维护 (勿手改) — 每小时执行, 让 logrotate.d/00-nodehub 的 maxsize 100M 生效
SHELL=/bin/sh
PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin
17 * * * * root ${_lr_bin} /etc/logrotate.conf >/dev/null 2>&1"
    if [ -d /etc/cron.d ]; then
        if [ "$(cat "$_lr_cron" 2>/dev/null)" != "$_lr_cron_want" ]; then
            if printf '%s\n' "$_lr_cron_want" > "${_lr_cron}.tmp.$$" 2>/dev/null \
                && mv -f "${_lr_cron}.tmp.$$" "$_lr_cron" 2>/dev/null; then
                _lr_fixed="${_lr_fixed:+${_lr_fixed}+}调度"
            else
                rm -f "${_lr_cron}.tmp.$$" 2>/dev/null || true
                _lr_ok=0
            fi
        fi
    fi

    if [ "$_lr_ok" -eq 1 ]; then
        printf 'ok\n' > "$_lr_state_f" 2>/dev/null || true
        if [ -n "$_lr_fixed" ]; then
            log info "logrotate 已部署/修复: ${_lr_fixed} ($(_LogrotatePaths)), 每小时按 maxsize 100M 轮转"
        elif [ "$_lr_prev" = "fail" ]; then
            log info "logrotate 规则/调度已恢复一致"
        else
            log debug "日志策略巡检: logrotate 规则与每小时调度已就位"
        fi
        return 0
    fi
    printf 'fail\n' > "$_lr_state_f" 2>/dev/null || true
    if [ "$_lr_force" != "1" ]; then
        if [ "$_lr_prev" != "fail" ]; then
            log warn "logrotate 规则/每小时调度写入失败: ${_lr_rule} / ${_lr_cron} (只读 /etc?) — 发现超限时日志只能截断, 无法保留轮转历史"
        else
            log debug "logrotate 规则/调度持续写入失败 (已告警过, 静默)"
        fi
    fi
    return 1
}

# ============================================================
# nginx 源头减量自愈 — EnsureNginxTuning (幂等, 每轮上报前巡检)
# 背景 (2026-12-07 节点 1291 / 209.141.35.23「日志自动清理」告警复盘):
#   * XHTTP 代理流量 referer 带 x_padding (单行 access 日志 ~2-4KB), access.log 每天轮转后
#     10 小时即刷回 540MB — maxsize 100M 轮转只是兜底, 不做源头减量必然反复越线;
#   * error.log 同期暴涨 (单日轮转掉 501MB): worker_connections 768 被代理并发打满, 每秒刷
#     "[alert] worker_connections are not enough" — 不上调则 error.log 照样越线, 还直接限制
#     节点代理并发能力。
# 功能 (nginx 未装 → 静默跳过; 恒 return 0 不阻断上报):
#   * /etc/nginx/conf.d/proxy.conf (面板下发的代理站点配置): 每个 server 块内插入
#     "access_log off;" — 代理访问日志无审计价值, 源头减量; 已含 off / 文件不存在 /
#     NGINX_ACCESS_LOG_OFF=0 → 跳过 (面板模板若已内置 off 同样自然跳过)
#   * /etc/nginx/nginx.conf: worker_connections 低于 NGINX_WORKER_CONNECTIONS (默认 10240,
#     0=关闭) 时上调, 并在主上下文补 worker_rlimit_nofile (2 × 值, 缺失才补) — 不设则 worker
#     受系统 fd 软限 (常 1024) 约束, 上调形同虚设; 未找到 worker_connections 行 (非标准配置) → 不动
#   * 修改前逐文件备份 (${conf}.nodehub-bak 覆盖式) → 全部改完 nginx -t 校验 → 失败整体回滚
#     + warn (状态文件 ~/nodeAgent.nginx.state 去重只告一次) → 成功 nginx -s reload 一次
#     (未运行则落盘待启动生效)
# ============================================================
EnsureNginxTuning() {
    _nt_state_f=~/nodeAgent.nginx.state
    _nt_prev=$(cat "$_nt_state_f" 2>/dev/null || true)
    command -v nginx >/dev/null 2>&1 || {
        printf 'ok\n' > "$_nt_state_f" 2>/dev/null || true
        log debug "日志策略巡检: 未安装 nginx, 源头减量自愈跳过"
        return 0
    }

    _nt_changed=""
    _nt_touched=""
    _nt_ok=1

    # 1) 面板代理站点 access_log off (源头减量)
    _nt_proxy=/etc/nginx/conf.d/proxy.conf
    if [ "${NGINX_ACCESS_LOG_OFF:-1}" != "0" ] && [ -f "$_nt_proxy" ] \
        && grep -q '^[[:space:]]*server[[:space:]]*[{]' "$_nt_proxy" \
        && ! grep -q 'access_log off;' "$_nt_proxy"; then
        cp -f "$_nt_proxy" "${_nt_proxy}.nodehub-bak" 2>/dev/null || true
        if sed -i "/^[[:space:]]*server[[:space:]]*[{]/s/\$/\\n    access_log off;/" "$_nt_proxy" 2>/dev/null \
            && grep -q 'access_log off;' "$_nt_proxy"; then
            _nt_changed="proxy.conf access_log off"
            _nt_touched="$_nt_touched $_nt_proxy"
        else
            cp -f "${_nt_proxy}.nodehub-bak" "$_nt_proxy" 2>/dev/null || true
            _nt_ok=0
        fi
    fi

    # 2) worker_connections 上调 (+ 主上下文 worker_rlimit_nofile 防 EMFILE)
    _nt_wc="${NGINX_WORKER_CONNECTIONS:-10240}"
    case "$_nt_wc" in ''|*[!0-9]*) _nt_wc=10240 ;; esac
    _nt_main=/etc/nginx/nginx.conf
    if [ "$_nt_wc" -gt 0 ] && [ -f "$_nt_main" ]; then
        _nt_cur=$(grep -oE 'worker_connections[[:space:]]+[0-9]+' "$_nt_main" 2>/dev/null | head -n 1 | awk '{print $2}')
        if [ -n "$_nt_cur" ] && [ "$_nt_cur" -lt "$_nt_wc" ]; then
            cp -f "$_nt_main" "${_nt_main}.nodehub-bak" 2>/dev/null || true
            if sed -i -E "s/(worker_connections[[:space:]]+)[0-9]+;/\1${_nt_wc};/" "$_nt_main" 2>/dev/null \
                && grep -q "worker_connections[[:space:]]*${_nt_wc};" "$_nt_main"; then
                :   # 主体替换成功, 继续补 rlimit
            else
                cp -f "${_nt_main}.nodehub-bak" "$_nt_main" 2>/dev/null || true
                _nt_ok=0
            fi
            if [ "$_nt_ok" -eq 1 ] && ! grep -q 'worker_rlimit_nofile' "$_nt_main"; then
                _nt_rl=$((_nt_wc * 2))
                if sed -i "/^[[:space:]]*worker_processes[[:space:]].*;/s/\$/\\nworker_rlimit_nofile ${_nt_rl};/" "$_nt_main" 2>/dev/null \
                    && grep -q "worker_rlimit_nofile ${_nt_rl};" "$_nt_main"; then
                    :   # rlimit 补齐
                else
                    cp -f "${_nt_main}.nodehub-bak" "$_nt_main" 2>/dev/null || true
                    _nt_ok=0
                fi
            fi
            if [ "$_nt_ok" -eq 1 ]; then
                _nt_changed="${_nt_changed:+${_nt_changed}+}nginx.conf worker_connections ${_nt_cur}→${_nt_wc}"
                _nt_touched="$_nt_touched $_nt_main"
            fi
        fi
    fi

    # 3) 有修改 → nginx -t 校验 (失败整体回滚), 过 → reload (未运行则落盘待启动生效)
    if [ -n "$_nt_touched" ]; then
        if nginx -t >/dev/null 2>&1; then
            if [ "$_nt_ok" -eq 1 ]; then
                if nginx -s reload >/dev/null 2>&1; then
                    _nt_changed="${_nt_changed} (已 reload 生效)"
                else
                    _nt_changed="${_nt_changed} (nginx 未运行, 已落盘待启动生效)"
                fi
            fi
        else
            for _nt_f in $_nt_touched; do
                cp -f "${_nt_f}.nodehub-bak" "$_nt_f" 2>/dev/null || true
            done
            _nt_ok=0
        fi
    fi

    # 4) 状态留痕 (与 EnsureJournaldCap 同口径: 失败 warn 去重一次, 恢复 info, 平时 debug)
    if [ "$_nt_ok" -eq 1 ]; then
        printf 'ok\n' > "$_nt_state_f" 2>/dev/null || true
        if [ -n "$_nt_changed" ]; then
            log info "nginx 源头减量已应用: ${_nt_changed}"
        elif [ "$_nt_prev" = "fail" ]; then
            log info "nginx 源头减量配置已恢复一致"
        else
            log debug "日志策略巡检: nginx access_log off / worker_connections 已就位"
        fi
        return 0
    fi
    printf 'fail\n' > "$_nt_state_f" 2>/dev/null || true
    if [ "$_nt_prev" != "fail" ]; then
        log warn "nginx 源头减量写入失败 (nginx -t 不过 / /etc 只读 / sed 异常), 已回滚 — access.log/error.log 将继续增长: 请人工核对 nginx -t 与 *.nodehub-bak 备份"
    else
        log debug "nginx 源头减量持续写入失败 (已告警过, 静默)"
    fi
    return 0
}

# ============================================================
# 日志自动清理 — 体积超阈值时自动截断 + Telegram 提醒 (兜底安全网)
# 背景: 2026-10-29 事故 (185.119.19.105): 节点未安装 logrotate, nginx access.log
#       (代理流量 referer 带 x_padding, 单行 ~2KB) 9 天刷至 5.1G, 把 9.7G 根盘
#       写满 (100%), nginx 写日志报 No space left on device, 服务异常。
# 功能 (每轮上报前巡检; 根治手段是上方 EnsureJournaldCap / EnsureLogrotate, 本函数
#       是其失效时的最后一道安全网, 阈值与截断逻辑不随自愈改变):
#   * LOG_CLEAN_PATHS (默认 nginx/xray 日志 + ~/nodeLogs) 中单文件超过
#     LOG_CLEAN_MAX_MB (默认 512, 0=关闭) → 截断清空 (保留 inode, nginx 等
#     持有 fd 的服务无需 reopen 即继续写入; 严禁 rm — fd 未关闭空间不回收);
#     超限即说明正规轮转缺失/失效 → EnsureLogrotate 1 (允许装 logrotate) 就地修复
#   * /var/log/journal 体积超过 LOG_CLEAN_JOURNAL_MB (默认 200, 0=关闭) →
#     journalctl --vacuum-size 收缩 (仅持久盘部分; /run 下 tmpfs 不占磁盘)
#   * 实际发生清理时 log warn (默认 TG_NOTIFY_LEVEL=warn 即推送 Telegram),
#     处置建议按触发源动态生成 (journald → 查上限配置; 文件 → 源头减量);
#     无超限 → log debug 静默留痕不推送
#   * 清理后从 0 重新增长, 再达阈值才会再次触发 (天然防刷屏, 无需状态文件)
# 约束: 恒 return 0 不阻断上报; 文件不存在/无权限/非 systemd 环境均静默跳过
# ============================================================
CleanLogs() {
    _lc_max_mb="${LOG_CLEAN_MAX_MB:-512}"
    case "$_lc_max_mb" in ''|*[!0-9]*) _lc_max_mb=512 ;; esac
    _lc_paths="${LOG_CLEAN_PATHS:-/var/log/nginx/*.log /var/log/xray/*.log}"
    _lc_freed_kb=0
    _lc_detail=""
    _lc_logrotate_fixed=0

    # 1) 普通日志文件 — 超阈值逐个截断 (truncate 保 inode, 服务无需 reopen)
    if [ "$_lc_max_mb" -gt 0 ]; then
        # shellcheck disable=SC2086  # 故意分词: LOG_CLEAN_PATHS 支持多路径/glob
        for _lc_glob in $_lc_paths ~/nodeLogs; do
            for _lc_f in $_lc_glob; do
                [ -f "$_lc_f" ] || continue
                _lc_kb=$(wc -c < "$_lc_f" 2>/dev/null) || continue
                _lc_kb=$((_lc_kb / 1024))
                [ "$_lc_kb" -lt $((_lc_max_mb * 1024)) ] && continue
                if [ "$_lc_logrotate_fixed" -eq 0 ]; then
                    if EnsureLogrotate 1; then
                        _lc_detail="${_lc_detail}  logrotate 规则/每小时调度缺失或失效, 已自动部署修复\n"
                    else
                        _lc_detail="${_lc_detail}  警告: logrotate 自动部署失败\n"
                    fi
                    _lc_logrotate_fixed=1
                fi
                if : > "$_lc_f" 2>/dev/null; then
                    _lc_freed_kb=$((_lc_freed_kb + _lc_kb))
                    _lc_detail="${_lc_detail}  ✂ ${_lc_f} ($((_lc_kb / 1024))MB) 已清空
"
                fi
            done
        done
    fi

    # 2) journald 持久日志 — 超阈值 vacuum 收缩 (磁盘水位只算 /var/log/journal)
    _lc_jmax_mb="${LOG_CLEAN_JOURNAL_MB:-200}"
    case "$_lc_jmax_mb" in ''|*[!0-9]*) _lc_jmax_mb=200 ;; esac
    if [ "$_lc_jmax_mb" -gt 0 ] && [ -d /var/log/journal ]; then
        _lc_jkb=$(du -sk /var/log/journal 2>/dev/null | awk '{print $1}')
        case "$_lc_jkb" in ''|*[!0-9]*) _lc_jkb=0 ;; esac
        if [ "$_lc_jkb" -gt $((_lc_jmax_mb * 1024)) ]; then
            _lc_jbefore_mb=$((_lc_jkb / 1024))
            journalctl --vacuum-size="${_lc_jmax_mb}M" >/dev/null 2>&1 || true
            _lc_jkb2=$(du -sk /var/log/journal 2>/dev/null | awk '{print $1}')
            case "$_lc_jkb2" in ''|*[!0-9]*) _lc_jkb2=0 ;; esac
            [ "$_lc_jkb2" -gt "$_lc_jkb" ] && _lc_jkb2=$_lc_jkb   # 防回读异常致负值
            if [ "$_lc_jkb" -gt "$_lc_jkb2" ]; then
                _lc_freed_kb=$((_lc_freed_kb + _lc_jkb - _lc_jkb2))
                _lc_detail="${_lc_detail}  ✂ journald (${_lc_jbefore_mb}MB → $((_lc_jkb2 / 1024))MB) vacuum 收缩
"
            fi
        fi
    fi

    # 3) 有实际清理 → log warn (默认阈值即推送 Telegram); 否则 debug 静默留痕
    if [ -n "$_lc_detail" ]; then
        # 处置建议按触发源生成 (此前为静态文本: journald 越线却建议装 logrotate / 精简 access_log, 二者对 journald 无效)
        _lc_advice=""
        case "$_lc_detail" in
            *journald*)
                _lc_advice="${_lc_advice}
  · journald 越线 — 正常由 nodeAgent EnsureJournaldCap 写入 SystemMaxUse 自限在阈值之下, 越线即自愈失效, 核对:
      cat /etc/systemd/journald.conf.d/99-nodehub.conf
      systemd-analyze cat-config systemd/journald.conf | grep -i maxuse   (是否被排序更靠后的 drop-in 覆盖)
      grep journald ~/nodeLogs | tail -3   (写入失败 / 旧 systemd 未重启 / 重启失败)" ;;
        esac
        case "$_lc_detail" in
            *"✂ /"*)
                _lc_advice="${_lc_advice}
  · 文件越线 — 正常由 EnsureLogrotate (每小时 maxsize 100M 轮转) + EnsureNginxTuning (proxy.conf
      access_log off 源头减量 / worker_connections 上调防 [alert] 洪水) 双自愈兜住, 越线即自愈失效
      或单小时增量 >400MB, 核对:
      grep -E \"nginx|logrotate\" ~/nodeLogs | tail -5   (自愈明细 / 写入失败告警)
      cat ~/nodeAgent.nginx.state; nginx -t   (fail = /etc 只读或配置语法不过, 需人工)" ;;
        esac
        log warn "日志自动清理 — 单文件超 ${_lc_max_mb}MB / journald 超 ${_lc_jmax_mb}MB 阈值, 已兜底截断:
${_lc_detail}释放约 $((_lc_freed_kb / 1024))MB
处置建议 (按触发源):${_lc_advice}"
    else
        log debug "日志清理巡检: 无超限日志 (阈值 单文件${_lc_max_mb}MB / journald${_lc_jmax_mb}MB; journald 上限由 EnsureJournaldCap 自限)"
    fi
    return 0
}


# ============================================================
# 磁盘水位巡检 + 紧急日志清理 — 根分区超阈值时自动清 /var/log 大文件 + TG 告警
# 背景: 2026-10-29 事故 (198.12.124.74): ss-server (shadowsocks-libev) 连跑 3 个
#       月 fd 泄漏 (21204/32768), 耗尽后陷入 "accept: Too many open files" 错误
#       死循环, 每秒刷上千条错误 → rsyslog 的 syslog / daemon.log 各 11G, 30G
#       根盘 100% 写满。CleanLogs 按【单文件体积】盯 nginx/xray/journald 白名单,
#       未覆盖 rsyslog 家族 (syslog/daemon.log/auth.log/btmp 等) — 本函数按
#       【根分区水位百分比】兜底: 不管谁把盘写满, 水位达阈值即对 /var/log 全目录
#       大文件统一紧急截断, 与 CleanLogs 两层互补 (慢增长白名单型 vs 暴涨全目录型)。
# 功能 (根分区使用率 >= DISK_CLEAN_USAGE_PCT, 默认 85, 0=关闭):
#   1) /var/log 下单文件 > DISK_CLEAN_LOG_MAX_MB (默认 100MB, 0=关闭) → truncate
#      清空 (保 inode, rsyslog/nginx 等持有 fd 的服务无需重启继续写; 严禁 rm —
#      fd 未关闭空间不回收); 排除 *.journal* (journald 二进制格式, truncate 损坏
#      日志结构, 交给 journalctl --vacuum-size 收缩) 与 lastlog (稀疏文件, 逻辑
#      体积大但实占磁盘小, 截断无收益反丢登录记录)
#   2) journald 持久日志紧急收缩至 50M (vacuum, 比 CleanLogs 的 200M 巡检更激进)
#   3) apt 下载缓存清理 (apt-get clean — 只清 .deb 归档缓存, 不碰安装状态)
# 告警语义 (对齐 CheckVnstatHealth: 仅状态迁移/实际清理时发, 不刷屏):
#   * 实际发生清理 → log warn (默认阈值 warn 即推送 TG, 附明细/释放量/前后水位)
#   * 首次发现高水位但无可清理项 → warn 提示人工 du 排查 (空间被非日志数据占用)
#   * 持续高水位且无可清理 → 静默去重 (状态文件 ~/nodeAgent.disk.state 记忆,
#     逐小时不重复告警); 水位回落 → log info 留痕 (不推 TG, 防抖动刷屏)
# 约束: 恒 return 0 不阻断上报; df/find/journalctl/apt 缺失或无权限均静默跳过
# ============================================================
CheckDiskUsage() {
    _dc_pct="${DISK_CLEAN_USAGE_PCT:-85}"
    case "$_dc_pct" in ''|*[!0-9]*) _dc_pct=85 ;; esac
    [ "$_dc_pct" -eq 0 ] && return 0   # 显式关闭

    # 1) 根分区水位 (df -P POSIX 输出, 取整数百分比; 解析失败静默跳过)
    _dc_usage=$(df -Pk / 2>/dev/null | awk 'NR==2 {gsub(/%/, "", $5); print $5}')
    case "$_dc_usage" in ''|*[!0-9]*) log debug "磁盘水位巡检: df 解析失败, 跳过"; return 0 ;; esac

    _dc_state_f=~/nodeAgent.disk.state
    _dc_prev=$(cat "$_dc_state_f" 2>/dev/null || true)

    # 2) 水位正常 → 留痕; 上次为 high 时记恢复 (info 不推 TG, 防抖动刷屏)
    if [ "$_dc_usage" -lt "$_dc_pct" ]; then
        printf 'ok\n' > "$_dc_state_f" 2>/dev/null || true
        [ "$_dc_prev" = "high" ] && log info "磁盘水位已回落: ${_dc_usage}% (阈值 ${_dc_pct}%)"
        log debug "磁盘水位巡检: ${_dc_usage}% < ${_dc_pct}%, 正常"
        return 0
    fi

    # ── 水位超阈值 → 紧急清理 ──
    _dc_max_mb="${DISK_CLEAN_LOG_MAX_MB:-100}"
    case "$_dc_max_mb" in ''|*[!0-9]*) _dc_max_mb=100 ;; esac
    _dc_freed_kb=0
    _dc_detail=""

    # 3) /var/log 单文件超阈值 → truncate 清空 (保 inode; 排除 journald 二进制/lastlog)
    if [ "$_dc_max_mb" -gt 0 ] && [ -d /var/log ]; then
        # shellcheck disable=SC2207  # /var/log 为 Debian 标准布局, 文件名不含空白
        _dc_files=$(find /var/log -xdev -type f -size "+${_dc_max_mb}M" \
            ! -name '*.journal*' ! -name lastlog 2>/dev/null || true)
        for _dc_f in $_dc_files; do
            _dc_kb=$(wc -c < "$_dc_f" 2>/dev/null) || continue
            case "$_dc_kb" in ''|*[!0-9]*) continue ;; esac
            _dc_kb=$((_dc_kb / 1024))
            if : > "$_dc_f" 2>/dev/null; then
                _dc_freed_kb=$((_dc_freed_kb + _dc_kb))
                _dc_detail="${_dc_detail}  ✂ ${_dc_f} ($((_dc_kb / 1024))MB) 已清空
"
            fi
        done
    fi

    # 4) journald 持久日志 → 紧急收缩至 50M (vacuum; 二进制格式不能 truncate)
    if [ -d /var/log/journal ]; then
        _dc_jkb=$(du -sk /var/log/journal 2>/dev/null | awk '{print $1}')
        case "$_dc_jkb" in ''|*[!0-9]*) _dc_jkb=0 ;; esac
        if [ "$_dc_jkb" -gt 51200 ]; then
            journalctl --vacuum-size=50M >/dev/null 2>&1 || true
            _dc_jkb2=$(du -sk /var/log/journal 2>/dev/null | awk '{print $1}')
            case "$_dc_jkb2" in ''|*[!0-9]*) _dc_jkb2=0 ;; esac
            [ "$_dc_jkb2" -gt "$_dc_jkb" ] && _dc_jkb2=$_dc_jkb   # 防回读异常致负值
            if [ "$_dc_jkb" -gt "$_dc_jkb2" ]; then
                _dc_freed_kb=$((_dc_freed_kb + _dc_jkb - _dc_jkb2))
                _dc_detail="${_dc_detail}  ✂ journald ($((_dc_jkb / 1024))MB → $((_dc_jkb2 / 1024))MB) vacuum 收缩
"
            fi
        fi
    fi

    # 5) apt 下载缓存 (>50M 才值得清; 只清 .deb 归档, 不碰安装状态)
    if command -v apt-get >/dev/null 2>&1 && [ -d /var/cache/apt ]; then
        _dc_akb=$(du -sk /var/cache/apt 2>/dev/null | awk '{print $1}')
        case "$_dc_akb" in ''|*[!0-9]*) _dc_akb=0 ;; esac
        if [ "$_dc_akb" -gt 51200 ]; then
            apt-get clean >/dev/null 2>&1 || true
            _dc_akb2=$(du -sk /var/cache/apt 2>/dev/null | awk '{print $1}')
            case "$_dc_akb2" in ''|*[!0-9]*) _dc_akb2=0 ;; esac
            [ "$_dc_akb2" -gt "$_dc_akb" ] && _dc_akb2=$_dc_akb
            if [ "$_dc_akb" -gt "$_dc_akb2" ]; then
                _dc_freed_kb=$((_dc_freed_kb + _dc_akb - _dc_akb2))
                _dc_detail="${_dc_detail}  ✂ apt 缓存 ($((_dc_akb / 1024))MB → $((_dc_akb2 / 1024))MB)
"
            fi
        fi
    fi

    # 6) 复测水位 + 告警 (状态迁移去重, 与 CheckVnstatHealth 同口径)
    printf 'high\n' > "$_dc_state_f" 2>/dev/null || true
    _dc_after=$(df -Pk / 2>/dev/null | awk 'NR==2 {gsub(/%/, "", $5); print $5}')
    case "$_dc_after" in ''|*[!0-9]*) _dc_after="?" ;; esac

    if [ -n "$_dc_detail" ]; then
        log warn "磁盘水位 ${_dc_usage}% ≥ ${_dc_pct}% 阈值, 已紧急清理:
${_dc_detail}释放约 $((_dc_freed_kb / 1024))MB, 清理后水位 ${_dc_after}%
处置建议: 排查刷日志进程 (tail -f /var/log/syslog 观察来源 — 常见服务错误死循环,
          如 2026-10-29 事故 ss-server fd 泄漏刷 syslog/daemon.log 各 11G);
          安装 logrotate 正规轮转; 若清理后仍高水位, 人工排查非日志大文件:
          du -x / 2>/dev/null | sort -rn | head -20"
    elif [ "$_dc_prev" != "high" ]; then
        log warn "磁盘水位 ${_dc_usage}% ≥ ${_dc_pct}% 阈值, 但 /var/log 无超 ${_dc_max_mb}MB 可清理项 — 空间被非日志数据占用, 请人工排查: du -x / 2>/dev/null | sort -rn | head -20"
    else
        log debug "磁盘持续高水位 ${_dc_usage}% (无可清理项, 已告警过, 静默)"
    fi
    return 0
}

# ============================================================
# vnstat 7日流量历史采集 — 整合为字符串, 经 monitor= 参数上报
# 格式: v1,v2,v3,v4,v5,v6,v7,M-D
#   * v1..v7 = 近→远 7 天每日「下行接收 rx」, 单位 GiB(整数, 四舍五入); 今天(v1)在最前
#   * 某日无 vnstat 数据 (停机/未采集/装机未满7天) → 该位置写 "-" (空符号, 不是 0)
#   * M-D    = 今天 (第 1 个值) 的日期, 不带年份, 无前导零 (如 8-3)
#     前端据此反推: 第1个值(今天)=M-D, 第i个值 = M-D - (i-1) 天, 第7个值 = M-D - 6 天
#   * 窗口以「系统今天」为锚点 (jq now + localtime), 而非 vnstat 数组尾部:
#     vnstat 滞后/停机时, 缺失的近期日子显示 "-", 不再被伪装成数值或错位日期
#   * vnstat / jq 缺失 或 解析失败 → MONITOR_DATA 留空, 面板按"无历史"处理, 不阻断上报
# 依赖: vnstat + jq (jq 为 proxyInstall 基线依赖; vnstat 非基线, 缺失则静默跳过)
# ============================================================
CollectVnstatTraffic() {
    MONITOR_DATA=""

    command -v vnstat >/dev/null 2>&1 || { log debug "vnstat 未安装, 跳过流量历史采集"; return 0; }
    command -v jq    >/dev/null 2>&1 || { log warn  "jq 不可用, 跳过流量历史采集"; return 0; }

    _vjson=$(vnstat --json d 2>/dev/null) || { log warn "vnstat --json d 执行失败"; return 0; }
    [ -n "$_vjson" ] || { log warn "vnstat 返回空数据, 跳过"; return 0; }

    # 第 1 行: 近 7 日 rx 流量(近→远, GiB 整数, 逗号分隔); 某日无 vnstat 数据 → "-"
    # 第 2 行: 今天日期 (M-D, 不带年份, 无前导零)
    # 单位: GiB (二进制, /1024/1024/1024); 仅取 rx; 四舍五入取整 (jq round)
    # 窗口锚点 = 系统今天 (range + now + localtime), 不是 vnstat 数组尾部:
    #   逐日把 vnstat 的 rx 映射到 [今天, -1, ..., -6] 这 7 个日历日, 缺失即 "-"。
    #   这样 vnstat 滞后/停机时, 近期缺失日显示 "-", 不再错位成数值或假日期。
    _parsed=$(printf '%s' "$_vjson" | jq -r '
        ([range(0;7) | ((now|floor) - . * 86400) | localtime]) as $bdt
        | ($bdt | map("\(.[0])-\(.[1]+1)-\(.[2])")) as $keys
        | (reduce .interfaces[0].traffic.day[] as $d
            ({}; .["\($d.date.year)-\($d.date.month)-\($d.date.day)"] = $d.rx)) as $lookup
        | [
            ($keys | map(($lookup[.] // null)
                         | if . == null then "-" else ((. / 1073741824) | round | tostring) end)
                   | join(",")),
            "\($bdt[0][1]+1)-\($bdt[0][2])"
          ]
        | .[0], .[1]
    ' 2>/dev/null) || { log warn "vnstat 7日流量解析失败"; return 0; }

    _values=$(printf '%s\n' "$_parsed" | sed -n '1p')
    _vdate=$(printf '%s\n' "$_parsed" | sed -n '2p')

    # jq 成功即保证: 第1行恒为 7 项(数值或 "-"), 第2行恒为今天的 M-D
    if [ -z "$_values" ] || [ -z "$_vdate" ]; then
        log warn "vnstat 7日流量解析结果为空"
        return 0
    fi

    MONITOR_DATA="${_values},${_vdate}"
    log debug "vnstat 7日流量已采集 — ${MONITOR_DATA}"
}

# ============================================================
# 数据上报 — application/x-www-form-urlencoded
# ============================================================
SubmitStatus() {
    url="${API_URL}/api/node/status"

    # 参数: token / node_id / raw_rx / raw_tx / server_uptime / node_bandwidth / monitor
    # monitor = vnstat 近7日每日 rx 流量(GiB整数, 缺日为 "-") + 今天日期, 见 CollectVnstatTraffic; 缺失时为空
    node_bandwidth="${monitor_max_mbps:-0}"

    data="token=${API_TOKEN}&node_id=${node_id}&raw_rx=${RAW_RX}&raw_tx=${RAW_TX}&server_uptime=${SERVER_UPTIME}&node_bandwidth=${node_bandwidth}&monitor=${MONITOR_DATA:-}"

    log debug "上报: ${url} — raw_rx=${RAW_RX} raw_tx=${RAW_TX} uptime=${SERVER_UPTIME} bandwidth=${node_bandwidth} monitor=${MONITOR_DATA:-}"

    response=$(curl -sS --connect-timeout 30 --max-time 120 \
        --retry 3 \
        --retry-delay 2 \
        --retry-max-time 180 \
        --retry-all-errors \
        -w "\n%{http_code}" \
        -X POST \
        -d "$data" \
        "$url" 2>&1) || true

    http_code=$(echo "$response" | tail -1)
    body=$(echo "$response" | sed '$d')

    if [ "$http_code" = "200" ]; then
        log debug "上报成功 — $(printf '%.200s' "$body")"
        # 原子写入 ~/nodeAgent.json (先写临时文件再 mv, 避免读到半截 JSON)
        # nodeAgent.json = 面板 status 接口的返回体 (含 traffic_used / traffic_max_day_value 等)
        _ja=~/nodeAgent.json
        _ja_tmp="${_ja}.$$"
        printf '%s\n' "$body" > "$_ja_tmp"
        mv -f "$_ja_tmp" "$_ja" 2>/dev/null || cat "$_ja_tmp" > "$_ja" 2>/dev/null
        rm -f "$_ja_tmp" 2>/dev/null || true
        log debug "返回数据已保存到 ~/nodeAgent.json"
    else
        log warn "上报失败 — HTTP ${http_code} — $(printf '%.200s' "$body")"
    fi
}

# ============================================================
# 自更新 — 从面板拉取最新 nodeAgent.sh / nodeMonitor.sh
#   * 不用 wget -N: wget 明确警告 "timestamping does nothing in combination
#     with -O", 即 -N 与 -O 同用时时间戳判定失效, 等于每次全量下载 (17KB, 可忽略)
#   * 下载到临时文件 → 解除可能存在的 immutable(chattr +i) → 原子替换
#     (原子 mv 让运行中的旧脚本继续读旧 inode, 不会被半截写入搞坏)
#   * 失败时打印 wget 真实错误 (不再 2>/dev/null 吞掉, 便于排障)
# ============================================================

# 通用: url → 临时文件 → 解 immutable → 原子 install 到 dest
# stdout: 失败时输出错误摘要, 成功时为空; 返回码 0=成功
_SelfUpdateInstall() {
    _sui_dest="$1"; _sui_url="$2"
    _sui_tmp=$(mktemp 2>/dev/null) || _sui_tmp="${TMPDIR:-/tmp}/nodeagent.$$"
    if ! _sui_err=$(wget --timeout=30 --tries=1 -O "$_sui_tmp" "$_sui_url" 2>&1); then
        rm -f "$_sui_tmp"
        printf '%s' "$_sui_err" | tr '\n' ' ' | sed 's/  */ /g'
        return 1
    fi
    # 若 dest 被 chattr +i 锁定 → 写入会 EPERM "Operation not permitted"
    # 对普通文件 chattr -i 是无害空操作, 故无条件尝试 (fs 不支持属性时静默忽略)
    if command -v chattr >/dev/null 2>&1; then
        chattr -i "$_sui_dest" 2>/dev/null || true
    fi
    chmod +x "$_sui_tmp" 2>/dev/null || true
    if mv -f "$_sui_tmp" "$_sui_dest" 2>/dev/null; then
        return 0
    fi
    # 兜底: 原子 mv 失败 (dest 只读 / 跨文件系统等) → 直接覆盖同 inode
    if cat "$_sui_tmp" > "$_sui_dest" 2>/dev/null; then
        chmod +x "$_sui_dest" 2>/dev/null || true
        rm -f "$_sui_tmp"; return 0
    fi
    rm -f "$_sui_tmp"
    echo "写入失败 (immutable 未解除或权限不足): $_sui_dest"
    return 1
}

SelfUpdate() {
    [ -z "${NODEHUB_URL:-}" ] && return 0

    self_path="$(readlink -f "$0")"

    log debug "检查自更新: ${NODEHUB_URL}/nodeAgent.sh"
    if _su_msg=$(_SelfUpdateInstall "$self_path" "${NODEHUB_URL}/nodeAgent.sh"); then
        log info "自更新完成: ${self_path}"
    else
        log warn "自更新失败: ${NODEHUB_URL}/nodeAgent.sh — ${_su_msg}"
    fi

    # 同步更新 nodeMonitor.sh (每分钟调度器)
    if _su_msg=$(_SelfUpdateInstall ~/nodeMonitor.sh "${NODEHUB_URL}/nodeMonitor.sh"); then
        log debug "nodeMonitor.sh 已同步检查"
    else
        log warn "nodeMonitor.sh 同步失败 — ${_su_msg}"
    fi
}

# ============================================================
# SSL 证书同步 — 每日一次, 从面板拉取最新 root_domain 证书到 /etc/ssl
# 依赖: jq (proxyInstall.sh 安装基线), /etc/ssl 写权限 (root)
# 调度: 仅在每天 03 点执行 (nodeAgent.sh 由 cron 每小时触发)
# 生效: 检测到 .key / .pem 任一被实际更新 → reload nginx + 重启 xray
# ============================================================
# ============================================================
# _Sha256File — 文件内容指纹 (sha256, 回退 md5/cksum);
#   不存在 → 输出空串 (调用方据此识别"首次新增"); 读失败 → 输出 "ERR:<size>:<mtime>" 兜底。
#   始终返回 0 (set -e 下 `var=$(...)` 赋值安全)。
#   SyncSSL 用它对比证书下载前后的【内容】是否真正变化:
#   只看 mtime 时, 若远程仅重写时间戳而内容未变 (如面板每日 touch 同一证书),
#   会误判为"已更新" → 每天无谓重启 xray。改用内容 hash: 仅当 .key/.pem 内容真正变化才重启。
# ============================================================
_Sha256File() {
    # 文件不存在 → 输出空串 (调用方据此识别"首次新增"场景); 始终返回 0 (set -e 安全)
    [ -f "$1" ] || return 0
    # 文件存在: 计算内容指纹, 优先 sha256 → md5 → cksum (同次调用 before/after 用同一算法, 不影响对比)
    if command -v sha256sum >/dev/null 2>&1; then
        _sh_out=$(sha256sum "$1" 2>/dev/null) || _sh_out=""
    elif command -v md5sum >/dev/null 2>&1; then
        _sh_out=$(md5sum "$1" 2>/dev/null) || _sh_out=""
    else
        _sh_out=$(cksum "$1" 2>/dev/null | awk '{print $1"-"$2}') || _sh_out=""
    fi
    # `|| _sh_out=""` 使哈希命令失败 (如文件被并发删除/权限异常) 时落入下方
    # size:mtime 兜底分支, 而不是被 set -e 放大为整个 nodeAgent 退出 —
    # 否则兜底分支永远不可达 (死代码), "始终返回 0" 的承诺不成立。
    # 正常: sha256/md5 输出 "<hash>  <path>", 取首字段; cksum 分支已是 "crc-size" (无空格, 取整串)。
    # 读失败 (_sh_out 为空) → 用 size:mtime 兜底: 避免"前后两次都读失败=都空串"被误判为
    # "内容未变"而漏掉真实更新 (证书真变时 size/mtime 必变, 仍能触发 before != after → 重启)。
    if [ -n "$_sh_out" ]; then
        printf '%s' "${_sh_out%% *}"
    else
        printf 'ERR:%s' "$(stat -c '%s:%Y' "$1" 2>/dev/null || echo '?')"
    fi
    return 0
}

# ============================================================
# RestartXrayWithHealthCheck — 重启 xray 并做健康验证
#
# 为什么需要这个函数 (历史 bug, 真实发生过静默停机):
#   xray (Xray-core) 不支持 SIGHUP 热重载 —— 收到 SIGHUP 会直接退出 (与 nginx 不同)。
#   早期 xray.service 错误配置了 ExecReload=/bin/kill -HUP $MAINPID, 于是
#   `systemctl reload xray` 实际是把 xray 杀死; 而 systemctl reload 的退出码只反映
#   "systemd 是否成功执行了 ExecReload 这条命令" (kill 本身恒返回 0), 并不反映服务
#   是否真的在运行。因此旧的 `if systemctl reload xray; then ... else 回退 restart fi`
#   永远走 then 分支, 回退 restart 是死代码 —— xray 被 reload 杀死后无人拉起, 静默停机。
#
# 正确做法:
#   证书每天才更新一次, 秒级断连完全可接受。直接 restart 加载新证书, 不再用 reload。
#   restart 后等待数秒, 用 is-active (+ 端口监听兜底) 确认确实起来了; 任一失败 →
#   log error (error 等级会自动推送 Telegram, 解决 "静默停机无人知晓" 的问题)。
#
# 容错/幂等:
#   * 无 systemctl 或未安装 xray.service → debug 记录后静默返回 (不阻断调用方)
#   * restart 失败 / 健康验证失败 → log error 并返回非 0
#   * 调用方建议用 `RestartXrayWithHealthCheck N || true` 包裹, 避免在 set -e 下放大退出
# 参数: $1 = restart 后等待秒数 (默认 3)
# 返回: 0 = 已重启且健康 (或本机无 xray 而跳过); 非 0 = restart/健康验证失败
# ============================================================
RestartXrayWithHealthCheck() {
    _rx_wait="${1:-3}"

    # 前置依赖: systemctl 存在 + xray.service 已安装; 缺一则静默跳过 (不阻断调用方)
    command -v systemctl >/dev/null 2>&1 \
        || { log debug "RestartXray: systemctl 不存在, 跳过"; return 0; }
    systemctl list-unit-files 2>/dev/null | grep -q '^xray\.service' \
        || { log debug "RestartXray: xray.service 未安装, 跳过"; return 0; }

    # 直接 restart —— 不用 reload: xray 不支持 SIGHUP, reload 等同杀进程
    if ! systemctl restart xray 2>/dev/null; then
        log error "RestartXray: systemctl restart xray 失败 —— 请检查 xray.service / config.json / 证书格式"
        return 1
    fi
    log info "RestartXray: xray 已 restart, 等待 ${_rx_wait}s 做健康验证"

    # 轮询 is-active (sleep 是 shell 内置命令, set -e 下安全; 不会触发退出)
    _i=0
    while [ "$_i" -lt "$_rx_wait" ]; do
        sleep 1
        _i=$((_i + 1))
        [ "$(systemctl is-active xray 2>/dev/null)" = "active" ] && break
    done

    # 健康验证 1: is-active == active
    if [ "$(systemctl is-active xray 2>/dev/null)" = "active" ]; then
        log info "RestartXray: 健康验证通过 (active, PID=$(systemctl show -p MainPID --value xray 2>/dev/null || echo '?'))"
        return 0
    fi

    # 健康验证 2 (兜底): is-active 偶有滞后, 再用端口监听确认
    if command -v ss >/dev/null 2>&1 && ss -tlnp 2>/dev/null | grep -q xray; then
        log info "RestartXray: is-active 暂未刷新, 但端口监听正常, 视为健康"
        return 0
    fi

    log error "RestartXray: 健康验证失败 (is-active 非 active 且无端口监听) —— xray 可能未起来, 请人工介入"
    return 1
}

SyncSSL() {
    [ -z "${NODEHUB_URL:-}" ] && return 0

    # 1) 每日只在 03 点执行一次 — nodeAgent.sh 由 cron 每小时触发
    [ "$(date '+%H')" = "03" ] || return 0

    # 2) 读取 root_domain — 与 proxyInstall.sh:1236 一致
    if [ ! -f "${HOME}/node.json" ]; then
        log warn "SyncSSL: ~/node.json 不存在, 跳过"
        return 0
    fi
    if ! command -v jq >/dev/null 2>&1; then
        log warn "SyncSSL: jq 不可用, 跳过"
        return 0
    fi
    # jq 解析失败 (如 node.json 临时损坏) 时 || true 防止 set -e 放大为脚本退出
    # 解析失败 → _root_domain 为空 → 落入下方 -z 检查的 warn 分支
    _root_domain=$(jq -r '.root_domain // empty' "${HOME}/node.json" 2>/dev/null || true)
    [ -z "$_root_domain" ] && { log warn "SyncSSL: root_domain 为空或 node.json 解析失败, 跳过"; return 0; }

    # 3) 准备目录与文件路径
    mkdir -p /etc/ssl
    _key_file="/etc/ssl/${_root_domain}.key"
    _pem_file="/etc/ssl/${_root_domain}.pem"
    _updated=0

    log info "SyncSSL: 开始同步 ${_root_domain} 证书"

    # 4) 原子同步 — 下载到临时目录, 全部校验通过后才一次性落盘 /etc/ssl。
    #    不能分两次直接 wget -P /etc/ssl 覆盖: 若 .key 成功而 .pem 下载失败(节点网络
    #    不稳并非小概率), 会留下 "新 key + 旧 pem" 的不一致中间态 — 本次 return 0
    #    不 reload, 但磁盘状态已脏; 在下次 03:00 自愈前(最长约 24h), 任何重启
    #    (Restart=always 崩溃拉起 / 内核升级 reboot / 人工运维)都会加载到配对错误的
    #    证书 → TLS 握手失败。范式镜像 scripts/auto-renew-ssl.sh::RenewDomain。
    _ssl_tmp=$(mktemp -d 2>/dev/null) || { log warn "SyncSSL: 创建临时目录失败, 跳过"; return 0; }
    if ! wget --timeout=30 --tries=1 -O "${_ssl_tmp}/${_root_domain}.key" \
            "${NODEHUB_URL}/ssl/${_root_domain}.key" 2>/dev/null; then
        log warn "SyncSSL: ${_root_domain}.key 下载失败"
        rm -rf "$_ssl_tmp"; return 0
    fi
    if ! wget --timeout=30 --tries=1 -O "${_ssl_tmp}/${_root_domain}.pem" \
            "${NODEHUB_URL}/ssl/${_root_domain}.pem" 2>/dev/null; then
        log warn "SyncSSL: ${_root_domain}.pem 下载失败"
        rm -rf "$_ssl_tmp"; return 0
    fi

    # 5) 格式校验 — 镜像 proxyInstall.sh Step1_5_DownloadSSL
    if ! grep -q 'BEGIN CERTIFICATE' "${_ssl_tmp}/${_root_domain}.pem" 2>/dev/null; then
        log error "SyncSSL: ${_root_domain}.pem 不含 CERTIFICATE — 源文件可能损坏, 保持旧证书"
        rm -rf "$_ssl_tmp"; return 0
    fi
    if ! grep -q 'PRIVATE KEY' "${_ssl_tmp}/${_root_domain}.key" 2>/dev/null; then
        log error "SyncSSL: ${_root_domain}.key 不含 PRIVATE KEY — 源文件可能损坏, 保持旧证书"
        rm -rf "$_ssl_tmp"; return 0
    fi

    # 6) 配对校验 (openssl 可用时) — 证书公钥 ↔ 私钥公钥必须一致;
    #    只查文件头不查配对, 会漏掉 "新 key + 旧 pem" 这类半更新
    if command -v openssl >/dev/null 2>&1; then
        _cpk=$(openssl x509 -in "${_ssl_tmp}/${_root_domain}.pem" -pubkey -noout 2>/dev/null | openssl md5 2>/dev/null)
        _kpk=$(openssl pkey -in "${_ssl_tmp}/${_root_domain}.key" -pubout 2>/dev/null | openssl md5 2>/dev/null)
        if [ -z "$_cpk" ] || [ "$_cpk" != "$_kpk" ]; then
            log error "SyncSSL: ${_root_domain} 证书与私钥不配对 — 源文件可能损坏, 保持旧证书"
            rm -rf "$_ssl_tmp"; return 0
        fi
    fi

    # 7) 内容对比 (sha256, 非 mtime) — 仅当 key/pem 任一内容真正变化才部署 + 触发重启;
    #    远程仅重写时间戳/内容未变时不误判为已更新 (避免每天无谓重启 xray)
    _key_hash_before=$(_Sha256File "$_key_file")
    _pem_hash_before=$(_Sha256File "$_pem_file")
    _key_hash_after=$(_Sha256File "${_ssl_tmp}/${_root_domain}.key")
    _pem_hash_after=$(_Sha256File "${_ssl_tmp}/${_root_domain}.pem")
    if [ "$_key_hash_before" = "$_key_hash_after" ] && [ "$_pem_hash_before" = "$_pem_hash_after" ]; then
        log info "SyncSSL: ${_root_domain} 证书内容无变化, 保持现状"
        rm -rf "$_ssl_tmp"; return 0
    fi

    # 8) 成对原子部署 — 同目录先写 .new 临时文件, key/pem 双文件就绪后依次 mv
    #    (rename, 原子) 生效; 第二个 mv 失败时用旧 key 备份原子回滚 — 磁盘上
    #    永远只有成对证书 (直接 install 覆盖生效路径, 半途失败会留下
    #    "新 key + 旧 pem" 错配对或截断旧文件, 最长挂 24h, 期间任何重启都
    #    会加载错配证书 → TLS 握手失败、节点下线)
    _key_new="${_key_file}.new"
    _pem_new="${_pem_file}.new"
    if ! install -m 0600 "${_ssl_tmp}/${_root_domain}.key" "$_key_new" 2>/dev/null; then
        log error "SyncSSL: 写入 ${_key_new} 失败, 保持旧证书"
        rm -rf "$_ssl_tmp"; return 0
    fi
    if ! install -m 0644 "${_ssl_tmp}/${_root_domain}.pem" "$_pem_new" 2>/dev/null; then
        log error "SyncSSL: 写入 ${_pem_new} 失败, 保持旧证书"
        rm -f "$_key_new"; rm -rf "$_ssl_tmp"; return 0
    fi
    # 旧 key 备份 (供第二个 mv 失败时原子回滚); 备份失败则放弃本次部署
    _had_key=0
    [ -f "$_key_file" ] && _had_key=1
    if [ "$_had_key" = 1 ] && ! cp -fp "$_key_file" "${_ssl_tmp}/old.key" 2>/dev/null; then
        log error "SyncSSL: 备份 ${_key_file} 失败, 保持旧证书"
        rm -f "$_key_new" "$_pem_new"; rm -rf "$_ssl_tmp"; return 0
    fi
    if ! mv -f "$_key_new" "$_key_file" 2>/dev/null; then
        log error "SyncSSL: 替换 ${_key_file} 失败, 保持旧证书"
        rm -f "$_key_new" "$_pem_new"; rm -rf "$_ssl_tmp"; return 0
    fi
    if ! mv -f "$_pem_new" "$_pem_file" 2>/dev/null; then
        log error "SyncSSL: 替换 ${_pem_file} 失败, 回滚 ${_key_file}"
        rm -f "$_pem_new"
        if [ "$_had_key" = 1 ]; then
            mv -f "${_ssl_tmp}/old.key" "$_key_file" 2>/dev/null \
                || log error "SyncSSL: ${_key_file} 回滚失败 — 磁盘可能残留新 key+旧 pem, 请人工检查修复后再重启"
        else
            rm -f "$_key_file"
        fi
        rm -rf "$_ssl_tmp"; return 0
    fi
    rm -rf "$_ssl_tmp"
    _updated=1
    log info "SyncSSL: ${_root_domain} 证书已成对原子更新 (key/pem 配对校验通过)"

    # 9) 全部通过
    log info "SyncSSL: ${_root_domain} 证书同步完成 (updated=${_updated})"

    # 10) 检测到更新 → reload nginx + 重启 xray, 让新证书生效
    if [ "$_updated" = "1" ]; then
        log info "SyncSSL: 检测到证书更新, 重载服务"

        # nginx: 先 -t 校验配置, 再 -s reload (graceful, 不断连)
        if command -v nginx >/dev/null 2>&1; then
            if nginx -t 2>/dev/null; then
                if nginx -s reload 2>/dev/null; then
                    log info "SyncSSL: nginx 已 reload"
                else
                    log warn "SyncSSL: nginx reload 失败"
                fi
            else
                log warn "SyncSSL: nginx -t 配置校验失败, 跳过 reload"
            fi
        else
            log debug "SyncSSL: nginx 未安装, 跳过 reload"
        fi

        # xray: 不支持 SIGHUP 热重载 (收到 SIGHUP 会直接退出), reload 等同杀进程;
        # 且 `systemctl reload` 退出码恒为 0 (只反映 kill 命令成功, 不反映服务存活),
        # 旧的 "reload 失败回退 restart" 判断永不触发 (死代码)。改为直接 restart +
        # 健康验证, 失败由 log error 上报 Telegram。秒级断连可接受 (证书每天才更新一次)。
        # 详细背景见 RestartXrayWithHealthCheck 函数注释。
        # `|| true`: 健康验证失败时也不放大为 set -e 退出 (告警已在函数内发出)。
        RestartXrayWithHealthCheck 3 || true
    fi
}

# ============================================================
# NODE_PORT 大陆 tcping 被墙检测 + 结果推送 — 每周期一次 (小时)
#
# 背景: stat_client 三网丢包对双栈节点优先走 IPv6, 用户实际连的是
#   IPv4:PORT —— v6 通不代表业务端口可达. 本检测直接对 <node_ip:node_port>
#   做大陆方向 TCP 握手测试 (借 tcp.ping.pe 三网+厂商探测点, 海外对照),
#   与用户链路同构, 作为 ServerStatus 侧被墙判定的主数据源
#   (丢包率为辅, 两判并集; 详见 nodeHub plans/tcping-check.md).
#
# 实现 (must: 复用 tcping 测试, 避免代码混乱):
#   探测逻辑集中在 ${NODEHUB_URL}/tcpingCheck.py (单文件 Python3 原生库模块,
#   与 proxyDiagnose.py NW10 / ServerStatus tcping_client.py 同源同步):
#     1. 每周期从 ${NODEHUB_URL} 下载 (wget -N, 变更才拉), 完整性双重校验
#        (非空 + python 编译通过) 后以 --xcheck auto 运行 (~1-3 分钟, timeout 兜底);
#     2. 结果 JSON 解析 (jq):
#          status      blocked(大陆组全断+海外正常) / partial / unreachable / ok
#                      / not_listening(纯 UDP 端口, 不判被墙) / error(探测服务异常)
#          block_level 端口级(port) / IP级(ip) / unknown / none —— 交叉验证:
#                      本机随机开临时端口再测一轮 (仅节点端能做), 区分
#                      【仅端口被墙(换端口可救)】vs【IP 整段被墙(换端口无效)】(must)
#     3. 结果推送 ServerStatus-Rust-Moniter POST /api/v1/status/tcping (Bearer 鉴权;
#          地址/密钥取 ~/.env MONITOR_URL / MONITOR_KEY; 通过 stat_user (md5(IP) 契约,
#          见 plans/stat-ip-identity.md) 或 ip 匹配节点; TCPING_PUSH=0 可关闭);
#     4. 被墙处置 (换端口重装等) 不在节点端执行 (must: 处置决策与执行集中在
#          远程面板, 基于推送数据统一下发; 节点端检测/推送/通知后即收工 —
#          classify() 单组全断即判 blocked, 若本地据此自动重装, 单运营商
#          探测点抖动即可触发破坏性误重装, 故移除本地换端口自愈);
#     5. Telegram 通知仅在【被墙状态迁移】时发送一次 (非 blocked→blocked
#          各级别 / blocked→ok 恢复), 不每小时刷屏; 检测流程内部日志一律
#          info/debug 级 — 不经 log warn/error 通道发 TG (portcheck 节流桶兜底).
#
# 开关 / 调参 (~/.env):
#   NODE_TCPING_CHECK=0         关闭整个检测 (默认开; 旧名 NODE_PORT_BLOCK_CHECK=0 兼容)
#   NODE_TCPING_XCHECK=0        关闭交叉验证 (block_level 恒 unknown → 面板无端口级/IP级分级依据)
#   TCPING_PUSH=0               关闭结果推送 (默认开 — must: 运行完上报 ServerStatus)
#   MONITOR_URL=https://monitor.freessr.bid:8443  推送 API 地址 (monitor FastAPI, Bearer 鉴权;
#                               must: 强制 https:// — 非 https 门禁拒推 + TG 告警,
#                               Bearer 全权密钥禁止明文 HTTP 传输)
#   MONITOR_KEY=ssr_live_...   推送 Bearer 密钥 (monitor [api.tokens]); 两者为推送必配,
#                               未配置时不推送 (info 日志提示, 本地检测/通知不受影响)
#   MONITOR_CA=/path/ca.pem   推送 TLS 校验的显式 CA/pin (可选加固; 缺省走系统信任库
#                               标准验证 — monitor 已服务公网 CA 证书 *.freessr.bid)
#   NODEHUB_URL                  资源下载地址 (自更新/tcpingCheck/监控 CA); 非 https:// 时
#                               warn+TG 告警 (无 scheme 自动补全, 显式 http:// 仅告警)
#
# 状态: ~/nodeAgent.portcheck.state (key=value 行)
#   date/attempts   探测服务 (tcp.ping.pe) 连续异常止损 — 当日 ≥3 次则当日收工
#   last_status     上次主测状态 (迁移通知判定)
#   last_notified_level 上次已通知的被墙级别 (port/ip/unknown; 防重复通知)
#   last_push_gate  上次推送安全门禁拦截原因 (空 = 通过; 状态迁移时 TG 告警一次)
# 历史: ~/nodeAgent.tcping.log   每周期检测结果一行 (排障用, 自行轮转)
# ============================================================

# ---- 检测状态读写 (~/nodeAgent.portcheck.state, key=value 行) ----
_PortCheckStateGet() {  # <key> → 输出值 (空 = 未设置); 文件不存在输出空, 恒返回 0
    grep -E "^$1=" ~/nodeAgent.portcheck.state 2>/dev/null | tail -1 | sed "s/^$1=//"
    return 0
}

_PortCheckStateSet() {  # <key> <value> — 原子替换 (先写临时文件再 mv)
    _pcs_k="$1"; _pcs_v="$2"
    _pcs_f=~/nodeAgent.portcheck.state
    _pcs_t="${_pcs_f}.tmp.$$"
    grep -v "^${_pcs_k}=" "$_pcs_f" 2>/dev/null > "$_pcs_t" || true
    printf '%s=%s\n' "$_pcs_k" "$_pcs_v" >> "$_pcs_t"
    mv -f "$_pcs_t" "$_pcs_f" 2>/dev/null || true
    return 0
}

# ---- 检测 TG 通知 (专用节流桶 portcheck, 不与 log 等级混用) ----
_TcpingNotify() {  # <正文>
    NotifyTG "portcheck" "🚨 [NodeHub] ${_SCRIPT_NAME} — 端口被墙检测 (tcping)
节点ID: ${node_id:-${NODE_ID:-N/A}}
IP: $(_TgNodeIp)
时间: $(date '+%Y-%m-%d %H:%M:%S')
$1"
}

# ---- 检测结果推送 ServerStatus-Rust-Moniter (POST /api/v1/status/tcping) ----
# 唯一路径 (稳定契约, 见 ServerStatus-Rust-Moniter docs/BLOCK_API.md):
#   * 地址:  ${MONITOR_URL}/api/v1/status/tcping  (~/.env MONITOR_URL)
#   * 鉴权: Authorization: Bearer ${MONITOR_KEY}  (~/.env MONITOR_KEY —
#     monitor [api.tokens] 台账 token, 有效即全权, 见 docs/AUTH.md)
#   * body: {"report": <tcpingCheck.py 输出>} — 不携带 token/node_id 字段;
#     节点匹配走 report 内 stat_user (md5(IP) 契约) > ip
#   * 响应 {"ok":true,...}; 同节点 60s 内重复上报去重 (deduped=true 亦为成功)
#   * TLS (must: 全权 Bearer 密钥只经 https 验证链路外发, 不 -k 盲信任意证书):
#     monitor 8443 服务公网 CA 证书 (*.freessr.bid, Let's Encrypt, 自动续期) →
#     缺省走系统信任库标准验证 (curl/wget 默认行为); MONITOR_CA 显式配置时以
#     --cacert/--ca-certificate 指定 CA 做私有 pin (可选加固, 无全网分发依赖).
#     MONITOR_URL 非 https:// / 推送时证书校验失败 (证书无法验证/疑似中间人) →
#     安全门禁拒推 (本地检测/通知不受影响), 门禁状态迁移时 TG 告警一次
#     (state: last_push_gate; 推送成功后自动清除并通知恢复)
#     (2026-09-28: 内部 CA (issuer CN=ca-CN) + ${NODEHUB_URL}/certs/monitor-ca.pem
#      每周期分发链路下线 — 单点漏配曾致 fleet 断推 5 天, monitor 已换公网证书)
# 旧 /ingest/tcping body-token 垫片已删除 (2026-09-16): 共享 token 随脚本分发到
#   每台节点等于公开, 持脚本者可伪造任意节点上报 (监控侧 token 亦已轮换作废);
#   必须逐节点配置 MONITOR_URL/MONITOR_KEY, 未配置时直接跳过推送, 不再回退。
# 开关: TCPING_PUSH=0 整体关闭推送 (本地检测/通知不受影响)
# ---- 监控 CA 解析 (仅 MONITOR_CA 显式 pin 时使用; 2026-09-28 起缺省标准验证) ----
# monitor 已服务公网 CA 证书 → 缺省不加 --cacert 走系统信任库; 仅当 ~/.env 显式
#   配置 MONITOR_CA (须可读且首行 PEM 头) 时输出路径作私有 pin (加固可选项).
#   历史: 内部 CA (issuer CN=ca-CN) + ${NODEHUB_URL}/certs/monitor-ca.pem 每周期
#   wget 分发链路已下线 (单点漏配曾致 fleet 断推 5 天, 见 plans/tcping-check.md);
#   /tmp/monitor-ca.pem 信任锚随之下线 (TcpingPortCheck 每周期清理遗留).
# 输出: pin CA 文件路径; 无输出 = 无 pin (调用方走标准验证, 不再作为门禁条件)
_MonitorCaFile() {
    [ -z "${MONITOR_CA:-}" ] && return 0
    if [ -r "${MONITOR_CA}" ] \
       && [ "$(head -n 1 "${MONITOR_CA}" 2>/dev/null)" = "-----BEGIN CERTIFICATE-----" ]; then
        printf '%s\n' "${MONITOR_CA}"
    fi
    return 0
}

_TcpingPushOnce() {  # $1 = report JSON (单行); return 0=成功 1=一般失败(网络/响应异常)
                     #                        2=TLS 证书校验失败 (调用方走门禁告警, 不重试)
    # 门禁兜底 (防未来新增调用方绕过): 仅 https 才外发 Bearer 密钥
    case "$MONITOR_URL" in
        https://*) ;;
        *)  return 1 ;;
    esac
    _tp_ca=$(_MonitorCaFile)   # 空 = 系统信任库标准验证; 非空 = MONITOR_CA pin
    _tp_url="${MONITOR_URL%/}/api/v1/status/tcping"
    _tp_body=$(printf '{"report":%s}' "$1")
    _tp_out=""
    _tp_rc=0
    if command -v curl >/dev/null 2>&1; then
        if [ -n "$_tp_ca" ]; then
            _tp_out=$(curl -sS -m 20 --cacert "$_tp_ca" \
                -H 'Content-Type: application/json' \
                -H "Authorization: Bearer ${MONITOR_KEY}" \
                -d "$_tp_body" "$_tp_url" 2>/dev/null) || _tp_rc=$?
        else
            _tp_out=$(curl -sS -m 20 \
                -H 'Content-Type: application/json' \
                -H "Authorization: Bearer ${MONITOR_KEY}" \
                -d "$_tp_body" "$_tp_url" 2>/dev/null) || _tp_rc=$?
        fi
        # TLS 证书校验类失败 (密钥未外发, 安全侧失败 — 须让人知道, 不能只留 info 日志):
        #   51=证书与主机名不符 60=证书无法由信任库/pin CA 认证 (证书异常/疑似中间人)
        #   77=pin CA 文件读取/内容问题 (仅 MONITOR_CA 配置时出现)
        case "$_tp_rc" in 51|60|77) return 2 ;; esac
    elif command -v wget >/dev/null 2>&1; then
        if [ -n "$_tp_ca" ]; then
            _tp_out=$(wget -qO- -T 20 --ca-certificate="$_tp_ca" \
                --header='Content-Type: application/json' \
                --header="Authorization: Bearer ${MONITOR_KEY}" \
                --post-data="$_tp_body" "$_tp_url" 2>/dev/null) || _tp_rc=$?
        else
            _tp_out=$(wget -qO- -T 20 \
                --header='Content-Type: application/json' \
                --header="Authorization: Bearer ${MONITOR_KEY}" \
                --post-data="$_tp_body" "$_tp_url" 2>/dev/null) || _tp_rc=$?
        fi
        case "$_tp_rc" in 5) return 2 ;; esac   # GNU wget: 5=SSL 证书校验失败
    else
        return 1
    fi
    case "$_tp_out" in
        *'"ok":true'*) return 0 ;;
        '') return 1 ;;
        *)  log debug "tcping 推送响应异常 (${_tp_url}): $(printf '%s' "$_tp_out" | head -c 160)"
            return 1 ;;
    esac
}

# ---- TLS 证书校验失败处置 (_TcpingPushOnce 返回 2 时调用) ----
# monitor 证书无法验证 (公网 CA 验证失败 / MONITOR_CA pin 不匹配) = 证书异常/
# 过期未续/疑似中间人: 密钥未外发 (安全), 但持续静默失败会让面板数据悄悄变陈旧
# (>26h 后退回纯丢包判定) — 与前置门禁同口径走 last_push_gate 状态迁移告警
# (一次), 下次推送成功时自动清除并通知恢复
_TcpingTlsGate() {
    _tpg_pin=""
    [ -n "${MONITOR_CA:-}" ] && _tpg_pin=" / 与 MONITOR_CA pin 不匹配"
    _tpg_reason="TLS 证书校验失败 (monitor 证书无法通过公网 CA 验证${_tpg_pin} — 证书异常/过期未续/疑似中间人) — 已拒绝外发密钥"
    log info "tcping 推送安全门禁: ${_tpg_reason} — 本周期跳过推送 (确定性失败不重试, 消除后自动恢复)"
    if [ "$(_PortCheckStateGet last_push_gate)" != "$_tpg_reason" ]; then
        _PortCheckStateSet last_push_gate "$_tpg_reason"
        _TcpingNotify "⚠️ tcping 推送被安全门禁暂停 (需人工处理)
■ 原因: ${_tpg_reason}
■ 影响: 面板收不到本节点 tcping 被墙数据 (本地检测/TG 通知不受影响), 原因消除后自动恢复
■ 处置: 核对 monitor (${MONITOR_URL:-}) 证书链 (公网 CA 签发且未过期 / MONITOR_CA pin 与证书同源); 排除链路劫持 (换网络/直连复核); 密钥未外发, 无需轮换"
    fi
    return 0
}

_TcpingPush() {  # $1 = report JSON; 一般失败 5s 后重试一次 (网络抖动容错);
                 #                TLS 证书校验失败为确定性失败, 不重试 (走门禁告警)
    [ "${TCPING_PUSH:-1}" = "0" ] && return 1
    if [ -z "${MONITOR_URL:-}" ] || [ -z "${MONITOR_KEY:-}" ]; then
        log info "tcping 推送: MONITOR_URL/MONITOR_KEY 未配置, 跳过推送 (仅本地检测/通知; 配置后下周期自动生效)"
        return 0
    fi
    # ── 安全门禁 (must): MONITOR_KEY 为全权密钥, 只经 https TLS 外发 —
    #    ① MONITOR_URL 强制 https:// (curl/wget 对无 scheme URL 默认按明文
    #    HTTP 处理, Bearer 密钥会裸奔上链路); ② 证书校验走公网 CA 标准验证
    #    (缺省, 无分发依赖) 或 MONITOR_CA pin (显式配置), 校验失败由
    #    _TcpingTlsGate 处置. 拦截 → 本周期跳过推送 (本地检测/迁移通知不受
    #    影响), 门禁状态迁移时 TG 告警一次 (state: last_push_gate,
    #    与 last_status 迁移通知同口径, 防每小时刷屏)
    _tpg_reason=""
    case "$MONITOR_URL" in
        https://*) ;;
        *)  _tpg_reason="MONITOR_URL 非 https:// (${MONITOR_URL}) — Bearer 密钥禁止明文 HTTP 传输" ;;
    esac
    # 显式配了 MONITOR_CA pin 但文件不可用 → 拒推 (拒绝静默降级为非 pin 验证;
    #   未配 MONITOR_CA 的缺省场景不设此门禁 — 公网 CA 标准验证, 无分发依赖)
    if [ -z "$_tpg_reason" ] && [ -n "${MONITOR_CA:-}" ] && [ -z "$(_MonitorCaFile)" ]; then
        _tpg_reason="MONITOR_CA 不可用 (文件不存在/不可读/非 PEM 证书): ${MONITOR_CA} — 拒绝降级外发密钥"
    fi
    if [ -n "$_tpg_reason" ]; then
        log info "tcping 推送安全门禁: ${_tpg_reason} — 本周期跳过推送 (消除后自动恢复)"
        if [ "$(_PortCheckStateGet last_push_gate)" != "$_tpg_reason" ]; then
            _PortCheckStateSet last_push_gate "$_tpg_reason"
            _TcpingNotify "⚠️ tcping 推送被安全门禁暂停 (需人工处理)
■ 原因: ${_tpg_reason}
■ 影响: 面板收不到本节点 tcping 被墙数据 (本地检测/TG 通知不受影响), 原因消除后自动恢复
■ 处置: ~/.env MONITOR_URL 必须以 https:// 开头; MONITOR_CA pin 需为可读 PEM 证书文件 (无需 pin 可移除该配置走标准验证)"
        fi
        return 0
    fi
    # ── 推送: _TcpingPushOnce 0=成功 / 1=一般失败 (5s 后重试一次) / 2=TLS 证书
    #    校验失败 (确定性失败不重试 — 走门禁告警; 2026-09-20 复审 fix: 此前证书
    #    校验失败与普通网络失败混在一起只留 info 日志, 与 §5 文档承诺的 TG 告警不符) ──
    _tpr=1
    _TcpingPushOnce "$1" && _tpr=0 || _tpr=$?
    if [ "$_tpr" -eq 2 ]; then
        _TcpingTlsGate
        return 0
    fi
    if [ "$_tpr" -ne 0 ]; then
        sleep 5
        _TcpingPushOnce "$1" && _tpr=0 || _tpr=$?
        if [ "$_tpr" -eq 2 ]; then
            _TcpingTlsGate
            return 0
        fi
    fi
    if [ "$_tpr" -eq 0 ]; then
        # 门禁恢复判定放在「推送真正成功」之后 (而非前置门禁通过即清): 前置通过
        # ≠ 推送已恢复 (TLS/网络仍可能失败), 仅成功时清除+通知, 防 告警↔恢复 反转刷屏
        if [ -n "$(_PortCheckStateGet last_push_gate)" ]; then
            _PortCheckStateSet last_push_gate ""
            _TcpingNotify "✅ tcping 推送门禁恢复: 此前拦截原因已消除, 推送继续 (monitor 侧数据自本周期起恢复)"
        fi
        return 0
    fi
    return 1
}

# ---- 检测结果摘要 (TG 通知正文用, 从 report JSON 提取逐网状态) ----
_TcpingGroupsLine() {  # $1 = report JSON
    printf '%s' "$1" | jq -r '
        [["电信",.groups.ct],["联通",.groups.cu],["移动",.groups.cm],["厂商",.groups.vendor],["海外",.groups.os]]
        | map(select(.[1] != null))
        | map(if .[1].total == 0 then "\(.[0])·"
              else "\(.[0])\(.[1].ok * 100 / .[1].total | floor | if . >= 100 then "✓" elif . > 0 then "△" else "✗" end)"
                   + "(\(.[1].ok)/\(.[1].total))" end)
        | join(" ")' 2>/dev/null || echo ""
}

# ============================================================
# 主检测流程 — 每周期 (小时) 一次
# ============================================================
TcpingPortCheck() {
    # 总开关 (NODE_TCPING_CHECK 新名; NODE_PORT_BLOCK_CHECK=0 旧名兼容关闭)
    [ "${NODE_TCPING_CHECK:-1}" = "0" ] && return 0
    [ "${NODE_PORT_BLOCK_CHECK:-1}" = "0" ] && return 0

    # 前置依赖: python3 (探测模块) + jq (解析) + wget (下载) + 已安装节点
    if ! command -v python3 >/dev/null 2>&1; then
        log info "tcping 检测: python3 不可用, 跳过 (探测模块需要 python3)"
        return 0
    fi
    if ! command -v jq >/dev/null 2>&1; then
        log info "tcping 检测: jq 不可用, 跳过"
        return 0
    fi
    if ! command -v wget >/dev/null 2>&1; then
        log info "tcping 检测: wget 不可用, 跳过"
        return 0
    fi
    if [ ! -f ~/node.json ]; then
        log debug "tcping 检测: ~/node.json 不存在 (节点未安装?), 跳过"
        return 0
    fi
    if [ -z "${NODEHUB_URL:-}" ]; then
        log debug "tcping 检测: NODEHUB_URL 未设置, 跳过"
        return 0
    fi

    # ── 探测服务异常止损: 当日连续 3 次 service 错误 → 当日收工 (不空转压探测服务) ──
    _tpc_today=$(date '+%Y%m%d')
    _tpc_sdate=$(_PortCheckStateGet date)
    _tpc_satt=$(_PortCheckStateGet attempts)
    if [ "$_tpc_sdate" != "$_tpc_today" ]; then
        _tpc_sdate="$_tpc_today"; _tpc_satt=0
        _PortCheckStateSet date "$_tpc_sdate"
        _PortCheckStateSet attempts 0
    fi
    case "$_tpc_satt" in ''|*[!0-9]*) _tpc_satt=0 ;; esac
    if [ "$_tpc_satt" -ge 3 ]; then
        return 0
    fi

    # ── 下载探测模块 (wget -N: 仅变更时拉取; 完整性: 非空 + python 编译通过) ──
    if ! ( cd /tmp && wget -N -T 30 -t 1 "${NODEHUB_URL}/tcpingCheck.py" 2>/dev/null ); then
        log info "tcping 检测: 下载 tcpingCheck.py 失败 — ${NODEHUB_URL}/tcpingCheck.py (下个周期重试)"
        return 0
    fi
    if [ ! -s /tmp/tcpingCheck.py ] \
       || ! python3 -c 'compile(open("/tmp/tcpingCheck.py", encoding="utf-8").read(), "tcpingCheck.py", "exec")' 2>/dev/null; then
        log info "tcping 检测: tcpingCheck.py 校验失败 (空文件/编译错误), 跳过"
        return 0
    fi

    # ── 清理内部 CA 时代遗留 (2026-09-28 分发链路下线: 缺省改公网 CA 标准验证) ──
    #    /tmp/monitor-ca.pem 为历史每周期自 ${NODEHUB_URL}/certs/monitor-ca.pem
    #    wget 拉取产物; 统一清除, 防个别节点残留被误当 pin 使用
    if [ -s /tmp/monitor-ca.pem ]; then
        rm -f /tmp/monitor-ca.pem
        log info "tcping 检测: 已清理历史遗留 /tmp/monitor-ca.pem (内部 CA 链路已下线, 缺省公网 CA 标准验证)"
    fi

    # ── 运行检测 (auto: blocked 时自动交叉验证; timeout 兜底防挂死主流程) ──
    _tpc_xc="auto"
    [ "${NODE_TCPING_XCHECK:-1}" = "0" ] && _tpc_xc="never"
    log info "tcping 检测: 运行 tcpingCheck.py (xcheck=${_tpc_xc}, 需 1-3 分钟)"
    _tpc_json=""
    if command -v timeout >/dev/null 2>&1; then
        _tpc_json=$(timeout 420 python3 /tmp/tcpingCheck.py --xcheck "$_tpc_xc" 2>/dev/null) || true
    else
        _tpc_json=$(python3 /tmp/tcpingCheck.py --xcheck "$_tpc_xc" 2>/dev/null) || true
    fi
    if [ -z "$_tpc_json" ] || ! printf '%s' "$_tpc_json" | jq -e '.status' >/dev/null 2>&1; then
        log info "tcping 检测: 无有效 JSON 输出 (tcp.ping.pe 异常?), 下个周期重试"
        _PortCheckStateSet attempts "$((_tpc_satt + 1))"
        return 0
    fi

    _tpc_status=$(printf '%s' "$_tpc_json" | jq -r '.status')
    _tpc_level=$(printf '%s' "$_tpc_json" | jq -r '.block_level // "none"')
    _tpc_ip=$(printf '%s' "$_tpc_json" | jq -r '.ip // empty')
    _tpc_port=$(printf '%s' "$_tpc_json" | jq -r '.port // empty')
    _tpc_groups=$(_TcpingGroupsLine "$_tpc_json")
    _tpc_prev=$(_PortCheckStateGet last_status)
    _tpc_prevlvl=$(_PortCheckStateGet last_notified_level)

    # ── CDN 模式判定 (~/node.json v2_name 含 cdn, 如 xhttp-cdn / xhttp-cdn-hy2) ──
    #    套 CDN = 已知节点 IP 被墙 (IP 被墙则端口必被墙), blocked 是预期 → 不发被墙 TG;
    #    反之 CDN 模式下大陆恢复可达 = 解封信号 → 发一次解封通知 (提示可换回直连)
    _tpc_v2name=$(jq -r '.v2_name // empty' ~/node.json 2>/dev/null || true)
    _tpc_cdn=0
    case "$_tpc_v2name" in *cdn*) _tpc_cdn=1 ;; esac

    # ── 结果留档 (每周期一行, 排障; 不轮转 — 单行 <200B, 每小时 1 行 ~1年 1.7MB) ──
    printf '%s %s:%s status=%s level=%s [%s]\n' \
        "$(date '+%F %T')" "${_tpc_ip:-?}" "${_tpc_port:-?}" \
        "$_tpc_status" "$_tpc_level" "$_tpc_groups" \
        >> ~/nodeAgent.tcping.log 2>/dev/null || true

    # ── 探测服务异常: 止损计数后收工 (绝不能把服务异常当被墙) ──
    if [ "$_tpc_status" = "error" ]; then
        _att=$((_tpc_satt + 1))
        _PortCheckStateSet attempts "$_att"
        log info "tcping 检测: 探测服务异常 (第 ${_att}/3 次) — $(printf '%s' "$_tpc_json" | jq -r '.error' | head -c 120)"
        return 0
    fi
    _PortCheckStateSet attempts 0

    # ── 推送结果 (must: 运行完上报 ServerStatus 是默认行为; 失败自动重试一次,
    #    仅影响监控侧数据新鲜度, 不影响本地检测与迁移通知) ──
    # status=error (探测服务异常) 不推送: 无判定价值, 且会覆盖 monitor 侧
    # 上一条有效报告 (错误不应掩盖既有 blocked 证据; 错误仅本地留档/日志)
    if [ "$_tpc_status" != "error" ] && [ "${TCPING_PUSH:-1}" != "0" ]; then
        if ! _TcpingPush "$_tpc_json"; then
            log info "tcping 推送失败 (ServerStatus 不可达/鉴权失败?), 下个周期随检测重试"
        fi
    fi

    # ── 被墙状态迁移通知 (must: 仅状态改变时发一次 TG; 节点端不自愈, 处置在远程面板) ──
    #    迁移 = 新进入 blocked / 被墙级别变化 (port↔ip↔unknown) / blocked→ok 恢复;
    #    持续同一状态 (含持续 unreachable) 只写日志不发 TG (防每小时刷屏)
    case "$_tpc_status" in
        blocked)
            if [ "$_tpc_prev" != "blocked" ] || [ "$_tpc_prevlvl" != "$_tpc_level" ]; then
                _PortCheckStateSet last_notified_level "$_tpc_level"
                if [ "$_tpc_cdn" = "1" ]; then
                    # CDN 模式 = 已知被墙 (套 CDN 前提就是 IP 被墙), blocked 是预期 — 不发 TG
                    # (与监控侧 block_notify "非CDN在线节点才判被墙" 口径对齐, 见 plans/tcping-check.md §6)
                    log info "tcping 检测: NODE_PORT=${_tpc_port} 大陆全断, 节点为 CDN 模式 (v2_name=${_tpc_v2name}, 已知被墙) — 不发被墙通知, 恢复可达时发解封通知"
                else
                    case "$_tpc_level" in
                        port)
                            log info "tcping 检测: NODE_PORT=${_tpc_port} 端口级封锁 (交叉验证 IP 未被墙) — 已上报面板, 换端口处置由远程统一下发"
                            _tpc_act="■ 交叉验证: 随机新端口大陆可达 → 端口级封锁, IP 未被墙
■ 处置: 已上报面板 (节点端不自动重装); 换端口重装由远程面板统一下发"
                            ;;
                        ip)
                            log info "tcping 检测: NODE_PORT=${_tpc_port} 大陆组全断且交叉验证判定【IP 级被墙】— 换端口无效"
                            _tpc_act="■ 交叉验证: 随机新端口大陆亦全断 → IP 级被墙
■ 处置: 已上报面板 (换端口无效, 建议套 CDN / 中转 / 联系机房换 IP)"
                            ;;
                        *)
                            log info "tcping 检测: NODE_PORT=${_tpc_port} 大陆组全断, 交叉验证无定论 (${_tpc_level}) — 已上报面板, 下周期复验"
                            _tpc_act="■ 交叉验证: 无定论 (临时端口被安全组拦 / 探测点不足 / NODE_TCPING_XCHECK=0)
■ 处置: 已上报面板, 下周期自动复验"
                            ;;
                    esac
                    _TcpingNotify "■ 被墙情况: NODE_PORT=${_tpc_port} 大陆探测存在全断组 (海外对照正常)
  分网: ${_tpc_groups}
${_tpc_act}
■ 建议: 人工复核 https://tcp.ping.pe/${_tpc_ip}:${_tpc_port}"
                fi
            fi
            ;;
        ok|partial)
            if [ "$_tpc_cdn" = "1" ]; then
                # CDN 模式 + 大陆恢复可达 = 疑似解封: 套 CDN 即已知被墙, 现在通了 → 提示可换回直连
                # 去重: 持续 ok/partial 不重发 (首次检测即 ok 也发 — CDN 节点理应被墙, 可达即异常信号)
                case "$_tpc_prev" in
                    ok|partial) ;;
                    *)
                        _PortCheckStateSet last_notified_level ""
                        log info "tcping 检测: NODE_PORT=${_tpc_port} 大陆恢复可达且节点为 CDN 模式 (v2_name=${_tpc_v2name}) — 疑似解封, 通知换回直连"
                        _TcpingNotify "🎉 节点疑似解封: NODE_PORT=${_tpc_port} 大陆 tcping 恢复可达 (status=${_tpc_status})
当前为 CDN 模式 (v2_name=${_tpc_v2name}) — 套 CDN 即此前已知被墙, 现大陆直连恢复
■ 建议: 可到面板换回直连模式恢复性能 (建议观察 1-2 个周期确认稳定再切换)
分网: ${_tpc_groups}"
                        ;;
                esac
            elif [ "$_tpc_prev" = "blocked" ]; then
                # 恢复通知: 仅上次确为 blocked 时发一次 (状态迁移)
                _PortCheckStateSet last_notified_level ""
                log info "tcping 检测: NODE_PORT=${_tpc_port} 恢复可达 (status=${_tpc_status})"
                _TcpingNotify "✅ 端口恢复: NODE_PORT=${_tpc_port} 大陆 tcping 重新可达 (status=${_tpc_status})
分网: ${_tpc_groups}"
            fi
            ;;
        unreachable)
            # 全球不可达 = 端口没开/安全组问题, 非大陆方向被墙 — 只记录 (info 级, 不发 TG)
            log info "tcping 检测: NODE_PORT=${_tpc_port} 全球不可达 (海外也全断) — 非被墙, 检查端口监听/安全组"
            ;;
        not_listening)
            log debug "tcping 检测: NODE_PORT=${_tpc_port} 无 TCP 监听 (纯 UDP?), 跳过被墙判定"
            ;;
    esac

    # 无法判定的读数 (unreachable / not_listening 等非定论状态) 不覆盖 last_status:
    # 保留上一次有效判定 — 否则 blocked → (重装期间端口短暂关闭) unreachable → ok
    # 会被判成 prev=unreachable 而吞掉「端口恢复」通知 (error 已在上方提前 return)
    case "$_tpc_status" in
        blocked|ok|partial) _PortCheckStateSet last_status "$_tpc_status" ;;
    esac
    return 0
}

# ============================================================
# tcping 检测后台调度 — must: 不阻断 nodeAgent 主流程
#
# 背景: 一轮检测需 1-3 分钟 (主测 ~15-60s + blocked 时交叉验证再 +60s,
#   timeout 420s 兜底), 同步执行会拖慢整个 cron 周期 (主进程驻留 +分钟级,
#   RunPatches 等后续步骤被阻塞)。
# 做法: 检测整体丢进后台 subshell (输出仍落 ~/nodeLogs), 主流程立即返回;
#   SubmitStatus 状态上报等主任务先行完成, 检测在后台跑完后自行上报
#   ServerStatus (/api/v1/status/tcping) 并发被墙状态迁移通知。
# 并发防护 (pid 锁 ~/nodeAgent.tcping.pid):
#   · 上一轮仍在运行 (pid 存活 且 锁文件 <30min) → 本轮跳过
#     (防状态文件并发写; 正常一轮 ≤7min << 1h 周期, 仅探测挂死叠加时触发)
#   · pid 已死 / 锁文件超 30min (挂死残留) → 视为过期, 覆盖续跑 (自愈)
# ============================================================
TcpingPortCheckBg() {
    _bg_pid_file=~/nodeAgent.tcping.pid
    _bg_old=$(cat "$_bg_pid_file" 2>/dev/null) || true
    case "$_bg_old" in ''|*[!0-9]*) _bg_old="" ;; esac
    if [ -n "$_bg_old" ] && kill -0 "$_bg_old" 2>/dev/null \
       && [ -n "$(find "$_bg_pid_file" -mmin -30 2>/dev/null)" ]; then
        log info "tcping 检测: 上一轮仍在后台运行 (pid=${_bg_old}), 本轮跳过"
        return 0
    fi
    (
        trap - EXIT   # 后台 subshell 不继承主流程的异常退出捕获 (防误发 TG)
        TcpingPortCheck || true
        rm -f ~/nodeAgent.tcping.pid
    ) >> ~/nodeLogs 2>&1 &
    printf '%s\n' "$!" > "$_bg_pid_file"
    log info "tcping 检测: 已转后台 (pid=$!), 不阻断主流程"
    return 0
}

# ============================================================
# 一次性补丁 (2026-07-09): ayjx.top 域名失效, 检测后重装
# 约束: 仅在 2026-07-09 当天运行, 且仅运行一次
# ============================================================
PatchAyjxDomainReinstall() {
    # 1) 仅运行一次 — 标记文件存在则跳过
    _marker="${HOME}/nodeAgent.ayxj.patch.done"
    [ -f "$_marker" ] && return 0

    # 先落标记, 防止重装过程中重入导致重复执行
    : > "$_marker"

    # 2) 检测 ~/node.json 是否存在失效域名 ayxj.top
    if [ -f "${HOME}/node.json" ] && grep -q "ayxj.top" "${HOME}/node.json" 2>/dev/null; then
        log warn "检测到失效域名 ayxj.top, 触发重装以更换域名"
        cd /tmp || { log error "进入 /tmp 失败"; return 0; }
        if [ -n "${NODEHUB_URL:-}" ] && wget -N "${NODEHUB_URL}/proxyInstall.sh" 2>/dev/null; then
            log info "proxyInstall.sh 下载完成, 开始执行重装"
            sh proxyInstall.sh || log warn "proxyInstall.sh 执行返回非零"
        else
            log error "下载 proxyInstall.sh 失败 (NODEHUB_URL=${NODEHUB_URL:-空})"
        fi
    else
        log debug "未检测到 ayxj.top, 跳过重装补丁"
    fi

    return 0
}

# ============================================================
# 一次性补丁 (2026-07-17): sspcccdn.xyz 域名失效, 检测后重装
# 约束: 仅在 2026-07-17 当天运行, 且仅运行一次
# ============================================================
PatchSspcccdnDomainReinstall() {
    # 1) 仅运行一次 — 标记文件存在则跳过
    _marker="${HOME}/nodeAgent.sspcccdn.patch.done"
    [ -f "$_marker" ] && return 0

    # 先落标记, 防止重装过程中重入导致重复执行
    : > "$_marker"

    # 2) 检测 ~/node.json 中 root_domain 是否为失效域名 sspcccdn.xyz
    if [ -f "${HOME}/node.json" ] && grep -q '"root_domain"[[:space:]]*:[[:space:]]*"sspcccdn.xyz"' "${HOME}/node.json" 2>/dev/null; then
        log warn "检测到失效域名 sspcccdn.xyz, 触发重装以更换域名"
        cd /tmp || { log error "进入 /tmp 失败"; return 0; }
        if [ -n "${NODEHUB_URL:-}" ] && wget -N "${NODEHUB_URL}/proxyInstall.sh" 2>/dev/null; then
            log info "proxyInstall.sh 下载完成, 开始执行重装"
            sh proxyInstall.sh || log warn "proxyInstall.sh 执行返回非零"
        else
            log error "下载 proxyInstall.sh 失败 (NODEHUB_URL=${NODEHUB_URL:-空})"
        fi
    else
        log debug "未检测到 sspcccdn.xyz, 跳过重装补丁"
    fi

    return 0
}

# ============================================================
# 一次性补丁 (2026-07-31): okgfw.top / ccgfw.top / 3ups.top 域名失效, 检测后重装
# 约束: 仅在 2026-07-31 当天运行, 且仅运行一次
# ============================================================
PatchDeprecatedDomainsReinstall() {
    # 1) 仅运行一次 — 标记文件存在则跳过
    _marker="${HOME}/nodeAgent.deprecated-domains.patch.done"
    [ -f "$_marker" ] && return 0

    # 先落标记, 防止重装过程中重入导致重复执行
    : > "$_marker"

    # 2) 检测 ~/node.json 中 root_domain 是否为失效域名 (okgfw.top / ccgfw.top / 3ups.top)
    #    grep -E: 圆点转义为字面量; 与 JSON 写法 "root_domain": "xxx" 对齐, 任一命中即触发
    if [ -f "${HOME}/node.json" ] && grep -qE '"root_domain"[[:space:]]*:[[:space:]]*"(okgfw\.top|ccgfw\.top|3ups\.top)"' "${HOME}/node.json" 2>/dev/null; then
        log warn "检测到失效域名 (okgfw.top/ccgfw.top/3ups.top), 触发重装以更换域名"
        cd /tmp || { log error "进入 /tmp 失败"; return 0; }
        if [ -n "${NODEHUB_URL:-}" ] && wget -N "${NODEHUB_URL}/proxyInstall.sh" 2>/dev/null; then
            log info "proxyInstall.sh 下载完成, 开始执行重装"
            sh proxyInstall.sh || log warn "proxyInstall.sh 执行返回非零"
        else
            log error "下载 proxyInstall.sh 失败 (NODEHUB_URL=${NODEHUB_URL:-空})"
        fi
    else
        log debug "未检测到失效域名 (okgfw.top/ccgfw.top/3ups.top), 跳过重装补丁"
    fi

    return 0
}

# ============================================================
# 一次性流量校准: traffic_reset_day + traffic_used
#   * traffic_reset_day ← ~/.env NODE_TRAFFIC_RESETDAY (1-31)
#   * traffic_used      ← vnstat 当前计费周期 tx 总和 (GiB, 面板 gb 类型)
# 脚本: patches/fix_traffic_reset_day_and_traffic_used.py
#   * 从 ${NODEHUB_URL}/patches/ 用 wget -N 下载到 /tmp, 由 python3 执行
#   * wget -N 仅在远程更新时实际拉取; 文件保留在 /tmp 不删除, 供下次 -N 比对
#     (单文件 wget 按 basename 保存, 不创建 patches/ 子目录)
#   * -N 不可与 -O 同用 (时间戳判定失效), 故用 cd /tmp 让其按原名保存
#   * 脚本自身解析 ~/.env + ~/node.env, 参考 V2ApiController::edit 上报
# 约束: 仅运行一次 (标记文件 nodeAgent.fix-traffic-reset-used.patch.done);
#       RunPatches 仍按日期窗口 (< 2026-08-08) 决定是否调用本函数
# 面板约定: traffic_used 走 EDITABLE_FIELDS['gb'] 类型, 上报 GiB (字节/2^30),
#   面板 round(gib*1024³)→字节, 等价 admin traffic_used_calibrate.
# ============================================================
PatchFixTrafficResetDayAndUsed() {
    # 1) 仅运行一次 — 标记文件存在则跳过。
    #    有意「先落标记再执行」: 即便本次因 NODEHUB_URL 缺失 / python3 缺失 / 下载或执行失败
    #    而未真正校准, 也绝不重复运行 (校准补丁非幂等, 重复上报会污染计费数据)。
    #    若事后发现某节点未跑成, 由人工另写一次性脚本单独处理, 而非靠本函数重试。
    _marker="${HOME}/nodeAgent.fix-traffic-reset-used3.patch.done"
    [ -f "$_marker" ] && return 0
    : > "$_marker"

    # 2) 前置依赖: NODEHUB_URL (下载脚本) + python3 (执行)
    if [ -z "${NODEHUB_URL:-}" ]; then
        log warn "PatchFixTrafficResetDayAndUsed: NODEHUB_URL 未设置, 跳过"
        return 0
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        log warn "python3 不可用, 跳过 traffic_reset_day/traffic_used 校准补丁"
        return 0
    fi

    # 3) wget -N 下载到 /tmp (按 basename 保存; 文件保留不删除)
    #    下载在子 shell 内 cd /tmp, 不污染主流程 cwd (与 PatchXraySighupReloadBug 一致);
    #    执行用绝对路径, 与当前 cwd 解耦
    _patch_url="${NODEHUB_URL}/patches/fix_traffic_reset_day_and_traffic_used.py"
    if ( cd /tmp && wget -N -T 30 "$_patch_url" 2>/dev/null ); then
        # 4) 执行 — 脚本自带 Telegram 通知 (直接读 ~/.env), 失败不阻断 nodeAgent
        #    vnstat 缺失 / 上报失败 均由脚本自身发 Telegram, 此处不再转发信号
        log info "执行流量校准补丁 (仅 traffic_used)"
        python3 /tmp/fix_traffic_reset_day_and_traffic_used.py || true
    else
        log warn "下载流量校准补丁失败: ${_patch_url}"
    fi
    return 0
}

# ============================================================
# 补丁调度器 — 集中管理所有一次性补丁 (日期窗口在此统一调度)
# 新增补丁只需追加一行, 无需改动 Main
# 过时补丁直接注释整行即可注销
# 各 Patch* 函数仅负责 "一次性标记 + 条件检测"
# ============================================================
# PatchXraySighupReloadBug — 一次性巡检 (2026-08-08 前): xray SIGHUP/reload 静默停机 bug
#
# 与其它 Patch* 一致: 一次性 (marker 保证仅执行一次), 由 RunPatches 在 2026-08-08 前
# 触发。脚本自身幂等 + 告警节流, 健康时静默, 仅在命中 bug 时自动修复并发 Telegram
# (含 IP / node_id / 发现 / 已修复 / 状态)。
#
# 覆盖三类问题 (对应 patches/fix_xray_sighup_reload_bug.sh):
#   1) xray.service 含致命 ExecReload=/bin/kill -HUP (reload 会杀进程)  → 删除
#   2) Restart=on-failure/no (被信号杀死不兜底)                       → 升级 always
#   3) xray 当前未运行 (is-active != active, bug 症状或其它宕机)        → restart + 验证
#
# 部署: 从 ${NODEHUB_URL}/patches/fix_xray_sighup_reload_bug.sh 下载到 /tmp 执行;
#   各节点独立巡检自身, 经 nodeAgent 调度即覆盖"所有服务器"。脚本亦可手动独立运行。
# ============================================================
PatchXraySighupReloadBug() {
    # 一次性: 成功执行后才写 marker (而非先写), 便于下载/执行失败时在下个周期重试;
    # 脚本只做 systemctl 操作, 不会重入 nodeAgent, 故无需"先落标记防重入"。
    _marker="${HOME}/nodeAgent.xray-sighup-bug.patch.done"
    [ -f "$_marker" ] && return 0

    if [ -z "${NODEHUB_URL:-}" ]; then
        log debug "PatchXraySighupReloadBug: NODEHUB_URL 未设置, 跳过"
        return 0
    fi
    _patch_url="${NODEHUB_URL}/patches/fix_xray_sighup_reload_bug.sh"
    log info "PatchXraySighupReloadBug: 巡检 xray SIGHUP/reload 静默停机 bug (一次性)"
    # 子 shell 内 cd /tmp, 不污染主流程 cwd; 脚本幂等且恒 exit 0
    if ( cd /tmp && wget -N -T 30 "$_patch_url" 2>/dev/null && sh fix_xray_sighup_reload_bug.sh ); then
        : > "$_marker"   # 成功才落标记 (确保修复确实生效; 失败则下个周期重试)
    else
        log warn "PatchXraySighupReloadBug: 下载/执行失败 — ${_patch_url} (将在下个周期重试)"
    fi
    return 0
}

# ============================================================
# 一次性补丁 (2026-09-03): npanel vision-curvePreferences 解除 PQ-only 限制
#
# 背景: 面板下发 vision-curvePreferences 协议时, xray 配置的
#   inbounds.streamSettings.tlsSettings.curvePreferences 仅含
#   "X25519MLKEM768x25519" (PQ-only), 不支持 PQ 的客户端无法握手。
# 改造: 在 mlkem 条目后追加 "X25519" → 纯 vision, 不带任何限制。
#
# 脚本: patches/vision_unrestrict_curve.py (原生 python3, 标准库, 不依赖 jq)
#   * 目标节点: ~/.env API_PANEL=srp 且 ~/node.json v2_name=vision-curvePreferences
#     (非目标节点脚本自身静默跳过)
#   * 幂等: 已含 X25519 / v2_name 已改 / 标记存在 均安全重入
#   * 自带备份回滚 + xray -test 校验 + 重启验证 + Telegram 通知
# 约束: 仅 2026-09-03 当天可执行 (脚本内部亦校验日期, 双重防护), 仅一次
# ============================================================
PatchVisionUnrestrictCurve() {
    # 备注 (2026-09-16 周期复审, won't fix): 已知问题 — 节点重装回退 PQ-only 后,
    #   marker + 单日日期门 (仅 2026-09-03) 使补丁无法重打 — 裁定不修: 本补丁为
    #   一次性且日期窗口早已过期, 本函数不再有实际执行路径, 仅作历史调度记录保留。
    # 一次性: 成功执行后才写 marker (下载/执行失败时下个周期重试);
    # 脚本幂等 (已改过/非目标节点直接退出), 无需"先落标记防重入"
    _marker="${HOME}/nodeAgent.vision-unrestrict.patch.done"
    [ -f "$_marker" ] && return 0

    if [ -z "${NODEHUB_URL:-}" ]; then
        log debug "PatchVisionUnrestrictCurve: NODEHUB_URL 未设置, 跳过"
        return 0
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        log warn "python3 不可用, 跳过 vision 解除 PQ-only 限制补丁"
        return 0
    fi

    _patch_url="${NODEHUB_URL}/patches/vision_unrestrict_curve.py"
    log info "PatchVisionUnrestrictCurve: 巡检 vision PQ-only 限制 (仅 srp+vision-curvePreferences 节点)"
    # 子 shell 内 cd /tmp, 不污染主流程 cwd (与其它 Patch* 一致)
    if ( cd /tmp && wget -N -T 30 "$_patch_url" 2>/dev/null && python3 vision_unrestrict_curve.py ); then
        : > "$_marker"   # 成功才落标记 (脚本自身也写同名标记, 双保险)
    else
        log warn "PatchVisionUnrestrictCurve: 下载/执行失败 — ${_patch_url} (将在下个周期重试)"
    fi
    return 0
}

# ============================================================
# 一次性补丁 (2026-09-11): tiktok 解锁出站密码更换
#
# 背景: tiktok 解锁中转站 (unlocktiktok.freessr.bid) 更换了 shadowsocks 密码,
#   节点 outbounds 中该域名的出站仍持旧密码 fbiopenthedoor, 解锁链路失效。
# 改造: /usr/local/etc/xray/config.json outbounds 中 address=unlocktiktok.freessr.bid
#   出站 (settings.servers, 兼容 vnext/users) 的 password:
#   fbiopenthedoor → aiopenthedoor, 重启 xray 生效。
#
# 脚本: patches/fix_tiktok_outbound_password.py (原生 python3, 标准库, 不依赖 jq)
#   * 无该出站的节点脚本自身静默跳过并落标记
#   * 幂等: 已是新密码 / 无目标出站 / 标记存在 均安全重入
#   * 自带备份回滚 + xray -test 校验 + 重启验证 + Telegram 通知
# 约束: 仅 2026-09-11 当天可执行 (脚本内部亦校验日期, 双重防护), 仅一次
# ============================================================
PatchTiktokOutboundPassword() {
    # 一次性: 成功执行后才写 marker (下载/执行失败时下个周期重试);
    # 脚本幂等 (已改过/无目标出站直接退出), 无需"先落标记防重入"
    _marker="${HOME}/nodeAgent.tiktok-outbound-password.patch.done"
    [ -f "$_marker" ] && return 0

    if [ -z "${NODEHUB_URL:-}" ]; then
        log debug "PatchTiktokOutboundPassword: NODEHUB_URL 未设置, 跳过"
        return 0
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        log warn "python3 不可用, 跳过 tiktok 出站密码更换补丁"
        return 0
    fi

    _patch_url="${NODEHUB_URL}/patches/fix_tiktok_outbound_password.py"
    log info "PatchTiktokOutboundPassword: 巡检 tiktok 解锁出站密码 (unlocktiktok.freessr.bid)"
    # 子 shell 内 cd /tmp, 不污染主流程 cwd (与其它 Patch* 一致)
    if ( cd /tmp && wget -N -T 30 "$_patch_url" 2>/dev/null && python3 fix_tiktok_outbound_password.py ); then
        : > "$_marker"   # 成功才落标记 (脚本自身也写同名标记, 双保险)
    else
        log warn "PatchTiktokOutboundPassword: 下载/执行失败 — ${_patch_url} (将在下个周期重试)"
    fi
    return 0
}

# ============================================================
# 一次性补丁 (2026-09-23): 重启 stat_client 监控客户端 (ServerStatus 探针)
#
# 作用: systemctl restart stat_client — 处置动作由面板统一下发,
#   节点端仅负责执行一次, 不做后续自愈。
# 约束 (一次性): 接下来的 24 小时内运行一次就不再运行 —
#   * 调度窗口: 至 2026-09-25 00:00 前 (按天粒度, 部署于 2026-09-23 午后,
#     覆盖 24h 并预留离线节点短暂掉线后回归的余量; 窗口外新拉到脚本也不跑)
#   * 仅执行一次: 标记文件【先落再执行】, 即便 restart 失败也不重试 —
#     失败多为服务自身损坏, 每小时重试只会反复刷 TG 告警, 一次性告警即止
#     (区别于 PatchXraySighupReloadBug 的「成功才落标记」: 那类巡检修复幂等
#     且值得重试; 本补丁忠实语义 = 运行一次就不再运行)
# ============================================================
PatchRestartStatClient() {
    # 1) 仅运行一次 — 标记文件存在则跳过; 先落标记 (严格执行一次性语义)
    _marker="${HOME}/nodeAgent.restart-stat-client.patch.done"
    [ -f "$_marker" ] && return 0
    : > "$_marker"

    # 2) 前置依赖: systemctl 存在 + stat_client.service 已安装; 缺一静默跳过
    #    (未装探针的机器不做无谓动作, 也不告警 — 与 RestartXrayWithHealthCheck 同口径)
    command -v systemctl >/dev/null 2>&1 \
        || { log debug "PatchRestartStatClient: systemctl 不存在, 跳过"; return 0; }
    systemctl list-unit-files 2>/dev/null | grep -q '^stat_client\.service' \
        || { log debug "PatchRestartStatClient: stat_client.service 未安装, 跳过"; return 0; }

    # 3) 重启 + 健康验证 (restart 退出码不保证服务存活, 短轮询 is-active 确认,
    #    与 RestartXrayWithHealthCheck 同口径; sleep 为内置命令, set -e 下安全)
    log info "PatchRestartStatClient: 一次性重启 stat_client (ServerStatus 探针)"
    if ! systemctl restart stat_client 2>/dev/null; then
        log error "PatchRestartStatClient: systemctl restart stat_client 失败 — 请检查 journalctl -u stat_client -n 50"
        return 0
    fi
    _rsc_i=0
    while [ "$_rsc_i" -lt 3 ]; do
        sleep 1
        _rsc_i=$((_rsc_i + 1))
        [ "$(systemctl is-active stat_client 2>/dev/null)" = "active" ] && break
    done
    if [ "$(systemctl is-active stat_client 2>/dev/null)" = "active" ]; then
        log info "PatchRestartStatClient: stat_client 已重启并确认运行 (PID=$(systemctl show -p MainPID --value stat_client 2>/dev/null || echo '?'))"
    else
        log error "PatchRestartStatClient: stat_client 重启后未进入 active — 请检查 journalctl -u stat_client -n 50"
    fi
    return 0
}

# ============================================================
# 一次性补丁 (2026-09-27): 重启 xray 刷新 ssp-ssn DNS 解析
#
# 背景: 2026-09-24 SPanel 迁移 h84 时, ssp-ssn.freessr.bid 的 AAAA 一度被指到
#   错误机器 (2400:8902::f03c:91ff:fe02:1418, 宝塔站点), IPv6 优先的节点
#   (xray 内置 poseidon 面板对接) 心跳全部打到错误机器 → 面板节点大量“消失”。
#   2026-09-27 AAAA 已修正为 2406:ef80:4:9af1::1; 长驻进程 xray 需重启才会
#   重新解析, 本补丁负责让 SSH 不通的节点也能自愈。
# 约束:
#   * DNS 安全门: 重启前 getent 校验 ssp-ssn 解析结果里【不再含】坏地址
#     2400:8902::f03c:91ff:fe02:1418 — 仍解析到坏地址 (本地缓存/权威未生效)
#     时跳过且不落 marker, 下个周期重查, 防止部署节奏错位时无谓重启。
#   * 仅执行一次: marker【成功才落】(与 PatchTiktokOutboundPassword 同语义,
#     重启失败值得下周期重试; 区别于 stat_client 补丁的“先落 marker 不重试”)。
#   * 前置: systemctl 存在 + xray.service 已安装, 缺一静默跳过 (纯监控机不动)。
#   * 动作: 复用 RestartXrayWithHealthCheck 5 (restart + is-active 轮询 +
#     端口监听兜底 + 失败自动 Telegram 告警)。
# ============================================================
PatchRestartXrayDnsRefresh() {
    _marker="${HOME}/nodeAgent.restart-xray-dns-refresh.patch.done"
    [ -f "$_marker" ] && return 0

    # 1) 前置依赖: systemctl 存在 + xray.service 已安装; 缺一静默跳过
    command -v systemctl >/dev/null 2>&1 \
        || { log debug "PatchRestartXrayDnsRefresh: systemctl 不存在, 跳过"; return 0; }
    systemctl list-unit-files 2>/dev/null | grep -q '^xray\.service' \
        || { log debug "PatchRestartXrayDnsRefresh: xray.service 未安装, 跳过"; return 0; }

    # 2) DNS 安全门: 坏地址仍在解析结果中 → 未生效, 下周期再查
    _bad_v6="2400:8902::f03c:91ff:fe02:1418"
    if _prd_res=$(getent hosts ssp-ssn.freessr.bid 2>/dev/null) \
        && printf '%s\n' "$_prd_res" | grep -qi "${_bad_v6}"; then
        log debug "PatchRestartXrayDnsRefresh: ssp-ssn 仍解析到坏地址 ${_bad_v6} (缓存未过期), 本周期跳过"
        return 0
    fi

    # 3) 重启 + 健康验证 (成功才落 marker, 失败下周期重试)
    log info "PatchRestartXrayDnsRefresh: 一次性重启 xray (刷新 ssp-ssn DNS 解析)"
    if RestartXrayWithHealthCheck 5; then
        : > "$_marker"
        log info "PatchRestartXrayDnsRefresh: 补丁完成 (marker 已落: $_marker)"
    else
        log error "PatchRestartXrayDnsRefresh: 重启/健康验证失败 — 下个周期重试"
    fi
    return 0
}

RunPatches() {
    _today=$(date '+%Y-%m-%d')
    _today_num=$(date '+%Y%m%d')

    # 日期 → 补丁 映射; 每行独立, 过时直接注释整行即可
    # [ "$_today" = "2026-07-09" ] && PatchAyjxDomainReinstall
    [ "$_today" = "2026-07-17" ] && PatchSspcccdnDomainReinstall
    [ "$_today" = "2026-07-31" ] && PatchDeprecatedDomainsReinstall

    # 窗口型: 2026-08-08 之前任意一天首次执行即跑一次 (标记文件保证仅一次)
    [ "$_today_num" -lt 20260808 ] && PatchFixTrafficResetDayAndUsed

    # 一次性 (2026-08-08 前): xray SIGHUP/reload 静默停机 bug 全节点巡检 + 自动修复 + Telegram 告警
    [ "$_today_num" -lt 20260808 ] && PatchXraySighupReloadBug

    # 一次性 (仅 2026-09-03 当天): srp 面板 vision-curvePreferences 节点解除 PQ-only
    # 限制 (curvePreferences 追加 X25519 + v2_name → vision + 重启 xray)
    [ "$_today" = "2026-09-03" ] && PatchVisionUnrestrictCurve

    # 一次性 (仅 2026-09-11 当天): tiktok 解锁出站 (unlocktiktok.freessr.bid)
    # shadowsocks password: fbiopenthedoor → aiopenthedoor + 重启 xray
    [ "$_today" = "2026-09-11" ] && PatchTiktokOutboundPassword

    # 一次性 (窗口: 2026-09-25 00:00 前 ≈ 部署后 24h, 含离线节点回归余量):
    # 重启 stat_client 监控客户端 (ServerStatus 探针) — 运行一次即永久停用,
    # marker 先落失败不重试, 详见 PatchRestartStatClient
    [ "$_today_num" -lt 20260925 ] && PatchRestartStatClient

    # 一次性 (窗口: 2026-10-11 00:00 前 ≈ 14 天, 覆盖离线数日后回归的节点):
    # 重启 xray 刷新 ssp-ssn DNS 解析 (AAAA 曾错指 2400:8902::f03c:91ff:fe02:1418,
    # 2026-09-27 已修正) — 含 DNS 安全门 + 健康验证, 详见 PatchRestartXrayDnsRefresh
    [ "$_today_num" -lt 20261011 ] && PatchRestartXrayDnsRefresh

    return 0
}

# ============================================================
# 主流程
# ============================================================
Main() {
    LoadEnv
    CheckDiskUsage   # 磁盘水位巡检: 根分区超阈值紧急清 /var/log 大文件 + TG 告警 (2026-10-29 ss-server 死循环刷 syslog 事故)
    EnsureJournaldCap   # 日志策略自愈 1: journald SystemMaxUse 钉在巡检阈值之下 (根治 journald 反复越线告警, plans/log-clean-root-fix.md)
    EnsureLogrotate || true   # 日志策略自愈 2: logrotate 规则 (00- 前缀最先加载接管发行版规则) + 每小时调度, 幂等 (不装包, 超限时 CleanLogs 再装)
    #   || true (must): 未装 logrotate 时巡检模式返回 1 (供 CleanLogs 的 if EnsureLogrotate 1 拼文案),
    #   此处裸调用会触发 set -e → 脚本在自愈巡检处中断, CleanLogs/流量上报/SubmitStatus 全部不执行
    #   (2026-12-06 事故: 62.105.220.106 未装 logrotate, 每轮运行必挂, 节点停止上报)
    EnsureNginxTuning   # 日志策略自愈 3: nginx 源头减量 — proxy.conf access_log off + worker_connections 上调 (恒 return 0; 2026-12-07 节点 1291 复盘)
    CleanLogs   # 日志超阈值兜底清理 + TG 提醒 (上三步失效时的安全网, 2026-10-29 事故)
    CheckVnstatHealth   # vnstat 停摆巡检: 状态迁移告警一次, 不阻断后续上报
    CollectRawTraffic
    CollectVnstatTraffic
    SubmitStatus
    SelfUpdate
    SyncSSL
    RunPatches
    TcpingPortCheckBg   # 后台异步: 不阻断主流程 (must); 跑完自行上报 ServerStatus
    trap - EXIT   # 成功完成, 清除错误捕获, 避免误触发 NotifyTG
}

Main "$@"
