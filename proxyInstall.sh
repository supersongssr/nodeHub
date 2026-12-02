#!/bin/sh
# ============================================================
# proxyInstall.sh — V2 瘦节点安装脚本
# 架构: 瘦节点、胖面板 — 节点仅做环境初始化 + API 生命周期 + 配置拉取
# 生命周期: apply_id → register → nginx → xray → resolve_dns → status(循环)
# ============================================================

set -eu

VERSION="v2.9.8-20261020"
ARIANG_VERSION="1.3.13"
ARIANG_URL="https://github.com/mayswind/AriaNg/releases/download/${ARIANG_VERSION}/AriaNg-${ARIANG_VERSION}.zip"
ARIANG_DIR="/var/www/ariang"
ARIANG_ZIP="/tmp/AriaNg-${ARIANG_VERSION}.zip"

# ============================================================
# 脚本身份 (供 Telegram 通知标注来源 / 安装成功后自删除)
# _SCRIPT_PATH 解析为绝对路径, 保证 rm 时不受当前工作目录影响
# ============================================================
_SCRIPT_NAME="${0##*/}"
case "$0" in
    /*) _SCRIPT_PATH="$0" ;;
    *)
        _sp_dir=$(cd "$(dirname "$0")" 2>/dev/null && pwd) || _sp_dir=""
        if [ -n "$_sp_dir" ]; then
            _SCRIPT_PATH="${_sp_dir}/${_SCRIPT_NAME}"
        else
            _SCRIPT_PATH="$0"
        fi
        ;;
esac

# ============================================================
# Telegram 通知 — 收敛到 log() 内统一触发
#   * 默认仅 error 等级推送; 通过 .env 设置 TG_NOTIFY_LEVEL 调整
#     可选: debug / info / warn / error (阈值越低越宽松)
#   * 节流: _TG_THROTTLE_SEC 秒内只推送一次 (防短时刷屏), 设 0 关闭
#   * 兼容旧版 .env: 未配置 TELEGRAM_BOT_TOKEN / TG_BOT_TOKEN 则静默跳过
#   * 变量优先级: TELEGRAM_BOT_TOKEN > TG_BOT_TOKEN (chat 同理)
# ============================================================
TG_NOTIFY_LEVEL="${TG_NOTIFY_LEVEL:-warn}"
_TG_THROTTLE_SEC="${TG_NOTIFY_THROTTLE:-15}"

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

# 用法: NotifyTG <level> <message>   (level 用于按等级独立节流, 避免 warn 刷屏吞掉后续 error)
NotifyTG() {
    _tg_level="$1"
    _tg_text="$2"
    _tg_token="${TELEGRAM_BOT_TOKEN:-${TG_BOT_TOKEN:-}}"
    _tg_chat="${TELEGRAM_CHAT_ID:-${TG_CHAT_ID:-}}"
    # 未配置则静默跳过, 不影响主流程
    { [ -z "$_tg_token" ] || [ -z "$_tg_chat" ]; } && return 0

    # 节流: 按等级独立标记文件, 避免 warn 刷屏吞掉同窗口内的 error
    if [ "${_TG_THROTTLE_SEC:-0}" -gt 0 ] 2>/dev/null; then
        _tg_marker="${TMPDIR:-/tmp}/${_SCRIPT_NAME}.tg.${_tg_level}.throttle"
        _now=$(date +%s)
        _last=$(cat "$_tg_marker" 2>/dev/null || echo 0)
        [ $((_now - _last)) -lt "${_TG_THROTTLE_SEC}" ] && return 0
        echo "$_now" > "$_tg_marker" 2>/dev/null || true
    fi

    curl -sS --connect-timeout 5 --max-time 15 \
        --data-urlencode "chat_id=${_tg_chat}" \
        --data-urlencode "text=${_tg_text}" \
        "https://api.telegram.org/bot${_tg_token}/sendMessage" >/dev/null 2>&1 || true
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

die() {
    log error "$*"
    _LAST_DIE_MSG="$*"   # 标记: die 已通过 log 推送, OnError 据此跳过重复推送
    exit 1
}

# ============================================================
# ERR Trap — set -e 未捕获失败时统一走 log error → NotifyTG
# 注意: Main() 正常完成时会 trap - EXIT 清除, 故仅在异常时触发
# ============================================================
OnError() {
    _exit_code=$?
    # 安装器退出 (异常路径) — 清除运行标记, 通知 unlockCheck 可开始刷新配置
    # (正常路径在 Main 收尾处清理; 标记残留也无害: PID 已死 → unlockCheck 直接继续)
    rm -f /run/nodehub/installer.marker 2>/dev/null || true
    # die() 已通过 log error 推送过通知, 这里只负责退出, 不重复推送
    if [ -n "${_LAST_DIE_MSG:-}" ]; then
        exit "$_exit_code"
    fi
    log error "命令失败 — 退出码=${_exit_code} (set -e 触发, 未捕获的错误)"
    exit "$_exit_code"
}
trap 'OnError' EXIT

# ============================================================
# 数据清洗工具
# ============================================================

Assert() {
    _desc="$1"
    _cond="$2"
    if ! eval "$_cond"; then
        log error "断言失败: ${_desc} — 条件: ${_cond}"
        return 1
    fi
    log debug "断言通过: ${_desc}"
}

AssertNotEmpty() {
    _desc="$1"
    _var="$2"
    if [ -z "$_var" ]; then
        log error "断言失败: ${_desc} — 变量为空"
        return 1
    fi
}

AssertFileValid() {
    _desc="$1"
    _filepath="$2"
    if [ ! -f "$_filepath" ]; then
        log error "断言失败: ${_desc} — 文件不存在: ${_filepath}"
        return 1
    fi
    _size=$(wc -c < "$_filepath" 2>/dev/null || echo 0)
    if [ "$_size" -eq 0 ]; then
        log error "断言失败: ${_desc} — 文件为空: ${_filepath}"
        return 1
    fi
    log debug "断言通过: ${_desc} — 文件 ${_filepath} (${_size} bytes)"
}

AssertValidJson() {
    _desc="$1"
    _filepath="$2"
    _jq_err=$(jq -e '.' "$_filepath" 2>&1 >/dev/null) || {
        log error "断言失败: ${_desc} — 非有效 JSON — jq 错误: ${_jq_err}"
        log error "文件内容 (前 300 字符): $(head -c 300 "$_filepath" 2>/dev/null)"
        return 1
    }
    log debug "断言通过: ${_desc} — 有效 JSON"
}

# ============================================================
# 下载产物内容校验 — 供 FetchValidated 使用
#   script  : 非空 + 以 #! 开头 (shell 脚本)
#   elf     : 非空 + ELF 魔数 \x7fELF (二进制, od 取前 4 字节 hex)
#   unit    : 非空 + 含 ExecStart (systemd unit, 截断的 unit 缺 ExecStart)
#   nonempty: 非空 (数据文件, 如 geosite/geoip)
#   cert    : 含 BEGIN CERTIFICATE (与 Step1_5 原校验同口径)
#   key     : 含 PRIVATE KEY (与 Step1_5 原校验同口径)
# 返回: 0 校验通过; 1 不通过 (含文件不存在)
# ============================================================
_ValidateFile() {
    _vf_type="$1"
    _vf_file="$2"
    case "${_vf_type}" in
        script)   [ -s "${_vf_file}" ] && [ "$(head -c 2 "${_vf_file}" 2>/dev/null)" = "#!" ] ;;
        elf)      [ -s "${_vf_file}" ] && [ "$(od -An -tx1 -N4 "${_vf_file}" 2>/dev/null | tr -d ' \n')" = "7f454c46" ] ;;
        unit)     [ -s "${_vf_file}" ] && grep -q 'ExecStart' "${_vf_file}" 2>/dev/null ;;
        nonempty) [ -s "${_vf_file}" ] ;;
        cert)     grep -q 'BEGIN CERTIFICATE' "${_vf_file}" 2>/dev/null ;;
        key)      grep -q 'PRIVATE KEY' "${_vf_file}" 2>/dev/null ;;
        *)        log error "_ValidateFile: 未知校验类型: ${_vf_type}"; return 2 ;;
    esac
}

# ============================================================
# wget 下载 + 内容校验 + 脏文件自愈 — 关键下载产物统一入口
# why: wget -N 只比时间戳 — 上次下载中断留下的截断/空文件 (脏文件) 修改时间
#      比服务器新, wget -N 会跳过下载并返回成功 → 坏文件永久残留, 重装也
#      无法自愈 (nodeAgent.sh 加固处的注释详述了该机制)。只看退出码不看
#      内容, 坏脚本/坏二进制/坏证书会被"成功"部署: 截断脚本语法报错、空
#      脚本安静退出 0, 后台/cron 死掉均不推告警 → 解锁上报/监控采样等
#      功能静默缺失 (f-24eb4a13 及同类)。
# 流程: ① wget -N 常规下载 (远程更新才拉取; 本地已有且有效时, 服务器
#          不可达也不阻断 — 沿用本地副本, 由内容校验统一裁决)
#      ② 内容校验 (_ValidateFile)
#      ③ 失败 → rm -f 删脏文件 + wget -O 强制重下一次 (无条件覆盖)
#      ④ 仍失败 → 删除文件返回 1 (不留脏文件给下次重装)
# 返回: 0 = 文件内容校验通过; 1 = 强制重下后仍不通过/下载失败
# 用法: FetchValidated <校验类型> <本地绝对路径> <URL>
#      (本地路径的 basename 须与 URL 的文件名一致 — wget -N -P 按此落盘)
# ============================================================
FetchValidated() {
    _fv_type="$1"
    _fv_file="$2"
    _fv_url="$3"
    _fv_dir="${_fv_file%/*}"
    [ "${_fv_dir}" = "${_fv_file}" ] && _fv_dir="."
    _fv_name="${_fv_file##*/}"

    # ① 常规下载 (退出码不直接判失败 — 见函数头注释)
    wget -N --timeout=60 --tries=3 -P "${_fv_dir}" "${_fv_url}" >/dev/null 2>&1 || true

    # ② 内容校验
    if _ValidateFile "${_fv_type}" "${_fv_file}"; then
        log debug "${_fv_name} 已下载并内容校验通过 (${_fv_type})"
        return 0
    fi

    # ③ 校验失败 = 本地脏文件残留或本次下载损坏 → 强制重下
    log warn "${_fv_name} 内容校验失败 (${_fv_type}: 空文件/截断/非预期格式), 强制删除后重新下载: ${_fv_url}"
    rm -f "${_fv_file}"
    if ! wget --timeout=60 --tries=3 -O "${_fv_file}" "${_fv_url}" >/dev/null 2>&1; then
        log error "${_fv_name} 强制重新下载失败: ${_fv_url}"
        rm -f "${_fv_file}"
        return 1
    fi
    if _ValidateFile "${_fv_type}" "${_fv_file}"; then
        log info "${_fv_name} 强制重下后内容校验通过 (${_fv_type})"
        return 0
    fi

    # ④ 下载源本身损坏
    log error "${_fv_name} 重新下载后校验仍失败 — 下载源可能损坏: ${_fv_url}"
    log error "${_fv_name} 内容前 200 字符: $(head -c 200 "${_fv_file}" 2>/dev/null)"
    rm -f "${_fv_file}"
    return 1
}

# 剥离所有非数字字符(保留小数点)，返回纯 float 字符串
sanitize_float() {
    echo "$1" | tr -d '\n\r' | sed 's/[^0-9.]//g'
}

# 剥离所有非数字字符，返回纯 integer
sanitize_int() {
    echo "$1" | tr -d '\n\r' | sed 's/[^0-9]//g'
}

# ============================================================
# 节点名清洗 — 生成可安全用于 API 调用 / URL / ServerStatus 的 slug
# 规则: 小写 | 空格/斜杠/点→'-' | 仅保留 [a-z0-9_-] | 压缩连续分隔符 | 去首尾分隔符
# ============================================================
SanitizeName() {
    printf '%s' "$1" \
        | tr 'A-Z' 'a-z' \
        | tr ' /.' '---' \
        | tr -cd 'a-z0-9_-' \
        | sed -E 's/([-_]){2,}/\1/g; s/^[-_]+//; s/[-_]+$//'
}

# ============================================================
# 节点名解析 — Step0_ApplyId 之后调用 (NODE_ID 已分配)
# 规则 (优先级):
#   1. 显式指定: 环境变量 NODE_NAME / ~/.env NODE_NAME / STAT_NAME (人工命名入口)
#   2. 动态节点: node_name = node_id ★面板分配的节点 ID, 稳定不变
#      — 对应 ServerStatus --alias (展示名): 面板上显示节点 ID, 与面板侧对齐
#      — node_id 由面板分配并持久化 (~/node.env), 重装不变
#      — alias 仅是展示名, 无唯一性约束 (stat 行主键是 -u=stat_user)
# 产出: node_name (非空保证: 极端情况下兜底 node_${NODE_ID})
# ============================================================
ResolveNodeName() {
    # 1. 显式指定 (人工命名入口): 环境变量 NODE_NAME > ~/.env NODE_NAME > STAT_NAME
    _nn="${NODE_NAME:-${STAT_NAME:-}}"

    # 2. 动态节点: node_name = node_id (面板分配, 与面板侧对齐)
    if [ -z "$_nn" ]; then
        _nn="${NODE_ID}"
        log info "动态生成 node_name: ${_nn} (= node_id)"
    fi

    node_name=$(SanitizeName "$_nn")
    [ -z "$node_name" ] && node_name="node_${NODE_ID}"   # 极端兜底: sanitize 后为空

    log info "node_name 已解析: ${node_name}"
}

# ============================================================
# 节点名持久化 — 三处同步, 供不同消费方式读取:
#   ~/node.env  → node_name="xxx"   (source ~/node.env 后直接用 $node_name)
#   ~/node.name → 单行纯文本        (cat ~/node.name 即可读, 供 systemd/监控/人工)
#   ~/node.json → node_name 字段     (jq -r '.node_name' ~/node.json)
# ============================================================
PersistNodeName() {
    [ -z "${node_name:-}" ] && { log warn "PersistNodeName: node_name 为空，跳过持久化"; return 0; }

    SetNodeEnv "node_name" "$node_name"
    # 节点类别显式化 — 与 STAT_USER 联动 (probeTask.sh IsDynamicNode 首选读此字段):
    #   STAT_USER 显式指定 → 固定节点 (人工命名, 不按 IP 检索, 探针采集跳过)
    #   未指定            → 动态节点 (-u=md5(IP), 探针采集; -g 检测仅作历史节点兜底)
    if [ -n "${STAT_USER:-}" ]; then
        SetNodeEnv "node_class" "static"
    else
        SetNodeEnv "node_class" "dynamic"
    fi

    printf '%s\n' "$node_name" > ~/node.name
    chmod 644 ~/node.name 2>/dev/null || true

    if [ -f ~/node.json ]; then
        _tmp_json=$(jq --arg nn "$node_name" '.node_name = $nn' ~/node.json 2>/dev/null) \
            && printf '%s\n' "$_tmp_json" > ~/node.json \
            || log warn "~/node.json 写入 node_name 失败 (文件可能损坏), 跳过"
    fi

    log info "node_name=${node_name} 已持久化 → ~/node.env | ~/node.name | ~/node.json"
}

# ============================================================
# stat 身份派生 (stat_user) — 外部项目"只知 IP"即可在公开 stat 数据中
# 定位本节点那一行: 检索主键 = -u (username 字段)
#   stat_user = md5(IP)  全量 32 位小写 hex ★IPv4 优先 (无 v4 用 v6), 零密钥
# 适用范围: 仅动态节点 (STAT_USER 未显式指定); 固定节点 (显式 STAT_USER) 的
#   真实 -u 是人工命名的 STAT_USER, md5(IP) 永远匹配不上 — 按 IP 检索契约
#   不适用 (plans/node-name-identity.md §1), 本函数直接跳过并清理历史残留
# 设计:
#   * 纯函数: 外部项目 hashlib.md5(IP) 一行代码即得 → 匹配公开数据的
#     username 字段命中本节点; 无需 pepper / NODE_ID / 面板信息
#   * 确定性: 重装 / 面板重置 / NODE_ID 复用 / 换组均不变 (只看 IP)
#   * 非粘性: 每次安装按当前 IP 重算 — 换 IP 自动换新身份,
#     服务端旧条目转 offline 待清理
#   * 已知取舍: md5(IPv4) 可被现成彩虹表反查 (代理 IP 本就是公开地址);
#     IP 不能从 stat 数据被"直接读出" — username 是 md5 值, 非明文 IP
#     ★复核备注 (f-9330d858, owner 裁定): 不视为问题 — 威胁模型未变, 维持现状;
#       若威胁模型变化, 按 plans/stat-ip-identity.md §7 演进 (HMAC / 面板下发)
#   * 零依赖: md5sum 属 coreutils (Debian 默认有), 无需 openssl
# IP 选择: node_ip (IPv4) 优先, 无则 node_ipv6; 归一化: 去空白/小写/去 %zone
#   (消费端必须用同样归一化与优先级, 见 plans/stat-ip-identity.md)
# 持久化 (仅为可读): ~/node.env (stat_user=) | ~/node.stat_user | ~/node.json (.stat_user)
# 失败策略: IP 为空 / md5sum 不可用 → 置空并告警, 不中断安装
#           (Step0_5 回退 USER=node_name, 代价: 外部无法按 IP 检索)
# ============================================================
# 清理历史动态安装残留的 stat_user 持久化 — 固定节点 (显式 STAT_USER) 切换用
# (node.env stat_user= 行 | ~/node.stat_user | ~/node.json .stat_user 字段;
#  消费端 tcpingCheck/proxyDiagnose 均有 md5(ip) 运行时兜底, 清理不影响行为)
# ============================================================
CleanupStaleStatUser() {
    # 每处清理各自接住退出码: 仅成功才计入 _stale, 失败单独告警 —
    # 否则残留与实际 -u (STAT_USER) 不符的 md5(IP) 检索键, 而日志宣称
    # 已清理, 运维被误导 (f-091442d2)
    _stale=0
    if grep -q '^stat_user=' ~/node.env 2>/dev/null; then
        if flock /tmp/nodeEnv.lock sed -i '/^stat_user=/d' ~/node.env 2>/dev/null; then
            _stale=1
        else
            log warn "node.env 清理 stat_user= 行失败 (磁盘满/文件只读?) — 请手动删除 ~/node.env 中该行, 否则残留与实际 -u 不符的误导性检索键"
        fi
    fi
    if [ -f ~/node.stat_user ]; then
        if rm -f ~/node.stat_user 2>/dev/null; then
            _stale=1
        else
            log warn "node.stat_user 删除失败 — 请手动删除, 否则残留与实际 -u 不符的误导性检索键"
        fi
    fi
    if [ -f ~/node.json ] && grep -q '"stat_user"' ~/node.json 2>/dev/null; then
        if _tmp_cj=$(jq 'del(.stat_user)' ~/node.json 2>/dev/null) \
            && printf '%s\n' "$_tmp_cj" > ~/node.json; then
            _stale=1
        else
            log warn "node.json 清理 stat_user 字段失败 — 请手动删除该字段, 否则残留与实际 -u 不符的误导性检索键"
        fi
    fi
    [ "${_stale}" = 1 ] && log info "已清理历史动态安装残留的 stat_user (成功的项; 失败项已单独 warn 告警, 不会静默)"
    return 0
}

DeriveStatIdentity() {
    stat_user=""

    # 固定节点 (显式 STAT_USER): 按 IP 检索契约不适用 — 不派生/不持久化 md5(IP),
    # 并清理历史残留, 避免发布与实际 -u (STAT_USER) 不符的误导性检索键 (f-0727fb17)
    if [ -n "${STAT_USER:-}" ]; then
        log info "固定节点 (STAT_USER 显式) — 跳过 stat_user 派生 (按 IP 检索契约不适用, stat 检索键 = STAT_USER)"
        CleanupStaleStatUser
        return 0
    fi

    _ident_ip="${node_ip:-${node_ipv6:-}}"
    [ -z "$_ident_ip" ] && { log error "DeriveStatIdentity: node_ip/node_ipv6 均为空, 跳过"; return 0; }

    # 归一化 — 消费端必须用同样规则 (小写/无空白/无 %zone)
    _ident_ip=$(printf '%s' "$_ident_ip" | tr -d '\n\r ' | tr 'A-F' 'a-f' | sed 's/%.*$//')

    if ! command -v md5sum >/dev/null 2>&1; then
        log error "md5sum 不可用 (coreutils 异常?) — stat_user 派生失败, USER 将回退 node_name"
        return 0
    fi

    _hex=$(printf '%s' "${_ident_ip}" | md5sum | awk '{print $1}')
    case "$_hex" in
        ''|*[!0-9a-f]*)
            log error "stat_user md5 计算异常 (hex='$_hex'), USER 将回退 node_name"
            return 0
            ;;
    esac

    stat_user="$_hex"

    # 持久化 (仅为可读; 真源始终是 IP, 每次安装重算覆盖)
    SetNodeEnv "stat_user" "$stat_user"
    printf '%s\n' "$stat_user" > ~/node.stat_user
    if [ -f ~/node.json ]; then
        _tmp_sj=$(jq --arg su "$stat_user" '.stat_user = $su' ~/node.json 2>/dev/null) \
            && printf '%s\n' "$_tmp_sj" > ~/node.json \
            || log warn "~/node.json 写入 stat_user 失败, 跳过"
    fi

    log info "stat_user=${stat_user} (= md5(${_ident_ip})) — 外部项目按 IP 同式派生即可检索; 已持久化到 node.env/node.stat_user/node.json"
}

# ============================================================
# ~/node.env 原子写入
# ============================================================
SetNodeEnv() {
    _key="$1"
    _value="$2"
    _env_file=~/node.env
    _lock_file=/tmp/nodeEnv.lock

    [ -f "$_env_file" ] || touch "$_env_file"

    flock "$_lock_file" sed -i "/^${_key}=/d" "$_env_file" 2>/dev/null || true
    echo "${_key}=\"${_value}\"" >> "$_env_file"
}

# ============================================================
# APT 锁清理 — 检测到 dpkg/apt 锁被占用时强制终止占用进程
# 策略: 停止服务 → 杀进程 → 清锁文件 → 修复 dpkg 状态
# ============================================================
WaitForAptLock() {
    log info "检查并清理 APT/dpkg 锁..."

    # ---- 1. 停止 unattended-upgrades 服务 ----
    if systemctl is-active unattended-upgrades >/dev/null 2>&1; then
        log warn "unattended-upgrades 正在运行，停止并禁用"
        systemctl stop unattended-upgrades 2>/dev/null || true
        systemctl disable unattended-upgrades 2>/dev/null || true
    fi

    # ---- 2. 查找并 SIGKILL 所有持有 apt/dpkg 锁的进程 ----
    _holders=$(ps aux 2>/dev/null | grep -E '(unattended-upgr|apt-get|apt |dpkg)' | grep -v grep || true)
    if [ -n "$_holders" ]; then
        log warn "发现占用 APT/dpkg 锁的进程，强制终止:"
        echo "$_holders" | while IFS= read -r _line; do
            _pid=$(echo "$_line" | awk '{print $2}')
            _cmd=$(echo "$_line" | awk '{for(i=11;i<=NF;i++) printf "%s ", $i; print ""}')
            log warn "  kill -9 PID=${_pid} (${_cmd})"
            kill -9 "$_pid" 2>/dev/null || true
        done
        sleep 1  # 等待内核回收资源
    fi

    # ---- 3. 清理残留锁文件 ----
    for _lock in \
        /var/lib/dpkg/lock-frontend \
        /var/lib/dpkg/lock \
        /var/lib/apt/lists/lock \
        /var/cache/apt/archives/lock; do
        if [ -f "$_lock" ]; then
            rm -f "$_lock"
            log debug "已清理锁文件: ${_lock}"
        fi
    done

    # ---- 4. 修复可能中断的 dpkg 状态 ----
    dpkg --configure -a >/dev/null 2>&1 || true

    # ---- 5. 最终验证 ----
    _holders=$(ps aux 2>/dev/null | grep -E '(unattended-upgr|apt-get|apt |dpkg)' | grep -v grep || true)
    if [ -n "$_holders" ]; then
        die "APT/dpkg 锁清理后仍有进程占用，请手动处理: ${_holders}"
    fi

    log info "APT/dpkg 锁已就绪"
}

# APT 安全包装器 — 先等待锁释放，再执行 apt-get 命令
# 用法: AptGet <apt-get 的所有参数>
# 例:   AptGet install -y -qq jq
# 增强: install/upgrade 类命令因包索引过期或镜像不同步
#       (404 Not Found / Failed to fetch / Unable to fetch /
#        Unable to locate package / Hash Sum mismatch) 失败时,
#       自动 apt-get update 刷新索引后原样重试一次 (2026-10-18 实例:
#       security.debian.org 池中 ca-certificates 旧版 .deb 已下架,
#       本地索引仍指向它 → 404, 重装即愈, 但当时无自愈逻辑直接中断);
#       重试仍失败则如实返回非零 — 刻意不用 --fix-missing, 缺包宁可
#       失败也不静默跳过 (避免 nginx 升级被 hold back 假成功)
AptGet() {
    WaitForAptLock
    _apt_out=$(DEBIAN_FRONTEND=noninteractive \
        apt-get -o Dpkg::Options::="--force-confold" "$@" 2>&1) && _apt_rc=0 || _apt_rc=$?
    if [ -n "$_apt_out" ]; then
        printf '%s\n' "$_apt_out"
    fi
    if [ "$_apt_rc" -eq 0 ]; then
        return 0
    fi

    # 仅对会下载 .deb 的命令做"刷新索引重试"; update 自身失败重试无意义
    case "$1" in
        install | reinstall | upgrade | full-upgrade | dist-upgrade) ;;
        *) return "$_apt_rc" ;;
    esac

    # 命中"索引过期/镜像不同步"特征才值得刷新索引重试, 其余错误原样上抛
    if ! printf '%s\n' "$_apt_out" | grep -qE \
        'Failed to fetch|Unable to fetch|Unable to locate|Hash Sum mismatch|Size mismatch|404[[:space:]]+Not Found'; then
        return "$_apt_rc"
    fi

    _apt_errs=$(printf '%s\n' "$_apt_out" | grep -E '^E:' | head -n 3 | tr '\n' ' ')
    log warn "apt-get $* 失败 (退出码=${_apt_rc}): ${_apt_errs:-未知错误}"
    log info "疑似包索引过期/镜像不同步, apt-get update 刷新索引后重试一次 ..."

    # 刷新索引; 若仍失败则清空 lists 强制全量重建 (镜像边缘节点元数据不一致时需要)
    WaitForAptLock
    if ! DEBIAN_FRONTEND=noninteractive \
        apt-get -o Dpkg::Options::="--force-confold" update -qq >/dev/null 2>&1; then
        log warn "apt-get update 失败, 清空 /var/lib/apt/lists 后强制重建 ..."
        rm -rf /var/lib/apt/lists/*
        WaitForAptLock
        DEBIAN_FRONTEND=noninteractive \
            apt-get -o Dpkg::Options::="--force-confold" update -qq >/dev/null 2>&1 || true
    fi

    # 原样重试 (不加 --fix-missing)
    WaitForAptLock
    _apt_out=$(DEBIAN_FRONTEND=noninteractive \
        apt-get -o Dpkg::Options::="--force-confold" "$@" 2>&1) && _apt_rc=0 || _apt_rc=$?
    if [ -n "$_apt_out" ]; then
        printf '%s\n' "$_apt_out"
    fi
    if [ "$_apt_rc" -ne 0 ]; then
        log error "apt-get $* 刷新索引后重试仍失败 (退出码=${_apt_rc})"
    fi
    return "$_apt_rc"
}

# ============================================================
# A. 环境读取与变量洗白映射
# ============================================================
LoadEnv() {
    log info "===== proxyInstall.sh ${VERSION} 启动 ====="

    # 0. 保存外部环境变量 (最高优先级)
    _ENV_NODE_ID="${NODE_ID:-}"
    _ENV_ROOT_DOMAIN="${ROOT_DOMAIN:-}"
    _ENV_NODE_LEVEL="${NODE_LEVEL:-}"
    _ENV_NODE_PORT="${NODE_PORT:-}"
    _ENV_V2_NAME="${V2_NAME:-}"
    _ENV_IS_NEW_VPS_INSTALL="${IS_NEW_VPS_INSTALL:-}"
    # ServerStatus 配置也支持 export 覆盖 .env
    _ENV_STAT_GID="${STAT_GID:-}"
    _ENV_STAT_USER="${STAT_USER:-}"
    _ENV_STAT_API_URL="${STAT_API_URL:-}"
    _ENV_STAT_API_PASSWORD="${STAT_API_PASSWORD:-}"
    _ENV_NODE_NAME="${NODE_NAME:-}"

    # 1. 加载 ~/.env (用户手工只读配置 — 全大写变量)
    if [ -f ~/.env ]; then
        # shellcheck disable=SC1090
        . ~/.env || die "加载 ~/.env 失败"
        log info "已加载 ~/.env"
    else
        die "~/.env 不存在，请先创建并填入必要配置"
    fi

    # 必需字段校验 — 缺失任何一个立即终止
    _missing=""
    [ -z "${API_TOKEN:-}" ]             && _missing="${_missing}  API_TOKEN             — 面板 API 认证 Token\n"
    [ -z "${API_URL:-}" ]               && _missing="${_missing}  API_URL               — 面板 API 地址\n"
    [ -z "${NODEHUB_URL:-}" ]           && _missing="${_missing}  NODEHUB_URL           — 节点资源下载地址\n"
    [ -z "${NODE_TRAFFIC_LIMIT:-}" ]    && _missing="${_missing}  NODE_TRAFFIC_LIMIT    — 月流量额度 (GB)\n"
    [ -z "${NODE_TRAFFIC_RESETDAY:-}" ] && _missing="${_missing}  NODE_TRAFFIC_RESETDAY — 流量重置日 (1-28)\n"
    [ -z "${NODE_COST:-}" ]             && _missing="${_missing}  NODE_COST             — 节点月成本\n"
    [ -z "${API_PANEL:-}" ]             && _missing="${_missing}  API_PANEL             — 面板类型 (ssp 或 srp)\n"
    if [ -n "$_missing" ]; then
        die "$(printf '%b' "以下必需环境变量未设置，请在 ~/.env 中配置:\n${_missing}")"
    fi

    # API_PANEL 校验
    case "${API_PANEL}" in
        ssp|srp) ;;
        *) die "API_PANEL 值无效: ${API_PANEL} — 仅支持 ssp 或 srp" ;;
    esac

    # URL 标准化
    _orig_api_url="${API_URL}" _orig_hub_url="${NODEHUB_URL}"
    case "$API_URL" in
        http*) ;;
        *) API_URL="https://${API_URL}" ;;
    esac
    case "$NODEHUB_URL" in
        http*) ;;
        *) NODEHUB_URL="https://${NODEHUB_URL}" ;;
    esac
    [ "$_orig_api_url" != "$API_URL" ]     && log debug "API_URL 标准化: ${_orig_api_url} → ${API_URL}"
    [ "$_orig_hub_url" != "$NODEHUB_URL" ] && log debug "NODEHUB_URL 标准化: ${_orig_hub_url} → ${NODEHUB_URL}"

    # 2. 加载 ~/node.env (脚本自动生成 — 全小写变量)
    if [ -f ~/node.env ]; then
        # shellcheck disable=SC1090
        . ~/node.env
        NODE_ID="${node_id:-${NODE_ID:-}}"
        log info "已加载 ~/node.env (NODE_ID=${NODE_ID:-未分配})"
        log debug "node.env 内容: $(grep -v '^\s*#' ~/node.env 2>/dev/null | grep -v '^\s*$' | tr '\n' ' ')"
    else
        log debug "~/node.env 不存在，首次安装"
    fi

    # 外部环境变量 NODE_ID 为最高优先级，覆盖 ~/.env 和 ~/node.env 的值
    [ -n "${_ENV_NODE_ID}" ] && NODE_ID="${_ENV_NODE_ID}" && log info "环境变量 NODE_ID=${NODE_ID} (最高优先级)"

    # ServerStatus 配置: export 覆盖 ~/.env (支持运行时切 group/user 模式)
    [ -n "${_ENV_STAT_GID}" ]           && STAT_GID="${_ENV_STAT_GID}"
    [ -n "${_ENV_STAT_USER}" ]          && STAT_USER="${_ENV_STAT_USER}"
    [ -n "${_ENV_STAT_API_URL}" ]       && STAT_API_URL="${_ENV_STAT_API_URL}"
    [ -n "${_ENV_STAT_API_PASSWORD}" ]  && STAT_API_PASSWORD="${_ENV_STAT_API_PASSWORD}"
    [ -n "${_ENV_NODE_NAME}" ]         && NODE_NAME="${_ENV_NODE_NAME}" && log info "环境变量 NODE_NAME=${NODE_NAME} (最高优先级)"

    # ----------------------------------------------------------
    # ~/.env 大写变量 → 透传（无默认值，由 panel 下发）
    # 命名空间隔离: ~/.env 全大写 | ~/node.env 全小写
    # ----------------------------------------------------------

    # ===========================================================
    # v2_name 解析 — 四层优先级
    #   1. 外部环境变量 V2_NAME (最高)
    #   2. ~/.env 中的 V2_NAME
    #   3. ~/node.env 中的 v2_name
    #   4. ~/node.json 中的 v2_name (最低)
    #   默认: 空 (由 panel 下发)
    # ===========================================================
    v2_name=""

    # 来源 4: ~/node.json (最低优先级)
    if [ -f ~/node.json ]; then
        _v2nj=$(jq -r '.v2_name // empty' ~/node.json 2>/dev/null || true)
        if [ -n "$_v2nj" ]; then
            v2_name="$_v2nj"
            log debug "v2_name 来源: ~/node.json = ${v2_name}"
        fi
    fi

    # 来源 3: ~/node.env
    if [ -f ~/node.env ]; then
        _v2ne=$(grep '^v2_name=' ~/node.env 2>/dev/null | tail -1 | sed 's/^v2_name="//;s/"$//' || true)
        if [ -n "$_v2ne" ]; then
            v2_name="$_v2ne"
            log debug "v2_name 来源: ~/node.env = ${v2_name}"
        fi
    fi

    # 来源 2: ~/.env (已被 source，变量名 V2_NAME)
    if [ -n "${V2_NAME:-}" ]; then
        v2_name="${V2_NAME}"
        log debug "v2_name 来源: ~/.env = ${v2_name}"
    fi

    # 来源 1: 外部环境变量 (最高优先级)
    if [ -n "${_ENV_V2_NAME:-}" ]; then
        v2_name="${_ENV_V2_NAME}"
        log info "v2_name 来源: 环境变量 = ${v2_name} (最高优先级)"
    fi

    log info "v2_name 最终值: ${v2_name:-空}"

    # 计费模式 (可选) — API v2.0.2 参数名改为 node_rxtx
    node_rxtx="${NODE_RXTX:-${NODE_RXTX_MODE:-}}"

    # 节点分组 (可选)
    node_group="${NODE_GROUP:-}"

    # 访问等级 (可选) — 环境变量 NODE_LEVEL > ~/.env 中的 NODE_LEVEL
    node_level="${_ENV_NODE_LEVEL:-${NODE_LEVEL:-}}"
    [ -n "${_ENV_NODE_LEVEL}" ] && log info "环境变量 NODE_LEVEL=${node_level} (最高优先级)"

    # 月流量额度 / 重置日 / 成本 (必填，已在上方校验)
    node_traffic_limit="${NODE_TRAFFIC_LIMIT}"
    node_traffic_resetday="${NODE_TRAFFIC_RESETDAY}"
    node_cost="${NODE_COST}"

    # 带宽 (可选)
    node_bandwidth="${NODE_BANDWIDTH:-}"

    # 排序权重 (可选)
    node_sort="${NODE_SORT:-}"

    # 流量倍率 (可选)
    node_traffic_rate="${NODE_TRAFFIC_RATE:-}"

    # 节点描述 (可选)
    node_info="${NODE_INFO:-}"

    # 节点名 (可选) — 显式指定优先; 动态节点默认 node_name = node_id (面板节点 ID)
    #   (对应 stat_client --alias 展示名; 按 IP 检索走 stat_user = md5(IP), 见 DeriveStatIdentity)
    # 优先级: 环境变量 NODE_NAME > ~/.env NODE_NAME > STAT_NAME > node_id
    # 解析在 Step1_Register 之后的 ResolveNodeName() 中完成
    # 节点侧随时读取: cat ~/node.name | source ~/node.env 后用 $node_name | jq .node_name ~/node.json

    # root_domain: 环境变量 ROOT_DOMAIN > ~/node.env (root_domain)
    root_domain="${root_domain:-${ROOT_DOMAIN:-}}"
    [ -n "${_ENV_ROOT_DOMAIN}" ] && root_domain="${_ENV_ROOT_DOMAIN}" && log info "环境变量 ROOT_DOMAIN=${root_domain} (最高优先级)"

    # node_level 三级优先级: 环境变量 > ~/.env > ~/node.json
    # (~/node.json 缓存在 Step1_Register 中读取，若当前 node_level 为空则用缓存值填充)

    # ===========================================================
    # NODE_PORT 解析 — 四层优先级
    #   1. 外部环境变量 NODE_PORT (最高)
    #   2. ~/.env 中的 NODE_PORT
    #   3. ~/node.env 中的 node_port
    #   4. ~/node.json 中的 node_port (最低)
    #   默认: 443
    # ===========================================================
    node_port="443"

    # 来源 4: ~/node.json (最低优先级)
    if [ -f ~/node.json ]; then
        _jp=$(jq -r '.node_port // empty' ~/node.json 2>/dev/null || true)
        if [ -n "$_jp" ]; then
            node_port="$_jp"
            log debug "NODE_PORT 来源: ~/node.json = ${node_port}"
        fi
    fi

    # 来源 3: ~/node.env
    if [ -f ~/node.env ]; then
        _nep=$(grep '^node_port=' ~/node.env 2>/dev/null | tail -1 | sed 's/^node_port="//;s/"$//' || true)
        if [ -n "$_nep" ]; then
            node_port="$_nep"
            log debug "NODE_PORT 来源: ~/node.env = ${node_port}"
        fi
    fi

    # 来源 2: ~/.env (已被 source，变量名 NODE_PORT)
    if [ -n "${NODE_PORT:-}" ]; then
        node_port="${NODE_PORT}"
        log debug "NODE_PORT 来源: ~/.env = ${node_port}"
    fi

    # 来源 1: 外部环境变量 (最高优先级)
    if [ -n "${_ENV_NODE_PORT}" ]; then
        node_port="${_ENV_NODE_PORT}"
        log info "NODE_PORT 来源: 环境变量 = ${node_port} (最高优先级)"
    fi

    # 数字校验
    node_port=$(sanitize_int "$node_port")
    [ -z "$node_port" ] && node_port=443

    log info "NODE_PORT 最终值: ${node_port}"

    log debug "透传变量汇总:"
    log debug "  v2_name=${v2_name:-空} node_rxtx=${node_rxtx:-空} node_group=${node_group:-空}"
    log debug "  node_level=${node_level:-空} node_sort=${node_sort:-空} node_traffic_rate=${node_traffic_rate:-空}"
    log debug "  node_bandwidth=${node_bandwidth:-空} node_info=${node_info:-空} root_domain=${root_domain:-空}"
    log debug "  node_traffic_limit=${node_traffic_limit} node_traffic_resetday=${node_traffic_resetday} node_cost=${node_cost} node_port=${node_port}"

    # ----------------------------------------------------------
    # 自动探测默认网卡并持久化到 ~/node.env
    # ----------------------------------------------------------
    _detected_net_card=$(ip route show default 2>/dev/null | awk '{print $5}' | head -1)
    NET_CARD="${net_card:-${_detected_net_card}}"
    [ -n "${NET_CARD}" ] && SetNodeEnv "net_card" "${NET_CARD}"

    log info "变量加载完成 — v2_name=${v2_name:-空} node_rxtx=${node_rxtx:-空} NET_CARD=${NET_CARD}"

    # 全新安装判定: ~/node.json 不存在 = 全新 (node.json 在 Step1_Register 才创建)
    # 后续步骤据此判断是否为首次安装, 避免重复安装时重复注入
    if [ -f ~/node.json ]; then
        IS_NEW_VPS_INSTALL=false
        log info "检测到 ~/node.json → 重复安装 (IS_NEW_VPS_INSTALL=false)"
    else
        IS_NEW_VPS_INSTALL=true
        log info "~/node.json 不存在 → 全新安装 (IS_NEW_VPS_INSTALL=true)"
    fi

    # 环境变量 IS_NEW_VPS_INSTALL 为最高优先级，覆盖自动探测结果
    # 支持值 (大小写不敏感): true/1/yes → true | false/0/no → false | 其他 → 忽略并告警
    if [ -n "${_ENV_IS_NEW_VPS_INSTALL:-}" ]; then
        case "$(echo "$_ENV_IS_NEW_VPS_INSTALL" | tr 'A-Z' 'a-z')" in
            true|1|yes)
                IS_NEW_VPS_INSTALL=true
                log info "环境变量 IS_NEW_VPS_INSTALL=true (最高优先级)"
                ;;
            false|0|no)
                IS_NEW_VPS_INSTALL=false
                log info "环境变量 IS_NEW_VPS_INSTALL=false (最高优先级)"
                ;;
            *)
                log warn "环境变量 IS_NEW_VPS_INSTALL 值无效: \"${_ENV_IS_NEW_VPS_INSTALL}\" (仅支持 true/false/yes/no/1/0)，忽略并使用自动探测值: ${IS_NEW_VPS_INSTALL}"
                ;;
        esac
    fi
    log info "IS_NEW_VPS_INSTALL 最终值: ${IS_NEW_VPS_INSTALL}"

}

# ============================================================
# B. 硬件与网络信息动态采集
# ============================================================

GetPublicIp() {
    _ip=""
    _ip=$(curl -sS --connect-timeout 10 --max-time 15 -4 https://api.ip.sb 2>/dev/null) || true
    [ -z "$_ip" ] && _ip=$(curl -sS --connect-timeout 10 --max-time 15 -4 https://ifconfig.me 2>/dev/null) || true
    echo "$_ip" | tr -d '\n\r '
}

GetPublicIpv6() {
    _ip=""
    _ip=$(curl -sS --connect-timeout 10 --max-time 15 -6 https://api.ip.sb 2>/dev/null) || true
    [ -z "$_ip" ] && _ip=$(curl -sS --connect-timeout 10 --max-time 15 -6 https://ifconfig.me 2>/dev/null) || true
    echo "$_ip" | tr -d '\n\r '
}

# 硬件信息采集 — 输出全部为 node_xxx 纯数字变量
ProbeHardware() {
    log info "开始硬件信息采集"

    # node_cpu: CPU 核心数 (integer)
    node_cpu=$(nproc 2>/dev/null || echo 1)
    node_cpu=$(sanitize_int "$node_cpu")
    [ -z "$node_cpu" ] || [ "$node_cpu" -lt 1 ] && node_cpu=1

    # node_memory: 内存大小 GB (float)
    node_memory=$(awk '/MemTotal/ {printf "%.1f", $2/1048576}' /proc/meminfo 2>/dev/null || echo "0")
    node_memory=$(sanitize_float "$node_memory")
    [ -z "$node_memory" ] && node_memory=0

    # node_disk: 磁盘大小 GB (float)
    node_disk=$(df -BG / 2>/dev/null | awk 'NR==2 {print $2}')
    node_disk=$(sanitize_float "$node_disk")
    [ -z "$node_disk" ] && node_disk=0

    # 公网 IP
    node_ip=$(GetPublicIp)
    node_ipv6=$(GetPublicIpv6)
    log debug "公网 IP 探测: IPv4=${node_ip:-空} IPv6=${node_ipv6:-空}"

    log info "硬件采集完成 — node_cpu=${node_cpu} node_memory=${node_memory} node_disk=${node_disk} node_ip=${node_ip}"
}

# ============================================================
# 系统版本探测 — 输出 node_os 变量, 格式: "发行版名 主版本号"
# 例: debian 12 / debian 13 / centos 7 / centos 8 / ubuntu 22.04 /
#     rocky 9 / almalinux 9 / fedora 39 / amzn 2
# 探测链 (依次兜底):
#   1. /etc/os-release  (systemd 标准, 现代发行版均具备)
#   2. /etc/*-release   (传统发行版描述文件)
#   3. uname            (最终兜底)
# ============================================================
ProbeOS() {
    log info "开始系统版本探测"

    node_os=""
    _os_id=""
    _os_ver=""

    # 1. 优先解析 /etc/os-release — 逐行提取 ID / VERSION_ID, 避免污染当前 shell
    if [ -f /etc/os-release ]; then
        _os_id=$(grep -E '^ID=' /etc/os-release 2>/dev/null | head -1 \
            | sed -E "s/^ID=[\"']?//; s/[\"']$//" | tr 'A-Z' 'a-z')
        _os_ver=$(grep -E '^VERSION_ID=' /etc/os-release 2>/dev/null | head -1 \
            | sed -E "s/^VERSION_ID=[\"']?//; s/[\"']$//")
        if [ -n "$_os_id" ] && [ -n "$_os_ver" ]; then
            node_os="${_os_id} ${_os_ver}"
            log info "系统版本探测完成 (os-release): ${node_os}"
            return 0
        fi
    fi

    # 2. 兜底: 解析传统 /etc/*-release 描述文件
    for _rel_file in /etc/centos-release /etc/redhat-release /etc/system-release; do
        [ -f "$_rel_file" ] || continue
        _rel_line=$(head -1 "$_rel_file" 2>/dev/null || true)
        [ -n "$_rel_line" ] || continue
        _os_id=$(echo "$_rel_line" | awk '{print tolower($1)}')
        _os_ver=$(echo "$_rel_line" | grep -oE '[0-9]+(\.[0-9]+)?' | head -1)
        if [ -n "$_os_id" ] && [ -n "$_os_ver" ]; then
            node_os="${_os_id} ${_os_ver}"
            log info "系统版本探测完成 (${_rel_file}): ${node_os}"
            return 0
        fi
    done

    # /etc/debian_version — 仅含版本号, 发行版名固定为 debian
    if [ -f /etc/debian_version ]; then
        _os_ver=$(grep -oE '[0-9]+(\.[0-9]+)?' /etc/debian_version 2>/dev/null | head -1 || true)
        if [ -n "$_os_ver" ]; then
            node_os="debian ${_os_ver}"
            log info "系统版本探测完成 (debian_version): ${node_os}"
            return 0
        fi
    fi

    # 3. 最终兜底: 内核信息
    node_os="unknown $(uname -s 2>/dev/null || echo os) $(uname -r 2>/dev/null || echo unknown)"
    log warn "系统版本探测不完整, 使用内核信息: ${node_os}"
}

# ============================================================
# OpenSSL 版本探测 — 输出 node_openssl 变量, 格式: "主版本号.次版本号"
# 例: 3.5 / 3.6 / 3.0 / 1.1.1
# 探测链: openssl CLI → 库链接信息 (openssl version -a) → unknown
# 注: nginx 安装会拉入 openssl 依赖, 此处通常可获取到版本
# ============================================================
ProbeOpenSSL() {
    log info "开始 OpenSSL 版本探测"

    node_openssl=""

    # 1. 优先 openssl version CLI
    if command -v openssl >/dev/null 2>&1; then
        # openssl version 输出例: "OpenSSL 3.5.0 (beta) ..." → 提取首个 x.y.z
        _openssl_full=$(openssl version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -1 || true)
        if [ -n "$_openssl_full" ]; then
            # 截取主.次版本号 (如 3.5.0 → 3.5, 1.1.1 → 1.1)
            node_openssl=$(echo "$_openssl_full" | awk -F. '{print $1"."$2}')
            log info "OpenSSL 版本探测完成: ${node_openssl} (${_openssl_full})"
            return 0
        fi
    fi

    # 2. 兜底: 未知
    node_openssl="unknown"
    log warn "OpenSSL 版本探测失败 (openssl 命令不可用或解析失败), 标记为 unknown"
}

# 地理位置探测 — 优先 ip-api.com，兜底 ipinfo.io
ProbeGeo() {
    log info "开始地理位置探测"

    # 如果 ~/.env 已显式配置，优先使用
    if [ -n "${NODE_COUNTRY:-}" ]; then
        node_country="${NODE_COUNTRY}"
        node_city="${NODE_CITY:-}"
        node_country_code="${NODE_COUNTRY_CODE:-un}"
        log info "使用 ~/.env 中的地理位置: ${node_country}/${node_city}/${node_country_code}"
        return 0
    fi

    # 1) 优先 ip-api.com (直接返回准确英文 country/city/countryCode)
    geo_response=$(curl -sS --connect-timeout 10 --max-time 15 \
        "http://ip-api.com/json/${node_ip}?fields=country,city,countryCode" 2>/dev/null) || true
    log debug "ip-api.com 响应: ${geo_response:-空}"

    if [ -n "$geo_response" ]; then
        node_country=$(echo "$geo_response" | jq -r '.country // empty' 2>/dev/null || echo "")
        node_city=$(echo "$geo_response" | jq -r '.city // empty' 2>/dev/null || echo "")
        node_country_code=$(echo "$geo_response" | jq -r '.countryCode // empty' 2>/dev/null || echo "" | tr 'A-Z' 'a-z')
        if [ -n "$node_country" ]; then
            log info "ip-api.com 地理位置解析成功"
        fi
    fi

    # 2) 兜底 ipinfo.io (支持 IPv4/IPv6，无需 token 即可获取 country/city/org)
    if [ -z "${node_country:-}" ] || [ "$node_country" = "Unknown" ]; then
        log info "ip-api.com 未返回有效结果，尝试 ipinfo.io 兜底"
        geo_response=$(curl -sS --connect-timeout 10 --max-time 15 \
            "https://ipinfo.io/${node_ip}/json" 2>/dev/null) || true
        log debug "ipinfo.io 响应: ${geo_response:-空}"

        if [ -n "$geo_response" ]; then
            # ipinfo.io 只返回 ISO 国家代码 (如 KR/JP)，小写存储为 country_code
            _geo_country=$(echo "$geo_response" | jq -r '.country // empty' 2>/dev/null || echo "")
            node_city=$(echo "$geo_response" | jq -r '.city // empty' 2>/dev/null || echo "")
            if [ -n "$_geo_country" ]; then
                node_country_code=$(echo "$_geo_country" | tr 'A-Z' 'a-z')
                node_country="$_geo_country"
                node_city="${node_city:-Unknown}"
                log info "ipinfo.io 地理位置解析成功"
            fi
        fi
    fi

    # 兜底默认值
    node_country="${node_country:-Unknown}"
    node_city="${node_city:-Unknown}"
    node_country_code="${node_country_code:-un}"

    log info "地理位置探测完成 — ${node_country}/${node_city}/${node_country_code}"
}

# ============================================================
# 基础系统调优
# ============================================================
EnsureSshKeyLogin() {
    _ssh_public_key="ssh-rsa AAAAB3NzaC1yc2EAAAABJQAAAQEAoilQplZNXd1Xz+nyKAq5zDyhM0fsi0PscCpF99jSvGtUmvkT04+JcSD1QkNMLSEg1hx6i5XgK/UYFY2LAQx6Me6oVz1jGyJg2elNBBEZyapTLSsKE5v9RZWBRygGsArvI1lshsSIu/T9b8njCPv7tqFrivMTCKjSA2Te9fgF3539wwep4OhK1ZdHmTpCpM4M0Mh4S1U/rPucBlpbY4s+L0kloHV7ZkZ6IvtbTKLqwIvJoDYNKU74sKCAT2gX2k8v5RGjowQyKlDt7V0JAlxafhBSza5c1ju9s1yCCxqVtCysJxnvfMGM0SFg/bGAwjiFzQtbpbvzAbSS3y2/VaE1uQ== qq@qq.com"
    _ssh_dir="${HOME:-/root}/.ssh"
    _authorized_keys="${_ssh_dir}/authorized_keys"

    log info "检查 SSH key 登录配置"

    umask 077
    mkdir -p "$_ssh_dir"
    touch "$_authorized_keys"
    chmod 700 "$_ssh_dir" 2>/dev/null || true
    chmod 600 "$_authorized_keys" 2>/dev/null || true

    if grep -Eq '(^|[[:space:]])(ssh-rsa|ssh-ed25519|ecdsa-sha2-nistp[0-9]+|sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com)[[:space:]]' "$_authorized_keys"; then
        log info "SSH key 登录已设置，跳过写入"
        return 0
    fi

    printf '%s\n' "$_ssh_public_key" >> "$_authorized_keys"
    chmod 600 "$_authorized_keys" 2>/dev/null || true
    log info "SSH key 登录未设置，已写入 ${_authorized_keys}"
}

# ============================================================
# 代理节点内核网络调优 — 修复高并发场景下 conntrack 打满导致死锁
#   * nf_conntrack_max 抬高到 262144 (默认 8192 在多用户代理下秒级打满
#     → 海量丢包 → 内存耗尽 → 硬死锁, 这正是历史宕机的根因)
#   * 缩短 conntrack 各状态超时, 加速表项回收
#   * somaxconn / syn_backlog 提升握手队列
#   * 小内存节点 (<2GB) 自动创建 swap 兜底, 防内存尖峰硬挂
# 写入独立文件 /etc/sysctl.d/99-nodehub-proxy.conf, 不污染 sysctl.conf
# ============================================================
TuneKernelForProxy() {
    log info "开始代理节点内核网络调优"

    _tune_file=/etc/sysctl.d/99-nodehub-proxy.conf
    mkdir -p /etc/sysctl.d /etc/modprobe.d /etc/modules-load.d

    # ---- 1) conntrack + 网络栈调优 (覆盖式写入, 幂等) ----
    cat > "$_tune_file" <<'SYSCTL_EOF'
# ---- NodeHub 代理节点内核调优 (由 proxyInstall.sh 维护, 勿手动编辑) ----
# 连接跟踪表 — 默认 8192 在多用户代理下秒级打满 → 海量丢包 → 死锁
net.netfilter.nf_conntrack_max=262144
net.netfilter.nf_conntrack_tcp_timeout_established=7200
net.netfilter.nf_conntrack_tcp_timeout_time_wait=30
net.netfilter.nf_conntrack_tcp_timeout_close_wait=30
net.netfilter.nf_conntrack_tcp_timeout_fin_wait=30
net.netfilter.nf_conntrack_tcp_timeout_syn_sent=30
# 高并发握手队列
net.core.somaxconn=65535
net.ipv4.tcp_max_syn_backlog=65535
# TIME_WAIT 复用 (代理转发场景, 大量短连接)
net.ipv4.tcp_tw_reuse=1
# 低 swappiness — 小内存节点有 swap 时仅作兜底; 无 swap 时为 no-op, 不影响转发
vm.swappiness=10
SYSCTL_EOF

    # nf_conntrack_buckets 仅在模块加载时可设 (运行时只读), 写 modprobe.d 供下次加载生效
    cat > /etc/modprobe.d/nodehub-nf_conntrack.conf <<'MODPROBE_EOF'
# NodeHub: nf_conntrack hash buckets = max/4 (仅在模块加载时生效, 改后需重启)
options nf_conntrack hashsize=65536
MODPROBE_EOF

    # ---- 1.5) 显式加载 nf_conntrack 模块 ----
    # net.netfilter.nf_conntrack_* 的 sysctl 键仅在模块加载后才存在; 全新 KVM 节点
    # 上模块按需加载未被触发 (本脚本只加 plain ACCEPT 规则, 不依赖 conntrack; 亦无
    # Docker/TPROXY) → sysctl -p 因 6 个 conntrack 键不存在而退出 1 (其余键已应用,
    # sysctl -p 是"全量尝试, 任一缺失即非零") → 逐条回退时 6 行全 warn
    # (2026-10-20 节点1324 告警根因; 逐条 warn 又被 TG 节流吞掉, 只见第一条)。
    #   * modprobe 立即拉起 → 键就位, 本轮 sysctl -p 即成功; hashsize 参数同时生效
    #   * /etc/modules-load.d 保证重启后 systemd-modules-load 先于 systemd-sysctl
    #     加载 (sysctl.service After=modules-load.service), 开机即应用调优 —
    #     否则模块在 systemd-sysctl 之后才被按需加载时, sysctl.d 中的值无人补应用
    #     → conntrack_max 回落默认值, "conntrack 打满死锁" 防护失效
    # 容器/OpenVZ (共享内核, 模块不可加载): modprobe 失败仅 debug 留痕,
    # 下方逐条回退按 "键不存在 → debug 跳过" 分流, 不按 warn 刷 TG (环境限制, 非故障)
    if command -v modprobe >/dev/null 2>&1; then
        modprobe nf_conntrack 2>/dev/null \
            || log debug "modprobe nf_conntrack 失败 (容器/共享内核?), conntrack 调优将按可用性跳过"
    fi
    cat > /etc/modules-load.d/nodehub-nf_conntrack.conf <<'MODLOAD_EOF'
# NodeHub: 开机由 systemd-modules-load 加载, 先于 systemd-sysctl 运行,
# 保证 /etc/sysctl.d/99-nodehub-proxy.conf 的 conntrack 键开机即可应用
nf_conntrack
MODLOAD_EOF

    # 应用 sysctl — 单独加载本文件 (不碰 sysctl.conf, 避免被其中的空值/坏行影响)
    if ! sysctl -p "$_tune_file" >/dev/null 2>&1; then
        log warn "sysctl -p $_tune_file 失败, 逐条应用"
        grep -vE '^[[:space:]]*#|^[[:space:]]*$' "$_tune_file" 2>/dev/null | while IFS= read -r _line; do
            _k=${_line%%=*}
            _proc_k=$(printf '%s' "$_k" | tr '.' '/')
            if [ ! -e "/proc/sys/${_proc_k}" ]; then
                log debug "sysctl 键不存在, 跳过: ${_k} (模块未加载/容器环境; sysctl.d 已持久化, 模块可用后 sysctl --system 可补应用)"
                continue
            fi
            sysctl -w "$_line" >/dev/null 2>&1 || log warn "sysctl 应用失败: $_line"
        done
    fi
    log info "内核网络调优已写入 $_tune_file 并应用 (nf_conntrack_max=262144)"

    # ---- 2) 小内存节点自动创建 swap (防内存尖峰直接硬挂) ----
    _mem_mb=$(awk '/MemTotal/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)
    _has_swap=$(swapon --show 2>/dev/null | wc -l)
    if [ "${_has_swap}" -ge 1 ]; then
        log debug "已存在 swap, 跳过创建"
        return 0
    fi

    # 仅在根分区为 ext4/xfs 时创建 (btrfs/zfs 需特殊处理)
    _root_fs=$(findmnt -no FSTYPE / 2>/dev/null || echo "")
    case "$_root_fs" in
        ext4|xfs) ;;
        *)
            log info "根文件系统 ${_root_fs:-(未知)} 不适合直接建 swapfile, 跳过 swap 创建"
            return 0
            ;;
    esac

    if [ "${_mem_mb}" -gt 0 ] && [ "${_mem_mb}" -lt 2048 ]; then
        _swap_file=/swapfile
        _swap_size_mb=2048   # 小节点统一 2GB 兜底
        _disk_free_mb=$(df -BM --output=avail / 2>/dev/null | tail -1 | tr -dc '0-9')
        if [ -n "${_disk_free_mb}" ] && [ "${_disk_free_mb}" -lt 3072 ]; then
            log warn "磁盘剩余 ${_disk_free_mb}MB < 3GB, 跳过 swap 创建 (避免写满磁盘)"
            return 0
        fi

        log info "创建 swap (${_swap_file}, ${_swap_size_mb}MB) — 内存 ${_mem_mb}MB 无 swap, 加兜底"
        if dd if=/dev/zero of="${_swap_file}" bs=1M count="${_swap_size_mb}" status=none 2>/dev/null \
           || fallocate -l "${_swap_size_mb}M" "${_swap_file}" 2>/dev/null; then
            chmod 600 "${_swap_file}" 2>/dev/null || true
            if mkswap "${_swap_file}" >/dev/null 2>&1 && swapon "${_swap_file}" 2>/dev/null; then
                grep -q "^${_swap_file} " /etc/fstab 2>/dev/null || \
                    echo "${_swap_file} none swap sw 0 0" >> /etc/fstab
                # swappiness=10 已随 $_tune_file 的 heredoc 持久化, 并由上方 sysctl -p 应用;
                # 此处不再单独 sysctl -w / echo (重装覆盖 heredoc 后仍保留, 不再丢失)。
                log info "swap 已创建并启用 (${_swap_size_mb}MB), 已写入 /etc/fstab (swappiness=10 见 $_tune_file)"
            else
                log warn "swap 启用失败, 清理残留文件"
                rm -f "${_swap_file}" 2>/dev/null || true
            fi
        else
            # dd 中途失败 (如磁盘写满) 会残留部分写入的 swapfile 继续占磁盘, 可能反过来
            # 阻碍恢复 — 与上方 mkswap/swapon 失败分支一致, 清理残留 (此分支未 swapon, 删除安全)
            log warn "swap 文件创建失败, 清理残留文件"
            rm -f "${_swap_file}" 2>/dev/null || true
        fi
    else
        log debug "内存 ${_mem_mb}MB >= 2GB, 跳过 swap 创建"
    fi
}

# ============================================================
# BBR 拥塞控制启用 — 检测未启用时下载并执行独立脚本 scripts/bbr_install.sh
#   * 检测: 运行时拥塞控制算法是否为 bbr (已启用 → 直接跳过, 不发起网络请求)
#   * 安装: FetchValidated 下载 ${NODEHUB_URL}/scripts/bbr_install.sh
#           (非空 + #! 开头内容校验, 脏文件强制重下) 后 sh 执行
#   * 子脚本职责: 内核版本/tcp_bbr 模块支持检测 → modprobe → sysctl.d 覆盖式
#     持久化 (fq + bbr, 不产生重复行) → 清理 sysctl.conf 旧追加行 →
#     sysctl -w 即时生效 → 复验 (详见 scripts/bbr_install.sh, 亦可人工单跑)
#   * 失败不中断安装: BBR 是传输优化而非节点运行必需 (老内核/OpenVZ 共享
#     内核等场景无法启用), log error 告警 (推 Telegram) 后继续主流程
# ============================================================
EnsureBBR() {
    # 1. 已启用 → 幂等跳过 (不下载脚本, 不发起网络请求)
    if sysctl net.ipv4.tcp_congestion_control 2>/dev/null | grep -q bbr; then
        log info "BBR 已启用，跳过"
        return 0
    fi

    log info "检测到 BBR 未启用, 下载独立安装脚本 bbr_install.sh..."

    _bbr_script=/tmp/bbr_install.sh
    FetchValidated script "${_bbr_script}" "${NODEHUB_URL}/scripts/bbr_install.sh" \
        || { log error "bbr_install.sh 下载或校验失败 (非空+#! 开头, 已尝试强制重下): ${NODEHUB_URL}/scripts/bbr_install.sh — BBR 未启用, 继续安装"; return 0; }
    chmod +x "${_bbr_script}"

    # 2. 执行独立脚本 (子进程内独立 set -eu; 失败仅告警不中断主流程)
    if sh "${_bbr_script}"; then
        log info "BBR 已由独立脚本 bbr_install.sh 启用"
    else
        log error "bbr_install.sh 执行失败 — BBR 未启用 (内核 < 4.9 / OpenVZ 共享内核 / sysctl 只读?), 节点仍可正常运行 (详见上方脚本日志)"
    fi
}

InitSystem() {
    log info "开始系统基础调优"
    log debug "系统信息: $(uname -a)"
    log debug "当前用户: $(whoami) 工作目录: $(pwd)"

    ( trap - EXIT; EnsureSshKeyLogin ) > /tmp/ssh-key-init.log 2>&1 &
    _ssh_key_pid=$!
    log info "SSH key 登录检测已后台启动 (PID=${_ssh_key_pid})，输出: /tmp/ssh-key-init.log"

    timedatectl set-timezone Asia/Shanghai 2>/dev/null || \
        ln -sf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime
    log info "时区已设为 Asia/Shanghai"

    # BBR 拥塞控制 — 未启用时由独立脚本 bbr_install.sh 安装
    # (检测/持久化/清理 sysctl.conf 旧行/复验均在该子脚本, 亦可人工单跑)
    EnsureBBR

    if [ "$(ulimit -n)" -lt 65535 ]; then
        {
            echo "* soft nofile 65535"
            echo "* hard nofile 65535"
        } > /etc/security/limits.d/nofile.conf
        log info "ulimit 已调整为 65535"
    fi

    # 代理节点专用内核调优 (conntrack / swap) — 修复高并发下 conntrack 打满死锁
    TuneKernelForProxy

    id www-data >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin www-data
    log info "www-data 用户就绪"

    AptGet update -qq
    command -v jq >/dev/null 2>&1     || AptGet install -y -qq jq
    command -v curl >/dev/null 2>&1   || AptGet install -y -qq curl
    command -v vnstat >/dev/null 2>&1 || AptGet install -y -qq vnstat

    # Nginx: 先安装系统默认版本, 后续由 EnsureNginxLatest 升级
    # 若检测到管理面板则跳过 nginx 安装 — 面板自行管理
    if [ -z "${_PANEL_DETECTED:-}" ]; then
        command -v nginx >/dev/null 2>&1  || AptGet install -y -qq nginx
    else
        log info "检测到面板 ${_PANEL_DETECTED}，跳过 nginx 安装 (由面板管理)"
    fi

    log info "预先停止 xray 服务"
    [ -z "${_PANEL_DETECTED:-}" ] && systemctl stop nginx 2>/dev/null || true
    systemctl stop xray 2>/dev/null || true

    log info "基础系统调优完成"
}

# ============================================================
# B0. 面板检测 — 检测 1Panel / 宝塔 (btpanel) / AA Panel
# 设置 _PANEL_DETECTED (显示用) 和 _PANEL_TYPE (脚本分派用)
# _PANEL_TYPE: "1panel" | "btpanel" | "aapanel" | "" (无面板)
# 检测到面板后自动 source 对应的配置脚本
# ============================================================
DetectPanel() {
    _PANEL_DETECTED=""
    _PANEL_TYPE=""

    # 1Panel — 官方 CLI / systemd 服务 (不依赖目录, 避免 /opt/1panel 残留/同名项目误报)
    if command -v 1pctl >/dev/null 2>&1 \
       || systemctl is-active 1panel >/dev/null 2>&1; then
        _PANEL_DETECTED="1Panel"
        _PANEL_TYPE="1panel"
    fi

    # 宝塔面板 (btpanel) — bt CLI / systemd 服务
    if command -v bt >/dev/null 2>&1 \
       || systemctl is-active bt >/dev/null 2>&1; then
        [ -n "$_PANEL_DETECTED" ] && _PANEL_DETECTED="${_PANEL_DETECTED} + "
        _PANEL_DETECTED="${_PANEL_DETECTED}宝塔面板(btpanel)"
        [ -z "$_PANEL_TYPE" ] && _PANEL_TYPE="btpanel"
    fi

    # AA Panel — systemd 服务
    if systemctl is-active aapanel >/dev/null 2>&1; then
        [ -n "$_PANEL_DETECTED" ] && _PANEL_DETECTED="${_PANEL_DETECTED} + "
        _PANEL_DETECTED="${_PANEL_DETECTED}AA Panel"
        _PANEL_TYPE="aapanel"
    fi

    if [ -n "$_PANEL_DETECTED" ]; then
        log info "============================================================"
        log info "  🔧 检测到面板: ${_PANEL_DETECTED} (类型: ${_PANEL_TYPE})"
        log info "  将使用面板专用脚本配置 Nginx 代理"
        log info "============================================================"

        # 持久化面板类型到 ~/node.env
        SetNodeEnv "panel_type" "${_PANEL_TYPE}"
        SetNodeEnv "panel_detected" "${_PANEL_DETECTED}"

        # source 面板配置脚本
        # 查找路径: 1) 脚本同目录/panels  2) /tmp/panels  3) ~/panels  4) 从 NODEHUB_URL 下载到 ~/panels
        _panel_dir=""
        for _d in "$(cd "$(dirname "$0")" 2>/dev/null && pwd)/panels" "/tmp/panels" "$HOME/panels"; do
            # 用 -s (非空) 而非 -f: 历史失败下载会留下 0 字节空文件, [ -f ] 会误判为"已存在"并跳过重下,
            # 导致 source 空文件后函数未定义 → set -u 触发 "_TRANSPORT_MODE: parameter not set" 退出。
            if [ -s "${_d}/panel-common.sh" ]; then
                _panel_dir="$_d"
                break
            fi
        done

        # 仍未找到 → 从 NODEHUB_URL 下载
        if [ -z "$_panel_dir" ] && [ -n "${NODEHUB_URL:-}" ]; then
            _dl_dir="$HOME/panels"
            mkdir -p "$_dl_dir"
            for _f in panel-common.sh panel-1panel.sh panel-btpanel.sh; do
                wget -q --timeout=30 --tries=2 -O "${_dl_dir}/${_f}" "${NODEHUB_URL}/panels/${_f}" 2>/dev/null || true
            done
            if [ -s "${_dl_dir}/panel-common.sh" ]; then
                _panel_dir="$_dl_dir"
                log info "面板脚本已从 ${NODEHUB_URL}/panels/ 下载到 ${_dl_dir}"
            fi
        fi

        # 加载 panel-common.sh (共享函数, 必需)
        if [ -n "$_panel_dir" ] && [ -s "${_panel_dir}/panel-common.sh" ]; then
            # shellcheck disable=SC1090
            . "${_panel_dir}/panel-common.sh"
            log info "已加载 panel-common.sh"
        else
            log warn "panel-common.sh 未找到且下载失败，降级为无面板模式"
            _PANEL_TYPE=""
        fi

        # 加载面板专用脚本 (依赖 panel-common.sh 已加载)
        case "${_PANEL_TYPE}" in
            1panel)
                if [ -f "${_panel_dir}/panel-1panel.sh" ]; then
                    # shellcheck disable=SC1090
                    . "${_panel_dir}/panel-1panel.sh"
                    log info "已加载 panel-1panel.sh"
                else
                    log warn "panel-1panel.sh 未找到，降级为无面板模式"
                    _PANEL_TYPE=""
                fi
                ;;
            btpanel|aapanel)
                if [ -f "${_panel_dir}/panel-btpanel.sh" ]; then
                    # shellcheck disable=SC1090
                    . "${_panel_dir}/panel-btpanel.sh"
                    log info "已加载 panel-btpanel.sh"
                else
                    log warn "panel-btpanel.sh 未找到，降级为无面板模式"
                    _PANEL_TYPE=""
                fi
                ;;
        esac
    else
        log info "未检测到管理面板 (1Panel/宝塔/AA Panel)"
    fi

    # ----------------------------------------------------------
    # 冲突预检: 检测到面板但 node_port=443 → 直接报错终止
    # 面板自身占用 443, 代理无法监听该端口 (走 die 会触发 Telegram 通知)
    # ----------------------------------------------------------
    if [ -n "${_PANEL_TYPE:-}" ] && [ "${node_port}" = "443" ]; then
        die "检测到面板(${_PANEL_DETECTED})且 node_port=443: 面板自身占用 443, 代理无法监听该端口, 安装中止以避免冲突。请在 ~/.env 设置 NODE_PORT=<非443>(如 2053) 后重跑。"
    fi
}

# ============================================================
# B1. 防火墙配置 — 自动检测 ufw / firewalld 并放行必要端口
# 放行端口: 22/tcp (SSH), 80/tcp (HTTP/ACME), node_port/tcp (VLESS/TLS),
#           node_port/udp (Hysteria2), 30000-32000/udp (hy2 port hop)
# 策略: 优先放行端口; 若 ufw/firewalld 均未安装则尝试禁用 iptables INPUT DROP
# ============================================================
ConfigureFirewall() {
    log info "配置防火墙 — 禁用防火墙以确保代理端口可达"

    # ---- ufw ----
    if command -v ufw >/dev/null 2>&1; then
        _ufw_status=$(ufw status 2>/dev/null | head -1 | awk '{print $2}')
        if [ "${_ufw_status}" = "active" ]; then
            echo "y" | ufw disable >/dev/null 2>&1
            log info "ufw 已禁用"
        else
            log info "ufw 未启用，跳过"
        fi
        systemctl disable ufw 2>/dev/null || true
    fi

    # ---- firewalld ----
    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active firewalld >/dev/null 2>&1; then
        systemctl stop firewalld
        systemctl disable firewalld
        log info "firewalld 已停止并禁用"
    fi

    # ---- iptables 兜底: 确保 INPUT 策略为 ACCEPT，并放行所有代理端口 ----
    if ! command -v iptables >/dev/null 2>&1; then
        log info "iptables 未安装，跳过 iptables 配置"
        return 0
    fi

    _need_iptables=false
    _input_policy=$(iptables -L INPUT -n 2>/dev/null | head -1 | awk '{print $NF}')
    if [ "${_input_policy}" = "DROP" ] || [ "${_input_policy}" = "REJECT" ]; then
        iptables -P INPUT ACCEPT
        _need_iptables=true
        log warn "iptables INPUT 默认策略已改为 ACCEPT"
    fi

    # 确保 22/tcp 80/tcp node_port/tcp node_port/udp 2053/tcp 2053/udp 30000-32000/udp 已放行
    for _port in 22 80 ${node_port} 2053; do
        iptables -C INPUT -p tcp --dport "${_port}" -j ACCEPT 2>/dev/null || \
            iptables -I INPUT 1 -p tcp --dport "${_port}" -j ACCEPT
    done
    for _port in ${node_port} 2053; do
        iptables -C INPUT -p udp --dport "${_port}" -j ACCEPT 2>/dev/null || \
            iptables -I INPUT 1 -p udp --dport "${_port}" -j ACCEPT
    done
    iptables -C INPUT -p udp -m multiport --dports 30000:32000 -j ACCEPT 2>/dev/null || \
        iptables -I INPUT 1 -p udp -m multiport --dports 30000:32000 -j ACCEPT

    log info "防火墙配置完成 — iptables 端口已放行: 22/tcp 80/tcp ${node_port}/tcp+udp 2053/tcp+udp 30000-32000/udp"
}

# ============================================================
# B2. 确保 Nginx >= 1.25.1 (避免 http2 监听语法混淆)
# nginx < 1.25.1: listen 443 ssl http2;    (旧语法)
# nginx >= 1.25.1: listen 443 ssl; http2 on; (新语法, 旧语法仅警告可用)
# Debian 11(bullseye)/12(bookworm) 自带旧版, 需添加官方 mainline 源升级
# Debian 13(trixie) 自带新版, 无需升级
# ============================================================
EnsureNginxLatest() {
    log info "检查 Nginx 版本并确保 >= 1.25.1 ..."

    # 安装前置依赖
    AptGet install -y -qq curl gnupg2 ca-certificates lsb-release

    # 获取 Debian 版本代号
    _debian_codename=$(lsb_release -cs 2>/dev/null || echo "unknown")
    log debug "Debian 版本代号: ${_debian_codename}"

    # 获取当前 nginx 版本 (确保 nginx 已安装)
    if ! command -v nginx >/dev/null 2>&1; then
        log info "nginx 未安装，先安装系统默认版本..."
        AptGet install -y -qq nginx || die "nginx 安装失败"
    fi

    _nginx_version=$(nginx -v 2>&1 | grep -oP 'nginx/\K[0-9]+\.[0-9]+\.[0-9]+' || echo "0.0.0")
    log info "当前 Nginx 版本: ${_nginx_version}"

    # 版本比较: >= 1.25.1 则跳过升级
    _need_upgrade=$(echo "${_nginx_version} 1.25.1" | awk '{if ($1 >= $2) print "no"; else print "yes"}')

    if [ "${_need_upgrade}" = "no" ]; then
        log info "Nginx 版本 ${_nginx_version} >= 1.25.1，无需升级"
        return 0
    fi

    log info "Nginx ${_nginx_version} < 1.25.1，升级到官方 mainline..."

    # Debian 13 自带新版，不应走到这里; 若走到此处则尝试升级
    if [ "${_debian_codename}" = "trixie" ] || [ "${_debian_codename}" = "sid" ]; then
        log warn "Debian ${_debian_codename} 自带 nginx 应 >= 1.26, 但检测到旧版, 尝试 apt upgrade..."
        AptGet update -qq
        AptGet install -y -qq nginx
    else
        # Debian 11/12: 添加官方 nginx mainline 仓库
        log info "添加 nginx 官方 mainline 仓库 (Debian ${_debian_codename})..."

        # 导入官方签名密钥
        curl -fsSL https://nginx.org/keys/nginx_signing.key | \
            gpg --dearmor -o /usr/share/keyrings/nginx-archive-keyring.gpg 2>/dev/null

        # 写入 mainline 仓库源
        cat > /etc/apt/sources.list.d/nginx.list << NGINX_REPO_EOF
deb [signed-by=/usr/share/keyrings/nginx-archive-keyring.gpg] http://nginx.org/packages/mainline/debian/ ${_debian_codename} nginx
NGINX_REPO_EOF

        # Pin 优先级: 优先使用 nginx 官方仓库
        cat > /etc/apt/preferences.d/99nginx << PIN_EOF
Package: *
Pin: origin nginx.org
Pin: release o=nginx
Pin-Priority: 900
PIN_EOF

        AptGet update -qq
        AptGet install -y -qq nginx || die "nginx 升级失败"
    fi

    _new_version=$(nginx -v 2>&1 | grep -oP 'nginx/\K[0-9]+\.[0-9]+\.[0-9]+' || echo "0.0.0")
    log info "Nginx 已升级到 ${_new_version}"

    # 二次校验
    if [ "$(echo "${_new_version} 1.25.1" | awk '{if ($1 >= $2) print "ok"; else print "fail"}')" = "fail" ]; then
        die "Nginx 升级后版本仍为 ${_new_version} < 1.25.1"
    fi

    log info "Nginx 版本检查通过 (>= 1.25.1)"
}

# ============================================================
# C. API 调用封装
# 用法: ApiCall <method> <path> <data_string> [validate_status]
#   data_string: "key1=val1&key2=val2" 格式，GET 拼接 URL，POST 用 -d 发送
#   validate_status="yes" 时额外检查 body.status == "success"
ApiCall() {
    _method="$1"
    _path="$2"
    _api_data="$3"
    _validate_status="${4:-no}"

    AssertNotEmpty "ApiCall: method 参数" "$_method"
    AssertNotEmpty "ApiCall: path 参数" "$_path"
    AssertNotEmpty "ApiCall: API_TOKEN" "${API_TOKEN:-}"
    AssertNotEmpty "ApiCall: API_URL" "${API_URL:-}"

    _url="${API_URL}${_path}"
    log info "API 调用: ${_method} ${_url}"
    log debug "API 完整参数: ${_api_data}"

    _curl_err=/tmp/_v2_curl_err_$$
    if [ "$_method" = "GET" ]; then
        response=$(curl -sS --connect-timeout 30 --max-time 120 \
            -H "Authorization: Bearer ${API_TOKEN}" \
            -w "\n%{http_code}" \
            "${_url}?${_api_data}" 2>"$_curl_err") || true
    else
        response=$(curl -sS --connect-timeout 30 --max-time 120 \
            -H "Authorization: Bearer ${API_TOKEN}" \
            -w "\n%{http_code}" \
            -X POST \
            -d "$_api_data" \
            "$_url" 2>"$_curl_err") || true
    fi

    if [ -s "$_curl_err" ]; then
        log debug "curl stderr: $(head -c 300 "$_curl_err")"
    fi
    rm -f "$_curl_err"

    AssertNotEmpty "ApiCall: curl response 非空" "${response:-}"

    http_code=$(echo "$response" | tail -1)
    body=$(echo "$response" | sed '$d')

    log debug "HTTP ${http_code} — body 长度=${#body}"
    log debug "HTTP ${http_code} — body 完整内容: ${body}"

    AssertNotEmpty "ApiCall: http_code 非空" "${http_code:-}"
    # 验证 http_code 为纯数字
    case "$http_code" in
        ''|*[!0-9]*) die "ApiCall: http_code 非数字: ${http_code}" ;;
    esac

    if [ "$http_code" != "200" ]; then
        die "API 调用失败: ${_method} ${_path} — HTTP ${http_code} — ${body}"
    fi

    if [ "$_validate_status" = "yes" ]; then
        biz_status=$(echo "$body" | jq -r '.status // empty' 2>/dev/null || echo "")
        if [ "$biz_status" != "success" ]; then
            die "API 业务失败: ${_method} ${_path} — status=${biz_status} — ${body}"
        fi
    fi

    log debug "ApiCall (${_path}) 完成 — 返回 body 长度=${#body}"
    echo "$body"
}

# ============================================================
# Step 0: 申请节点 ID
# ============================================================
Step0_ApplyId() {
    if [ -n "${NODE_ID:-}" ]; then
        log info "Step 0 跳过 — 已有 NODE_ID=${NODE_ID}"
        # 确保持久化到 ~/node.env (环境变量传入时 node.env 可能没有该值)
        SetNodeEnv "node_id" "$NODE_ID"
        return 0
    fi

    log info "Step 0: 申请节点 ID"

    _ip=$(GetPublicIp)
    _ipv6=$(GetPublicIpv6)
    log debug "apply_id IP 探测: IPv4=${_ip:-空} IPv6=${_ipv6:-空}"

    _data="node_ip=${_ip}"
    [ -n "$_ipv6" ] && _data="${_data}&node_ipv6=${_ipv6}"

    body=$(ApiCall POST "/api/node/apply_id" "$_data" "no")

    NODE_ID=$(echo "$body" | jq -r '.node_id')
    [ -z "$NODE_ID" ] || [ "$NODE_ID" = "null" ] && die "Step 0 失败: 无法解析 node_id — ${body}"

    SetNodeEnv "node_id" "$NODE_ID"
    log info "Step 0 完成 — NODE_ID=${NODE_ID} 已持久化到 ~/node.env"
}

# ============================================================
# Step 0.5: 安装 ServerStatus 客户端
# 位于 Step1_Register 之后 — node_name / stat_user 均已解析并持久化
# ★模式判定 (STAT_GID / STAT_USER 互斥, 二选一, 由 ~/.env / 环境变量显式指定):
#   group 模式 (STAT_GID 有值 且 STAT_USER 为空):
#     -u USER  = stat_user = md5(IP) (IPv4 优先, 零密钥) ★外部项目只知
#                IP 即可在公开 stat 数据中定位本节点那一行 (username 匹配)
#     --alias = node_name = node_id (面板分配的节点 ID, 面板展示名)
#     -g      = STAT_GID — 动态节点标记 (probeTask 采集依据)
#   固定 user 模式 (STAT_GID 为空 且 STAT_USER 有值):
#     -u USER  = STAT_USER (人工命名, 稳定不变; 按 IP 检索契约不适用)
#     无 -g → probeTask 判定为固定节点, 跳过采集
#     --alias 同上; 如需可读展示名可另设 NODE_NAME
#   两者均有值 → 配置冲突: log warn (推 Telegram) 警告 + 跳过 stat 安装, 其余步骤照常
#                (本机已有 stat_client 时追加 warn: 旧客户端保持运行, 不会被改动)
#   两者均无值 → 按本机是否已有监控分流 (原则上所有节点都应装监控):
#                已装且运行中 → info "保持现有监控" (已装过, 无需重装)
#                未装/未运行  → log error 告警 (推 Telegram), 不中断安装
# 幂等跳过时的活性检查 (配置未变 → 跳过重装, 但要看运行状态):
#   enabled  且未运行 → 本应运行却停摆 (手动 stop / exit 0 后 Restart=on-failure
#                        不拉起 / failed) → restart 拉活 (重装是运维修复的自然动作)
#   disabled / masked  → 人为停用 (本函数给出的停用口径 = systemctl disable --now)
#                        → 不改状态, 保持停用, 不拉活
# 派生失败 (IP 空/md5sum 缺失) 回退 USER=node_name, 仅告警不中断
# ============================================================
Step0_5_InstallServerStatus() {
    log info "Step 0.5: 安装 ServerStatus 客户端"

    # node_name 防御 (ResolveNodeName 应已赋值; md5 路径恒非空)
    [ -z "${node_name:-}" ] && node_name="node_${NODE_ID}"

    # ---- 拼装 stat_client 参数 (透传给子脚本, 子脚本不读 .env) ----
    # proxyInstall 已 . ~/.env + export 覆盖, 故 STAT_API_URL / STAT_API_PASSWORD / STAT_GID / STAT_USER 直接可用
    # node_name 已由 ResolveNodeName 解析并持久化 — 后续调用只需 name 即可定位节点
    #
    # 模式判定 (STAT_GID / STAT_USER 互斥, 二选一):
    #   STAT_GID 有值 且 STAT_USER 为空  → group 模式 (-g)         [动态节点, probe 采集]
    #   STAT_GID 为空 且 STAT_USER 有值  → 固定 user 模式 (无 -g)   [固定节点, 手工指定]
    #   两者均有值                       → 配置冲突: warn 警告 (推 Telegram) + 跳过 stat 安装
    #   两者均无值                       → 跳过 stat client 安装 (不装监控)

    # 1. 定模式: 互斥校验 — 冲突/均空均跳过 stat 安装 (return 0, 不中断主流程)
    # ⚠ group 模式 (-g) 是"动态节点"的判定标记 (probeTask.sh IsDynamicNode 检测 -g)
    if [ -n "${STAT_GID:-}" ] && [ -n "${STAT_USER:-}" ]; then
        log warn "STAT_GID 与 STAT_USER 同时设置 (STAT_GID=${STAT_GID} STAT_USER=${STAT_USER}) — 配置冲突, 跳过 stat client 安装。group 模式请清空 STAT_USER; 固定 user 模式请清空 STAT_GID"
        # 本机已有 stat_client 时明确提示: 跳过安装不会改动它 — 旧客户端继续以旧身份/旧分组上报
        if [ -f /etc/systemd/system/stat_client.service ]; then
            log warn "检测到已有 stat_client 服务, 本次跳过不会停用或修改它 — 旧客户端将继续上报 (旧身份/旧分组); 如需停用请执行: systemctl disable --now stat_client"
        fi
        return 0
    fi
    if [ -z "${STAT_GID:-}" ] && [ -z "${STAT_USER:-}" ]; then
        # 原则上所有节点都应安装监控 — 均空时按"本机是否已有监控"分流:
        #   a) stat_client 已在运行 → 已装过监控, 无需重装, 保持现状
        #   b) 没有运行中的监控   → 配置缺失, 告警 (推 Telegram) 但不中断安装
        if [ -f /etc/systemd/system/stat_client.service ] \
           && systemctl is-active stat_client >/dev/null 2>&1; then
            log info "STAT_GID / STAT_USER 均未指定, 但本机 stat_client 已安装且运行中 → 保持现有监控, 跳过安装 (如需停用: systemctl disable --now stat_client)"
        else
            log error "STAT_GID / STAT_USER 均未指定, 且本机没有运行中的监控 — 原则上所有节点都应安装监控, 该节点将以无监控状态运行 (代理功能不受影响)。请在 ~/.env 设置 STAT_GID 或 STAT_USER (二选一) 后重跑"
        fi
        return 0
    fi

    [ -z "${STAT_API_URL:-}" ]      && { log error "~/.env 缺少 STAT_API_URL，跳过 ServerStatus 安装"; return 0; }
    [ -z "${STAT_API_PASSWORD:-}" ] && { log error "~/.env 缺少 STAT_API_PASSWORD，跳过 ServerStatus 安装"; return 0; }

    # 2. 定 USER: 固定模式用 STAT_USER; group 模式用 stat_user (按 IP 检索主键) → 兜底 node_name
    if   [ -n "${STAT_USER:-}" ]; then
        _stat_u="${STAT_USER}"
    else
        _stat_u="${stat_user:-${node_name}}"
        [ -z "${stat_user:-}" ] && log warn "stat_user 未派生 (IP 缺失?) — USER 回退 node_name, 外部项目将无法按 IP 检索"
    fi

    # 幂等检测: 已安装且 -u USER / --alias / -a 上报地址 / -p 上报密码 / 分组模式 均未变 → 跳过;
    # 任一变化 (换 IP/改名/换组/切模式/面板轮换上报地址或密码) → 重写 service
    # 分组/模式必须纳入比对: STAT_GID 是分组首要选择器, 仅改 STAT_GID 时 IP/节点 ID 不变
    # → -u 与 --alias 均命中, 不比对 -g 会误判"无变化"→ service 残留旧 GID, 节点停留旧分组
    # -a/-p 必须纳入比对: 面板轮换 STAT_API_URL/STAT_API_PASSWORD 后, 运维改好 ~/.env 重跑,
    # 若不比对 → 其余项全命中误判"无变化"跳过重写 → stat_client 拿旧凭据连新面板,
    # 节点在监控面板静默下线 (f-1bafff5d; 全仓库仅本链路会写该 service, 凭据变更无其它生效路径)
    if [ -f "${STAT_BIN_PATH:-/opt/ServerStatus/client/stat_client}" ]; then
        # 路径注入口 (默认真实路径): 主要供 bats 测试注入临时文件, 生产不设置即不受影响
        # (与 unlockCheck 的 UC_INSTALLER_WAIT_MAX 同口径的测试钩子)
        _stat_svc="${STAT_SVC_PATH:-/etc/systemd/system/stat_client.service}"
        _stat_idem=true
        # -F 固定字符串 + 尾随空格锚定: STAT_USER/STAT_GID/URL/密码 来自 ~/.env 未消毒,
        # 含 BRE 元字符 (如 a.c) 时按正则解释会误命中 → 误判"未变化"跳过重写 (f-4d647ec6)
        grep -qF -- "-u ${_stat_u} " "$_stat_svc" 2>/dev/null || _stat_idem=false
        # --alias 尾随空格锚定 (alias 后必跟 " --interval"): 防新名是旧名子串时误判未变化
        # (旧值 --alias us-2 会被无锚定的 "--alias us" 命中, 改名不生效)
        grep -qF -- "--alias ${node_name} " "$_stat_svc" 2>/dev/null || _stat_idem=false
        # -a/-p 尾随空格锚定: flag 后必跟下一参数 (-u / -g / --alias), 同防前缀碰撞
        # (旧值 https://a.com/v1 时, 新值 https://a.com 不会被误判"未变化")
        grep -qF -- "-a ${STAT_API_URL} " "$_stat_svc" 2>/dev/null || _stat_idem=false
        grep -qF -- "-p ${STAT_API_PASSWORD} " "$_stat_svc" 2>/dev/null || _stat_idem=false
        if [ -n "${STAT_GID:-}" ]; then
            # group 模式: service 必须携带当前 -g ${STAT_GID}
            grep -qF -- "-g ${STAT_GID} " "$_stat_svc" 2>/dev/null || _stat_idem=false
        elif grep -qE -- '( -g |--group )' "$_stat_svc" 2>/dev/null; then
            # 固定 user 模式: service 不得残留 -g/--group (group→user 切换场景)
            _stat_idem=false
        fi
        if [ "$_stat_idem" = "true" ]; then
            # 配置未变 → 跳过重装, 但补一道运行状态检查:
            #   enabled 且未运行 → 停摆 (非人为停用) → restart 拉活;
            #   disabled/masked   → 人为停用 (停用口径 = systemctl disable --now) → 保持现状不碰
            # (is-enabled 为判据: 本函数与子脚本装出的 unit 恒为 enabled, 非 enabled 即人为改过)
            _stat_unit_state=$(systemctl is-enabled stat_client 2>/dev/null || true)
            case "${_stat_unit_state}" in
                enabled|enabled-runtime)
                    if ! systemctl is-active stat_client >/dev/null 2>&1; then
                        log warn "stat_client 配置未变但未在运行 (enabled 且 inactive) — 重启拉活"
                        if systemctl restart stat_client 2>/dev/null; then
                            sleep 2
                            if [ "$(systemctl is-active stat_client 2>/dev/null)" = "active" ]; then
                                log info "stat_client 已重启并确认运行"
                            else
                                log error "stat_client 重启后未进入 active — 请检查 journalctl -u stat_client -n 50"
                            fi
                        else
                            log error "stat_client 重启失败 — 请检查 journalctl -u stat_client -n 50"
                        fi
                    fi
                    ;;
                *)
                    log info "stat_client 已被禁用 (is-enabled=${_stat_unit_state:-未知}) — 视为人为停用, 保持现状不拉活"
                    ;;
            esac
            log info "stat_client 已存在且 USER=${_stat_u} / alias=${node_name} / 上报地址/密码/分组 均未变化，跳过安装"
            return 0
        fi
        log info "stat_client 已存在但 USER/alias/上报地址/密码/分组 变化 → 重写 systemd 配置 (USER=${_stat_u} alias=${node_name})"
    fi

    # 下载安装子脚本 (置于模式/幂等校验之后 — 冲突/均空/幂等跳过路径不发起网络请求)
    _script_name="serverstatus_client_install.sh"
    _script_url="${NODEHUB_URL}/scripts/${_script_name}"

    cd /tmp
    # 下载 + 内容校验 + 脏文件自愈: 坏脚本 sh 执行失败只留一条 error,
    # 重装也无法自愈 (wget -N 不会重下脏文件)
    FetchValidated script "/tmp/${_script_name}" "${_script_url}" \
        || die "${_script_name} 下载或校验失败 (非空+#! 开头, 已尝试强制重下): ${_script_url}"
    chmod +x "/tmp/${_script_name}"

    # 3. 拼参: STAT_GID 存在 → group 模式 (追加 -g); alias 恒为 node_name
    if [ -n "${STAT_GID:-}" ]; then
        _stat_args="-a ${STAT_API_URL} -u ${_stat_u} -p ${STAT_API_PASSWORD} -g ${STAT_GID} --alias ${node_name} --interval 17"
        log info "stat_client (group 模式): GID=${STAT_GID} USER=${_stat_u} ALIAS=${node_name}"
    else
        _stat_args="-a ${STAT_API_URL} -u ${_stat_u} -p ${STAT_API_PASSWORD} --alias ${node_name} --interval 17"
        log info "stat_client (user 模式): USER=${_stat_u} ALIAS=${node_name}"
    fi
    log info "stat_client 参数: ${_stat_args}"

    log info "开始运行 ${_script_name}..."
    # 用 sh -c 传递拼好的参数串 (参数含空格, 需整体作为一个 arg 传给子脚本的 \"$*\")
    if sh "/tmp/${_script_name}" "${_stat_args}"; then
        log info "Step 0.5 完成 — ServerStatus 客户端已安装"
    else
        log error "${_script_name} 运行失败，跳过 ServerStatus 安装"
    fi
}

# ============================================================
# Step 1: 注册节点信息与裂变
# 所有字段严格对齐 npanel-node-api-v2.md 全量契约
# ============================================================
Step1_Register() {
    log info "Step 1: 注册节点信息与裂变"

    # 采集硬件 + 系统 + OpenSSL + 地理 + 网络信息
    ProbeHardware
    ProbeOS
    ProbeOpenSSL
    ProbeGeo

    # 采集网卡原始 rx/tx 字节数 (参考 nodeAgent.sh CollectRawTraffic)
    _rx_file="/sys/class/net/${NET_CARD}/statistics/rx_bytes"
    _tx_file="/sys/class/net/${NET_CARD}/statistics/tx_bytes"
    [ ! -f "$_rx_file" ] && die "网卡 ${NET_CARD} 的 rx_bytes 文件不存在: ${_rx_file}"
    [ ! -f "$_tx_file" ] && die "网卡 ${NET_CARD} 的 tx_bytes 文件不存在: ${_tx_file}"
    raw_rx=$(cat "$_rx_file")
    raw_tx=$(cat "$_tx_file")
    log info "网卡流量采集 — raw_rx=${raw_rx} raw_tx=${raw_tx} (${NET_CARD})"

    # 读取本地缓存 (node.json + nodeAgent.json) — panel 以节点上报为第一优先级
    _cached_node_id="" _cached_node_ids="" _cached_root_domain="" _cached_v2_name=""
    _cached_traffic_used="" _cached_traffic_max_day=""
    if [ -f ~/node.json ]; then
        _cached_node_id=$(jq -r '.node_id // empty' ~/node.json 2>/dev/null || true)
        _cached_node_ids=$(jq -r '.node_ids // empty' ~/node.json 2>/dev/null || true)
        _cached_root_domain=$(jq -r '.root_domain // empty' ~/node.json 2>/dev/null || true)
        _cached_v2_name=$(jq -r '.v2_name // empty' ~/node.json 2>/dev/null || true)
        _cached_node_level=$(jq -r '.node_level // empty' ~/node.json 2>/dev/null || true)
        log info "node.json 缓存: node_id=${_cached_node_id:-无} node_ids=${_cached_node_ids:-无} root_domain=${_cached_root_domain:-无} v2_name=${_cached_v2_name:-无} node_level=${_cached_node_level:-无}"
    else
        log debug "~/node.json 不存在，首次安装"
    fi
    # 流量缓存: 优先 nodeAgent.json (新版), 回退 status.json (旧版迁移期)
    # 旧节点升级后 nodeAgent.json 要等 nodeAgent.sh 下次上报 (最长 1h) 才生成;
    # 此窗口期内重装仍需读取磁盘上的 status.json, 否则 traffic_used 缓存丢失
    _status_cache=""
    for _f in ~/nodeAgent.json ~/status.json; do
        [ -f "$_f" ] && { _status_cache="$_f"; break; }
    done
    if [ -n "$_status_cache" ]; then
        _cached_traffic_used=$(jq -r '.traffic_used // empty' "$_status_cache" 2>/dev/null || true)
        _cached_traffic_max_day=$(jq -r '.traffic_max_day_value // empty' "$_status_cache" 2>/dev/null || true)
        log info "${_status_cache##*/} 缓存: traffic_used=${_cached_traffic_used:-无} traffic_max_day_value=${_cached_traffic_max_day:-无}"
    else
        log debug "~/nodeAgent.json 与 ~/status.json 均不存在，首次安装"
    fi

    # 环境变量覆盖 — TRAFFIC_USED / TRAFFIC_USED_GB 为最高优先级
    # 注: v2_name 的优先级 (环境变量 > ~/.env > ~/node.env > ~/node.json) 已在 LoadEnv 中解析完成
    if [ -n "${TRAFFIC_USED:-}" ]; then
        _cached_traffic_used="${TRAFFIC_USED}"
        log info "TRAFFIC_USED 环境变量覆盖: ${TRAFFIC_USED} bytes"
    elif [ -n "${TRAFFIC_USED_GB:-}" ]; then
        _cached_traffic_used=$(awk "BEGIN {printf \"%.0f\", ${TRAFFIC_USED_GB} * 1073741824}")
        log info "TRAFFIC_USED_GB 环境变量覆盖: ${TRAFFIC_USED_GB} GB → ${_cached_traffic_used} bytes"
    fi

    # 必需字段前置校验
    [ -z "${NODE_ID:-}" ] && die "Step 1 失败: NODE_ID 为空"
    [ -z "${node_ip:-}" ] && [ -z "${node_ipv6:-}" ] && die "Step 1 失败: node_ip 和 node_ipv6 均为空"

    [ -n "${v2_name:-}" ] && log info "v2_name=${v2_name} (由 panel 端验证)" || log info "v2_name 为空，将由 panel 下发"

    # 构建 urlencode 参数字符串
    _reg_data="node_id=${NODE_ID}"
    [ -n "${node_ip:-}" ]              && _reg_data="${_reg_data}&node_ip=${node_ip}"
    [ -n "${node_ipv6:-}" ]            && _reg_data="${_reg_data}&node_ipv6=${node_ipv6}"
    [ -n "${v2_name:-}" ]              && _reg_data="${_reg_data}&v2_name=${v2_name}"
    [ -n "${node_rxtx:-}" ]            && _reg_data="${_reg_data}&node_rxtx=${node_rxtx}"
    [ -n "${node_cpu:-}" ]             && _reg_data="${_reg_data}&node_cpu=${node_cpu}"
    [ -n "${node_memory:-}" ]          && _reg_data="${_reg_data}&node_memory=${node_memory}"
    [ -n "${node_disk:-}" ]            && _reg_data="${_reg_data}&node_disk=${node_disk}"
    [ -n "${node_os:-}" ]              && _reg_data="${_reg_data}&node_os=${node_os}"
    [ -n "${node_openssl:-}" ]         && _reg_data="${_reg_data}&node_openssl=${node_openssl}"
    [ -n "${node_group:-}" ]           && _reg_data="${_reg_data}&node_group=${node_group}"
    [ -n "${node_level:-}" ]           && _reg_data="${_reg_data}&node_level=${node_level}"
    [ -n "${node_traffic_limit:-}" ]   && _reg_data="${_reg_data}&node_traffic_limit=${node_traffic_limit}"
    [ -n "${node_traffic_resetday:-}" ] && _reg_data="${_reg_data}&node_traffic_resetday=${node_traffic_resetday}"
    [ -n "${node_cost:-}" ]            && _reg_data="${_reg_data}&node_cost=${node_cost}"
    [ -n "${node_bandwidth:-}" ]        && _reg_data="${_reg_data}&node_bandwidth=${node_bandwidth}"
    [ -n "${node_sort:-}" ]            && _reg_data="${_reg_data}&node_sort=${node_sort}"
    [ -n "${node_traffic_rate:-}" ]    && _reg_data="${_reg_data}&node_traffic_rate=${node_traffic_rate}"
    [ -n "${node_country:-}" ]         && _reg_data="${_reg_data}&node_country=${node_country}"
    [ -n "${node_city:-}" ]            && _reg_data="${_reg_data}&node_city=${node_city}"
    [ -n "${node_country_code:-}" ]    && _reg_data="${_reg_data}&node_country_code=${node_country_code}"
    [ -n "${root_domain:-}" ]          && _reg_data="${_reg_data}&root_domain=${root_domain}"
    [ -n "${node_info:-}" ]            && _reg_data="${_reg_data}&node_info=${node_info}"


    # 追加本地缓存字段 — panel 以节点上报值为第一优先级
    # 注意: node_id / root_domain / traffic_used 使用缓存值覆盖
    # v2_name 已在上方校验通过，不再从缓存重复追加 (避免 POST body 中出现两个 v2_name)
    [ -n "${_cached_node_ids:-}" ]    && _reg_data="${_reg_data}&node_ids=${_cached_node_ids}"
    [ -n "${_cached_root_domain:-}" ] && _reg_data="${_reg_data}&root_domain=${_cached_root_domain}"
    [ -n "${_cached_traffic_used:-}" ] && _reg_data="${_reg_data}&traffic_used=${_cached_traffic_used}"
    # 历史日峰值 (traffic_max_day_value) — 供 panel 在重注册时继承, 避免死节点回收时前任旧峰值残留
    [ -n "${_cached_traffic_max_day:-}" ] && _reg_data="${_reg_data}&traffic_max_day_value=${_cached_traffic_max_day}"

    # node_level 三级优先级: 环境变量 > ~/.env > ~/node.json
    # 若当前 node_level 仍为空 (环境变量和 .env 均未设置)，则使用 node.json 缓存值
    if [ -z "${node_level:-}" ] && [ -n "${_cached_node_level:-}" ]; then
        node_level="${_cached_node_level}"
        _reg_data="${_reg_data}&node_level=${node_level}"
        log info "node_level 使用 node.json 缓存值: ${node_level}"
    fi

    # 原始流量字节 — 供 panel 计算初始流量基线
    [ -n "${raw_rx:-}" ]              && _reg_data="${_reg_data}&raw_rx=${raw_rx}"
    [ -n "${raw_tx:-}" ]              && _reg_data="${_reg_data}&raw_tx=${raw_tx}"

    # node_port — 上报自定义端口
    _reg_data="${_reg_data}&node_port=${node_port}"

    body=$(ApiCall POST "/api/node/register" "$_reg_data" "yes")

    # 安全落盘
    echo "$body" > ~/node.json
    log info "Step 1 完成 — 裂变结果已保存到 ~/node.json"

    # 从 node.json 读取关键字段供后续步骤使用
    root_domain=$(jq -r '.root_domain // empty' ~/node.json 2>/dev/null || true)
    v2_name=$(jq -r '.v2_name // empty' ~/node.json 2>/dev/null || true)
    node_ids=$(jq -r '.node_ids // empty' ~/node.json 2>/dev/null || true)

    # 从面板返回的 node.json 读取确认的 node_port 并持久化
    _returned_port=$(jq -r '.node_port // empty' ~/node.json 2>/dev/null || true)
    if [ -n "$_returned_port" ]; then
        node_port="$_returned_port"
        SetNodeEnv "node_port" "$node_port"
        log info "面板确认 node_port=${node_port}，已持久化到 ~/node.env"
    fi

    log info "分配的 root_domain=${root_domain:-未分配} v2_name=${v2_name:-未分配} node_ids=${node_ids:-未分配}"
}

# ============================================================
# Step 1.5: 下载 SSL 证书
# ============================================================
Step1_5_DownloadSSL() {
    log info "Step 1.5: 下载 SSL 证书"

    [ -z "${root_domain:-}" ] && die "root_domain 为空，无法下载 SSL 证书"

    # 下载 + 内容校验 + 脏文件自愈 (FetchValidated):
    #   .pem 必须包含 CERTIFICATE, .key 必须包含 PRIVATE KEY;
    #   此前校验失败只 die 不重下 — 截断脏文件因 wget -N 时间戳机制永久残留,
    #   重装永远死在同一处且报错文案误导 (指向证书服务器而非本地脏文件)
    _pem_file="/etc/ssl/${root_domain}.pem"
    _key_file="/etc/ssl/${root_domain}.key"
    FetchValidated key "${_key_file}" "${NODEHUB_URL}/ssl/${root_domain}.key" \
        || die "SSL key 下载或校验失败 (不含 PRIVATE KEY, 已尝试强制重下): ${NODEHUB_URL}/ssl/${root_domain}.key"
    FetchValidated cert "${_pem_file}" "${NODEHUB_URL}/ssl/${root_domain}.pem" \
        || die "SSL pem 下载或校验失败 (不含 CERTIFICATE, 已尝试强制重下): ${NODEHUB_URL}/ssl/${root_domain}.pem"

    log info "SSL 证书已下载并校验通过: ${_pem_file} ${_key_file}"
}

# ============================================================
# Step 2.5: 安装本地 AriaNg 静态站 (用于 nginx location / 本地回落)
# 下载到 /tmp (wget -N 幂等), 解压到 /var/www/ariang
# 纯静态站点, 无面板/面板模式均安装
# ============================================================
Step2_5_InstallAriaNg() {
    log info "Step 2.5: 安装本地 AriaNg 静态站 (${ARIANG_VERSION})"

    command -v unzip >/dev/null 2>&1 || AptGet install -y -qq unzip

    (
        cd /tmp
        wget -N --timeout=60 --tries=3 "${ARIANG_URL}"
    ) || die "AriaNg 下载失败: ${ARIANG_URL}"
    AssertFileValid "AriaNg zip" "${ARIANG_ZIP}"

    _ariang_stage="$(mktemp -d)"
    if ! unzip -q -o "${ARIANG_ZIP}" -d "${_ariang_stage}"; then
        rm -rf "${_ariang_stage}"
        die "AriaNg 解压失败: ${ARIANG_ZIP}"
    fi

    mkdir -p "${ARIANG_DIR}"
    rm -rf "${ARIANG_DIR:?}/"*
    cp -a "${_ariang_stage}/." "${ARIANG_DIR}/"
    rm -rf "${_ariang_stage}"

    [ -f "${ARIANG_DIR}/index.html" ] || die "AriaNg 安装异常: index.html 缺失"
    chown -R root:root "${ARIANG_DIR}"
    chmod -R a+rX "${ARIANG_DIR}"

    log info "AriaNg 已安装到 ${ARIANG_DIR}"
}

# ============================================================
# Step 2: 解析 DNS (前端负责解析，节点只触发)
# ============================================================
Step2_ResolveDns() {
    log info "Step 2: 解析 DNS"
    ApiCall POST "/api/node/resolve_dns" "node_id=${NODE_ID}" "yes" > /dev/null
    log info "Step 2 完成 — DNS 解析已提交"
}

# ============================================================
# Step 3: 拉取并安装 Xray 配置
# ============================================================
Step3_InstallXray() {
    log info "Step 3: 安装 Xray 并拉取配置"

    xray_bin_name=""
    case "${API_PANEL}" in
        ssp) xray_bin_name="xray-plugin-api-v26.8.21" ;;
        srp) xray_bin_name="xray-plugin-api-v26.8.21" ;;
    esac
    xray_bin_path="/usr/local/bin/xray"

    # 下载二进制到 /tmp，wget -N 跳过已下载的同名文件
    log info "下载 Xray 内核: ${xray_bin_name}..."
    xray_url="${NODEHUB_URL}/xray/${xray_bin_name}"
    # ELF 魔数校验 + 脏文件自愈: 截断的二进制 cp 成 xray 后服务起不来,
    # 且重装无法自愈 (wget -N 不会重下脏文件)
    FetchValidated elf "/tmp/${xray_bin_name}" "${xray_url}" \
        || die "Xray 内核下载或校验失败 (非空+ELF 魔数, 已尝试强制重下): ${xray_url}"

    # 复制并改名
    cp -f "/tmp/${xray_bin_name}" "$xray_bin_path"
    chmod +x "$xray_bin_path"
    log info "Xray 内核已安装: ${xray_bin_path}"

    config_body=$(ApiCall POST "/api/node/config" "node_id=${NODE_ID}" "no")

    echo "$config_body" > ~/config.json
    log info "Xray 配置已写入 ~/config.json"

    log debug "config.json 大小: $(wc -c < ~/config.json 2>/dev/null) bytes, 前 200 字符: $(head -c 200 ~/config.json 2>/dev/null)"

    # 复制到 Xray 默认配置路径
    mkdir -p /usr/local/etc/xray
    cp -f ~/config.json /usr/local/etc/xray/config.json
    log info "Xray 配置已同步到 /usr/local/etc/xray/config.json"

    # 创建 Xray 日志目录 — 面板下发的 config.json 通常配置 access log 落到
    # /var/log/xray/access.log; 若目录不存在, xray 启动时会因无法创建日志文件
    # 而失败 (exit 23, "no such file or directory")。提前 mkdir 避免该问题。
    mkdir -p /var/log/xray
    chmod 755 /var/log/xray
    chown -R root:root /var/log/xray 2>/dev/null || true
    log info "Xray 日志目录就绪: /var/log/xray"

    # 下载 GeoIP/GeoSite 数据文件 (非空校验 + 脏文件自愈: 截断的 dat 会让 xray 启动失败)
    mkdir -p /usr/local/share/xray
    log info "下载 geosite.dat..."
    FetchValidated nonempty /usr/local/share/xray/geosite.dat "${NODEHUB_URL}/geodat/geosite.dat" \
        || die "geosite.dat 下载或校验失败 (空文件, 已尝试强制重下): ${NODEHUB_URL}/geodat/geosite.dat"
    log info "下载 geoip.dat..."
    FetchValidated nonempty /usr/local/share/xray/geoip.dat "${NODEHUB_URL}/geodat/geoip.dat" \
        || die "geoip.dat 下载或校验失败 (空文件, 已尝试强制重下): ${NODEHUB_URL}/geodat/geoip.dat"
    log info "GeoIP/GeoSite 数据已下载到 /usr/local/share/xray/"

    # 下载 xray.service 守护文件 (非空 + 含 ExecStart 校验: 截断的 unit
    # 缺 ExecStart, daemon-reload 后服务起不来且无自愈)
    service_url="${NODEHUB_URL}/configs/xray/xray.service"
    FetchValidated unit /tmp/xray.service "${service_url}" \
        || die "xray.service 下载或校验失败 (非空+含 ExecStart, 已尝试强制重下): ${service_url}"

    cp -f /tmp/xray.service /etc/systemd/system/xray.service
    systemctl daemon-reload
    log info "xray.service 已更新"

    systemctl restart xray
    systemctl enable xray

    # 等待服务稳定后检查状态
    sleep 2
    _xray_start_status=$(systemctl is-active xray 2>/dev/null) || true
    if [ "$_xray_start_status" = "active" ]; then
        log info "Xray 服务已启动"
    else
        log error "Xray 服务启动失败，状态: ${_xray_start_status}"
        log error "--- xray 诊断信息 ---"
        # 配置文件校验
        if [ -f /usr/local/etc/xray/config.json ]; then
            _config_err=$(/usr/local/bin/xray run -test -config /usr/local/etc/xray/config.json 2>&1) || true
            log error "配置校验: ${_config_err}"
        fi
        # journalctl 最近日志
        log error "journalctl 最近 20 行:"
        journalctl -u xray --no-pager -n 20 2>/dev/null | while IFS= read -r _line; do
            log error "  ${_line}"
        done
        # 端口占用检查
        _listen_ports=$(ss -tlnp 2>/dev/null | grep -E ':(${node_port}|80)\b' || true)
        [ -n "$_listen_ports" ] && log error "端口占用: ${_listen_ports}"
    fi
}

# ============================================================
# Step 3: 配置 Nginx (前端下发完整 proxy.conf)
# 面板模式: 调用专用面板脚本配置代理
# 无面板:   直接落盘 + systemctl
# ============================================================
Step3_InstallNginx() {
    log info "Step 3: 配置 Nginx"

    # ---- 面板模式: 调用专用脚本 ----
    if [ -n "${_PANEL_TYPE:-}" ]; then
        Step3_InstallNginx_Panel
        return $?
    fi

    # ---- 无面板 — 正常安装流程 ----

    # 确保 Nginx >= 1.25.1 (新版 http2 语法: http2 on; 而非 listen ... http2)
    EnsureNginxLatest

    # POST /api/node/nginx_config — 前端渲染完整 proxy.conf
    # 先下到临时文件, 仅 HTTP 200 且内容有效才落盘 conf.d:
    # curl -o 对 404/5xx 同样会写响应体, 直接落盘线上文件会把错误页/空体
    # 写进 /etc/nginx/conf.d/proxy.conf — 运行中的 nginx 当下不受影响,
    # 但下次重启/重载 nginx -t 失败起不来 (vision 节点 404 是正常路径, 更不能碰)
    _proxy_conf_tmp=/tmp/proxy.conf.new
    http_code=$(curl -sS --connect-timeout 30 --max-time 60 \
        -o "${_proxy_conf_tmp}" \
        -w "%{http_code}" \
        -H "Authorization: Bearer ${API_TOKEN}" \
        -d "node_id=${NODE_ID}" \
        "${API_URL}/api/node/nginx_config") || true

    case "$http_code" in
        200)
            # 内容校验: HTTP 200 但空响应体 (面板异常) 不落盘
            if [ ! -s "${_proxy_conf_tmp}" ]; then
                rm -f "${_proxy_conf_tmp}"
                die "Nginx 配置内容为空 (HTTP 200 但响应体 0 字节): ${API_URL}/api/node/nginx_config"
            fi
            # 备份现有配置: 语法检查失败时回滚 — 坏配置残留 conf.d 会让
            # 下次重启 nginx 起不来
            _conf_bak=""
            if [ -f /etc/nginx/conf.d/proxy.conf ]; then
                _conf_bak=/tmp/proxy.conf.bak.$$
                cp -f /etc/nginx/conf.d/proxy.conf "${_conf_bak}"
            fi
            cp -f "${_proxy_conf_tmp}" /etc/nginx/conf.d/proxy.conf
            if ! _nginx_t_err=$(nginx -t 2>&1); then
                if [ -n "${_conf_bak}" ]; then
                    cp -f "${_conf_bak}" /etc/nginx/conf.d/proxy.conf
                    rm -f "${_conf_bak}"
                    log warn "新配置语法检查失败, 已回滚为原 /etc/nginx/conf.d/proxy.conf"
                fi
                rm -f "${_proxy_conf_tmp}"
                die "Nginx 配置语法检查失败: ${_nginx_t_err}"
            fi
            rm -f "${_proxy_conf_tmp}"
            [ -n "${_conf_bak}" ] && rm -f "${_conf_bak}"
            systemctl restart nginx
            systemctl enable nginx
            log info "Nginx 服务已启动"
            ;;
        404)
            # 该节点无 Nginx 配置 (如 vision 模式) — 不改动现有 conf.d 文件
            rm -f "${_proxy_conf_tmp}"
            log info "该节点无 Nginx 配置 (如 vision 模式)，跳过 (未改动 /etc/nginx/conf.d/proxy.conf)"
            ;;
        *)
            rm -f "${_proxy_conf_tmp}"
            die "Nginx 配置下载失败: HTTP ${http_code}"
            ;;
    esac
}

# ============================================================
# Step 3 (面板模式): 检测传输模式并调用对应面板脚本
# xhttp 模式: 下载面板下发的 proxy.conf, 处理后注入面板 nginx
# vision 模式: 检测 443 占用情况, 非法则警告退出
# ============================================================
Step3_InstallNginx_Panel() {
    log info "Step 3 (面板模式): 检测传输模式并配置 Nginx"

    # 0. 确保 panel-common.sh 已加载 (DetectPanel 可能因路径问题未找到)
    if ! type DetectTransportMode >/dev/null 2>&1; then
        log warn "DetectTransportMode 未定义，尝试重新加载 panel-common.sh"
        _panel_dir=""
        for _d in "$(cd "$(dirname "$0")" 2>/dev/null && pwd)/panels" "/tmp/panels" "$HOME/panels"; do
            # 用 -s (非空) 而非 -f: 避免空文件被误判为"已存在" (见 DetectPanel 处说明)
            if [ -s "${_d}/panel-common.sh" ]; then
                _panel_dir="$_d"
                break
            fi
        done
        # 仍未找到 → 从 NODEHUB_URL 下载
        if [ -z "$_panel_dir" ] && [ -n "${NODEHUB_URL:-}" ]; then
            _dl_dir="$HOME/panels"
            mkdir -p "$_dl_dir"
            for _f in panel-common.sh panel-1panel.sh panel-btpanel.sh; do
                wget -q --timeout=30 --tries=2 -O "${_dl_dir}/${_f}" "${NODEHUB_URL}/panels/${_f}" 2>/dev/null || true
            done
            if [ -s "${_dl_dir}/panel-common.sh" ]; then
                _panel_dir="$_dl_dir"
                log info "面板脚本已从 ${NODEHUB_URL}/panels/ 下载到 ${_dl_dir}"
            fi
        fi
        if [ -n "$_panel_dir" ] && [ -s "${_panel_dir}/panel-common.sh" ]; then
            # shellcheck disable=SC1090
            . "${_panel_dir}/panel-common.sh"
            log info "已加载 ${_panel_dir}/panel-common.sh"
            # 按面板类型加载专用脚本
            case "${_PANEL_TYPE:-}" in
                1panel)
                    [ -f "${_panel_dir}/panel-1panel.sh" ] && . "${_panel_dir}/panel-1panel.sh" && log info "已加载 panel-1panel.sh"
                    ;;
                btpanel|aapanel)
                    [ -f "${_panel_dir}/panel-btpanel.sh" ] && . "${_panel_dir}/panel-btpanel.sh" && log info "已加载 panel-btpanel.sh"
                    ;;
            esac
        else
            # 最后兜底: 内联实现核心函数
            log warn "panel-common.sh 无法加载，使用内联兜底实现"
            _TRANSPORT_MODE="other"
            if [ -f ~/node.json ]; then
                _v2_name=$(jq -r '.v2_name // empty' ~/node.json 2>/dev/null || true)
                case "$_v2_name" in
                    *xhttp*) _TRANSPORT_MODE="xhttp" ;;
                    *vision*|*reality*) _TRANSPORT_MODE="vision" ;;
                esac
            fi
        fi
    fi

    # 1. 从 ~/node.json 的 v2_name 判断传输模式
    DetectTransportMode 2>/dev/null || true
    # 防御: DetectTransportMode 因故未赋值时给默认值, 避免 set -u 直接退出
    _PANEL_TRANSPORT="${_TRANSPORT_MODE:-other}"
    log info "面板传输模式: ${_PANEL_TRANSPORT} (由 v2_name 判定)"

    # 2. vision 模式: xray 直接监听 node_port, 不需要 nginx
    #    node_port=443 与面板冲突有两道防线:
    #      (1) DetectPanel() 预检 — 拦截 LoadEnv 解析出的 node_port=443
    #      (2) 此处补检 — Step1_Register 会用面板回传值覆盖 node_port
    #          (重装场景: 面板侧仍存有旧 node_port=443), 此时 (1) 已放行, 必须在此拦截
    if [ "${_PANEL_TRANSPORT}" = "vision" ]; then
        if [ "${node_port}" = "443" ]; then
            die "vision+面板: node_port=443 与面板自身 443 冲突 (Step1_Register 回传了 node_port=443?)。请在 ~/.env 设置 NODE_PORT=<非443>(如 2053) 后重跑。"
        fi
        log info "vision 模式: xray 直接监听 ${node_port}, 不需要 nginx 配置"
        return 0
    fi

    # 3. xhttp 模式: 从面板 API 下载 proxy.conf
    if [ "${_PANEL_TRANSPORT}" != "xhttp" ]; then
        log warn "未知传输模式 (${_PANEL_TRANSPORT})，跳过 Nginx 配置"
        return 0
    fi

    _panel_proxy_conf="/tmp/panel-proxy.conf"
    _conf_http_code=$(curl -sS --connect-timeout 30 --max-time 60 \
        -o "${_panel_proxy_conf}" \
        -w "%{http_code}" \
        -H "Authorization: Bearer ${API_TOKEN}" \
        -d "node_id=${NODE_ID}" \
        "${API_URL}/api/node/nginx_config") || true

    log info "面板 nginx_config API 返回: HTTP ${_conf_http_code}"

    if [ "${_conf_http_code}" != "200" ]; then
        log error "xhttp 模式需要 nginx 配置，但面板 API 返回 HTTP ${_conf_http_code}"
        return 1
    fi

    # 4. 确认 SSL 证书 (由 Step1_5_DownloadSSL 下载)
    _cert_path="/etc/ssl/${root_domain}.pem"
    _key_path="/etc/ssl/${root_domain}.key"

    if [ ! -f "${_cert_path}" ] || [ ! -f "${_key_path}" ]; then
        log error "SSL 证书不存在: ${_cert_path} 或 ${_key_path}"
        log error "请确保 Step 1.5 已正常执行"
        return 1
    fi

    # 5. 从面板下发的 proxy.conf 提取 xray upstream 端口
    if type ParsePanelProxyConf >/dev/null 2>&1; then
        ParsePanelProxyConf "${_panel_proxy_conf}"
    else
        # 兜底: 内联解析 proxy.conf
        _extracted_upstream=$(grep -oP 'server\s+127\.0\.0\.1:\K[0-9]+' "${_panel_proxy_conf}" 2>/dev/null | head -1 || true)
        [ -z "$_extracted_upstream" ] && _extracted_upstream=$(grep -oP 'proxy_pass\s+http://127\.0\.0\.1:\K[0-9]+' "${_panel_proxy_conf}" 2>/dev/null | head -1 || true)
        [ -z "$_extracted_upstream" ] && _extracted_upstream="8443"
        log info "proxy.conf 解析 (内联): upstream_port=${_extracted_upstream}"
    fi
    _xray_upstream_port="${_extracted_upstream}"
    log info "xray upstream 端口: ${_xray_upstream_port}"

    # 6. 按面板类型调用专用脚本
    case "${_PANEL_TYPE}" in
        1panel)
            Panel1Panel_Setup "${root_domain}" "${_cert_path}" "${_key_path}" "${_xray_upstream_port}" "${_panel_proxy_conf}"
            ;;
        btpanel|aapanel)
            PanelBtPanel_Setup "${root_domain}" "${_cert_path}" "${_key_path}" "${_xray_upstream_port}" "${_panel_proxy_conf}"
            ;;
        *)
            log error "未知面板类型: ${_PANEL_TYPE}，跳过 Nginx 配置"
            return 1
            ;;
    esac
    return $?
}

# ============================================================
# Step 3.5: hy2 动态端口 UDP 映射 (30000-32000 → node_port)
# 自动检测 nftables / iptables 后端，无需手动开关
# ============================================================
Step3_5_SetupHy2PortHop() {
    # ---- 守卫: 仅当 v2_name 含 hy2 时才需要 UDP 端口跳跃映射 ----
    # 背景: hy2 已不再是默认协议; 非 hy2 节点 (vision/xhttp/reality 等) 无需把
    #       30000-32000/UDP 聚合到 node_port, 故不再无条件写入 NAT 重定向规则。
    #       v2_name 在 LoadEnv 解析、Step1_Register 由面板回传覆盖后, 此处已是最终值。
    case "${v2_name:-}" in
        *hy2*)
            log info "Step 3.5: v2_name='${v2_name}' 含 hy2 → 配置端口跳跃映射"
            ;;
        *)
            log info "Step 3.5: v2_name='${v2_name:-空}' 不含 hy2 → 跳过 UDP 端口转发到 ${node_port}"
            return 0
            ;;
    esac

    _hop_start="${HY2_PORT_HOP_START:-30000}"
    _hop_end="${HY2_PORT_HOP_END:-32000}"
    _hop_target="${HY2_PORT_HOP_TARGET:-${node_port}}"

    # 自动检测可用的防火墙后端，均不可用时尝试安装
    if command -v nft >/dev/null 2>&1; then
        _backend="nft"
    elif command -v iptables >/dev/null 2>&1; then
        _backend="iptables"
    else
        log info "Step 3.5: nft 和 iptables 均不可用，尝试自动安装 nftables"
        if AptGet install -y -qq nftables 2>/dev/null && command -v nft >/dev/null 2>&1; then
            _backend="nft"
            log info "nftables 安装成功"
        elif AptGet install -y -qq iptables 2>/dev/null && command -v iptables >/dev/null 2>&1; then
            _backend="iptables"
            log info "iptables 安装成功"
        else
            log error "Step 3.5: nft 和 iptables 安装均失败，跳过端口映射"
            return 1
        fi
    fi

    log info "Step 3.5: 配置 hy2 动态端口映射 ${_hop_start}-${_hop_end}/UDP → ${_hop_target}/UDP (后端: ${_backend})"

    # ============================================================
    # nftables 分支 — 使用 inet 协议族，一条规则同时处理 IPv4+IPv6
    # ============================================================
    if [ "${_backend}" = "nft" ]; then
        # 创建表和链 (幂等: 已存在不报错)
        nft add table inet nat
        nft add chain inet nat prerouting '{ type nat hook prerouting priority -100 ; }'

        # 检查规则是否已存在
        if nft list chain inet nat prerouting 2>/dev/null | grep -q "udp dport ${_hop_start}-${_hop_end} redirect to :${_hop_target}"; then
            log info "nftables 规则已存在，跳过"
        else
            nft add rule inet nat prerouting udp dport "${_hop_start}-${_hop_end}" redirect to :"${_hop_target}"
            log info "nftables 规则已添加 (inet, IPv4+IPv6)"
        fi

        # 持久化: 写入 systemd service
        _rule_script="/usr/local/bin/hy2-port-hop-rules.sh"
        cat > "$_rule_script" << RULE_EOF
#!/bin/sh
nft add table inet nat
nft add chain inet nat prerouting '{ type nat hook prerouting priority -100 ; }'
nft list chain inet nat prerouting 2>/dev/null | grep -q 'udp dport ${_hop_start}-${_hop_end} redirect to :${_hop_target}' || \\
    nft add rule inet nat prerouting udp dport ${_hop_start}-${_hop_end} redirect to :${_hop_target}
RULE_EOF
        chmod +x "$_rule_script"

        _service_file="/etc/systemd/system/hy2-port-hop.service"
        cat > "$_service_file" << SVC_EOF
[Unit]
Description=Hysteria2 Port Hopping nftables rules (${_hop_start}-${_hop_end} → ${_hop_target}/UDP)
After=network.target

[Service]
Type=oneshot
ExecStart=${_rule_script}
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
SVC_EOF

        systemctl daemon-reload
        systemctl enable hy2-port-hop
        log info "hy2-port-hop systemd service 已启用 (nftables)"

    # ============================================================
    # iptables 分支 — 保持原有逻辑
    # ============================================================
    else
        # 安装 iptables-persistent — 预先注入 debconf 应答，避免交互式弹窗阻塞自动化脚本
        echo "iptables-persistent iptables-persistent/autosave_v4 boolean true" | debconf-set-selections 2>/dev/null || true
        echo "iptables-persistent iptables-persistent/autosave_v6 boolean true" | debconf-set-selections 2>/dev/null || true
        DEBIAN_FRONTEND=noninteractive AptGet install -y -qq iptables-persistent

        # IPv4 规则 (幂等: -C 检查存在则跳过)
        if ! iptables -t nat -C PREROUTING -p udp --dport "${_hop_start}:${_hop_end}" -j REDIRECT --to-port "${_hop_target}" 2>/dev/null; then
            iptables -t nat -A PREROUTING -p udp --dport "${_hop_start}:${_hop_end}" -j REDIRECT --to-port "${_hop_target}"
            log info "IPv4 iptables 规则已添加"
        else
            log info "IPv4 iptables 规则已存在，跳过"
        fi

        # IPv6 规则 (幂等)
        if ! ip6tables -t nat -C PREROUTING -p udp --dport "${_hop_start}:${_hop_end}" -j REDIRECT --to-port "${_hop_target}" 2>/dev/null; then
            ip6tables -t nat -A PREROUTING -p udp --dport "${_hop_start}:${_hop_end}" -j REDIRECT --to-port "${_hop_target}"
            log info "IPv6 iptables 规则已添加"
        else
            log info "IPv6 iptables 规则已存在，跳过"
        fi

        # 持久化
        netfilter-persistent save
        log info "iptables 规则已持久化 (netfilter-persistent)"

        # 备用: 写入 systemd service 确保重启后生效
        _rule_script="/usr/local/bin/hy2-port-hop-rules.sh"
        cat > "$_rule_script" << RULE_EOF
#!/bin/sh
iptables -t nat -C PREROUTING -p udp --dport ${_hop_start}:${_hop_end} -j REDIRECT --to-port ${_hop_target} 2>/dev/null || \\
    iptables -t nat -A PREROUTING -p udp --dport ${_hop_start}:${_hop_end} -j REDIRECT --to-port ${_hop_target}
ip6tables -t nat -C PREROUTING -p udp --dport ${_hop_start}:${_hop_end} -j REDIRECT --to-port ${_hop_target} 2>/dev/null || \\
    ip6tables -t nat -A PREROUTING -p udp --dport ${_hop_start}:${_hop_end} -j REDIRECT --to-port ${_hop_target}
RULE_EOF
        chmod +x "$_rule_script"

        _service_file="/etc/systemd/system/hy2-port-hop.service"
        cat > "$_service_file" << SVC_EOF
[Unit]
Description=Hysteria2 Port Hopping iptables rules (${_hop_start}-${_hop_end} → ${_hop_target}/UDP)
After=network.target

[Service]
Type=oneshot
ExecStart=${_rule_script}
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
SVC_EOF

        systemctl daemon-reload
        systemctl enable hy2-port-hop
        log info "hy2-port-hop systemd service 已启用 (iptables)"
    fi

    log info "Step 3.5 完成 — 后端: ${_backend}, 端口映射: ${_hop_start}-${_hop_end}/UDP → ${_hop_target}/UDP"
}

# ============================================================
# Step 4: 部署 nodeAgent.sh 到 /etc/crontab
# ============================================================
Step4_DeployCrontab() {
    log info "Step 4: 部署定时任务"

    # ------------------------------------------------------------
    # 0. 确保 cron 守护进程已安装并运行
    # 最小化 Debian/Ubuntu 镜像 (容器/云主机) 可能未预装 cron,
    # 导致 /etc/crontab 不存在 → sed -i 报 "can't read /etc/crontab"
    # ------------------------------------------------------------
    if [ ! -x /usr/sbin/cron ] && [ ! -x /usr/sbin/crond ]; then
        log info "cron 未安装，安装中..."
        AptGet install -y -qq cron || die "cron 安装失败"
    fi

    # 双保险: 即使已安装 cron 也确保 /etc/crontab 存在 (touch 幂等)
    if [ ! -f /etc/crontab ]; then
        log warn "/etc/crontab 不存在，创建空文件"
        touch /etc/crontab
    fi

    # 下载 nodeAgent.sh (每小时执行)
    wget -N --timeout=60 --tries=3 -P ~ "${NODEHUB_URL}/nodeAgent.sh" \
        || die "nodeAgent.sh 下载失败: ${NODEHUB_URL}/nodeAgent.sh"
    chmod +x ~/nodeAgent.sh

    # 校验 nodeAgent.sh 下载完整性 (与前端通信的关键文件)
    # why: nodeAgent.sh 是与前端通信的关键文件, 缺失/为空会导致节点无法使用。
    #   某些网络异常下 wget 仍可能返回成功但写入空文件或 HTML 错误页,
    #   仅靠 wget 退出码无法识别, 故必须显式校验: 文件非空 且 以 #! 开头。
    #   另: wget -N 在本地已存在脏文件且服务器时间戳未更新时会跳过下载,
    #   导致历史脏文件永久残留, 故校验失败时强制删除后重新下载修复。
    _agent_file=~/nodeAgent.sh
    if [ ! -s "$_agent_file" ] || [ "$(head -c 2 "$_agent_file" 2>/dev/null)" != "#!" ]; then
        log warn "nodeAgent.sh 校验失败 (空文件或非 #! 开头), 强制删除后重新下载"
        rm -f "$_agent_file"
        wget --timeout=60 --tries=3 -O "$_agent_file" "${NODEHUB_URL}/nodeAgent.sh" \
            || die "nodeAgent.sh 强制重新下载失败: ${NODEHUB_URL}/nodeAgent.sh"
        chmod +x "$_agent_file"
        if [ ! -s "$_agent_file" ] || [ "$(head -c 2 "$_agent_file" 2>/dev/null)" != "#!" ]; then
            log error "nodeAgent.sh 文件内容前 200 字符: $(head -c 200 "$_agent_file" 2>/dev/null)"
            die "nodeAgent.sh 校验失败: 文件为空或未以 #! 开头 (${_agent_file}) — 下载源可能损坏: ${NODEHUB_URL}/nodeAgent.sh"
        fi
    fi
    log info "nodeAgent.sh 已下载并校验通过 (以 #! 开头, $(wc -c < "$_agent_file") bytes)"

    # 下载 nodeMonitor.sh (每分钟执行)
    # 与上方 nodeAgent.sh 同口径的完整性校验 + 强制重下: cron 每分钟静默执行,
    # 坏脚本只往 /tmp 日志刷语法错误、空脚本安静退出 0, 均无任何告警 —
    # 流量采样 (~/nodeMonitor.json) 静默停摆, 只能靠安装期把好内容关
    FetchValidated script "${HOME}/nodeMonitor.sh" "${NODEHUB_URL}/nodeMonitor.sh" \
        || die "nodeMonitor.sh 下载或校验失败 (非空+#! 开头, 已尝试强制重下): ${NODEHUB_URL}/nodeMonitor.sh"
    chmod +x ~/nodeMonitor.sh
    log info "nodeMonitor.sh 已下载到 ~/"

    # 错峰调度: 使用安装时的分钟数
    install_min=$(date +%M)

    # 写入 /etc/crontab: 清除旧条目后追加新条目
    # 清除旧的 nodeAgent/nodeMonitor/nodeStatus 条目
    sed -i '/nodeAgent\.sh/d; /nodeMonitor\.sh/d; /nodeStatus\.sh/d' /etc/crontab

    # /etc/crontab 需要指定用户字段
    _cron_user="$(whoami)"
    {
        echo "${install_min} * * * * ${_cron_user} /bin/sh ~/nodeAgent.sh >> ~/nodeLogs 2>&1"
        echo "* * * * * ${_cron_user} /bin/sh ~/nodeMonitor.sh >> /tmp/nodeMonitor.log 2>&1"
    } >> /etc/crontab

    log info "/etc/crontab 已配置: nodeAgent 每小时第 ${install_min} 分钟 | nodeMonitor 每分钟"

    # ------------------------------------------------------------
    # 启用并重启 cron 服务, 使新条目立即生效
    # Debian/Ubuntu: cron.service | RHEL 系: crond.service
    # ------------------------------------------------------------
    _cron_started=""
    for _cron_svc in cron crond; do
        if systemctl list-unit-files 2>/dev/null | grep -q "^${_cron_svc}\.service"; then
            systemctl enable "$_cron_svc" 2>/dev/null || true
            systemctl restart "$_cron_svc" 2>/dev/null || true
            _cron_started="$_cron_svc"
            break
        fi
    done
    if [ -n "$_cron_started" ]; then
        log info "${_cron_started} 服务已启用并重启"
    else
        log warn "未找到 cron/crond systemd 服务单元，请手动确认定时任务守护进程在运行"
    fi

    log info "/etc/crontab 已配置: nodeAgent 每小时第 ${install_min} 分钟 | nodeMonitor 每分钟"
}

# ============================================================
# Step 2.6: 缓存命中时同步补报解锁数据 (重装单次拉取优化)
# 背景: 重装时 /tmp 下四份检测缓存若仍在, unlockCheck 无需重新探测
#       (解析+上报仅数秒)。此时在 Step3 拉取 config 之前同步补报,
#       面板先恢复 node_unlock, Step3 一次拉到含解锁路由的最终配置,
#       无需 Step4.5 的二次拉取+重启 — 避免 config.json 拉两遍。
# 缓存不完整 (全新安装) → 跳过, 走 Step4.5 异步闭环
#   (bootstrap + closure 两次拉取, 非阻塞设计的固有代价)。
#   空文件 (0 字节, 上次检测中途失败的重定向残留) 会先被删除 —
#   unlockCheck RunUnlockCheck 仅按 -f 判断是否跳过探测, 空文件不删则
#   异步路径同样不重新探测 → 上报缺整块字段 → 解锁路由丢失。
# 三重回退 (均安全降级到异步闭环, 只是多拉一次):
#   ① 下载或内容校验失败 (非空+#! 校验, 失败自动强制重下)  ② 脚本执行失败
#   ③ 上报响应无 "updated":[..."] 非空数组
#   (防缓存存在但解析为空 → 面板 node_unlock 仍空 → 单次拉取丢失解锁路由)
# 副作用: 置 _unlock_synced=true, 供 Step4_5 跳过异步闭环
# ============================================================
Step2_6_PreSyncUnlock() {
    log info "Step 2.6: 检查解锁检测缓存 (命中则同步补报, 避免二次拉取配置)"

    _all_cached=true
    # 注: 缓存只判非空、不做时效判定 — owner 裁定 (f-b0e23df0 won't fix):
    # 节点 IP 的解锁结果一般不会变化, 重装沿用既有缓存属可接受行为,
    # 无需 24h 过期/每日巡检; 需强制刷新走 python3 ~/manage.py unlock (清缓存重探)
    for _f in /tmp/media_unlock_clean.txt /tmp/media_check_clean.txt \
              /tmp/check_google_scholar_unlock.json /tmp/notebooklm_check_result.json; do
        if [ -s "$_f" ]; then
            continue
        fi
        _all_cached=false
        if [ ! -f "$_f" ]; then
            # 缺失 = 全新安装, 异步路径 (RunUnlockCheck 按 -f 判断) 会重新探测
            continue
        fi
        # 存在但为空 (0 字节): 上次检测中途失败, shell 重定向先建文件后失败留下的残留。
        # 不删除的话异步路径会把它当作"已缓存"跳过探测 → 同步/异步两条路都不重探
        # → 上报缺整块字段 → 面板 node_unlock 不全 → config 丢失解锁路由。
        log warn "检测缓存为空文件 (上次检测可能中途失败): ${_f} — 已删除, 让 Step4.5 重新探测"
        rm -f "$_f"
    done

    if [ "$_all_cached" != "true" ]; then
        log info "解锁检测缓存不完整 (全新安装或上次检测失败), 走 Step4.5 异步闭环"
        return 0
    fi

    # 下载 + 内容校验 + 脏文件自愈 (f-24eb4a13): 截断的 unlockCheck.sh
    # 语法报错退出、空文件安静退出 0, 后台 nohup 死掉不推 Telegram →
    # 解锁上报静默缺失; 且 wget -N 不重下脏文件, 必须校验+强制重下
    FetchValidated script /tmp/unlockCheck.sh "${NODEHUB_URL}/unlockCheck.sh" \
        || { log warn "unlockCheck.sh 下载或校验失败 (非空+#! 开头, 已尝试强制重下), 回退 Step4.5 异步闭环"; return 0; }
    chmod +x /tmp/unlockCheck.sh

    log info "缓存命中, 同步补报解锁数据 (仅解析+上报, 数秒)..."
    if ! UC_REPORT_ONLY=1 sh /tmp/unlockCheck.sh > /tmp/unlockCheck.out 2>&1; then
        log warn "同步补报执行失败, 回退 Step4.5 异步闭环"
        return 0
    fi

    # 校验上报确实携带了解锁数据 (响应含非空 updated 数组);
    # 失败/空数据 → 面板 node_unlock 仍为空, 必须回退异步闭环重新拉取
    if ! grep -q '"updated":\["' /tmp/unlockCheck.out; then
        log warn "同步补报未携带解锁数据 (缓存可能已失效), 回退 Step4.5 异步闭环"
        return 0
    fi

    _unlock_synced=true
    log info "解锁数据已同步补报 — Step3 将一次拉到含解锁路由的最终配置 (单次拉取)"
}

# ============================================================
# Step 4.5: 下载并后台启动 unlockCheck.sh
# (缓存命中的重装已由 Step 2.6 同步补报, 此处跳过 — config.json 仅拉取一次)
# 容错: unlockCheck 属非关键收尾组件, 下载/校验失败仅告警放行不中断安装
#       (f-7745b04d, 与 Step2.6/Step4.6 同口径); 解锁闭环可事后 python3 ~/manage.py unlock 补做
# ============================================================
Step4_5_LaunchUnlockCheck() {
    # Step 2.6 已同步补报 (缓存命中) → 无需异步闭环, 跳过二次拉取+重启
    if [ "${_unlock_synced:-}" = "true" ]; then
        log info "Step 4.5: 解锁数据已由 Step 2.6 同步补报, 跳过异步 unlockCheck (config.json 仅拉取一次)"
        return 0
    fi

    log info "Step 4.5: 下载并后台启动 unlockCheck.sh"

    # 下载 + 内容校验 + 脏文件自愈 (f-24eb4a13, 与 Step 2.6 同口径):
    # 坏脚本 nohup 后台死掉无任何告警 → 解锁数据不再上报、面板 node_unlock
    # 缺失、config.json 丢解锁路由, 无自动恢复
    # 容错 (f-7745b04d): 下载/校验失败仅告警放行 — 此刻 xray/nginx 已就绪,
    # return 1 在 set -e 下会把整套安装在最后一步误判为失败 (假告警,
    # Step4.6/安装摘要全部跳过), 404 类确定性失败重试也救不了
    FetchValidated script /tmp/unlockCheck.sh "${NODEHUB_URL}/unlockCheck.sh" \
        || { log warn "unlockCheck.sh 下载或校验失败 (非空+#! 开头, 已尝试强制重下), 跳过解锁检测 (安装不受影响, 可事后 python3 ~/manage.py unlock 补做)"; return 0; }
    chmod +x /tmp/unlockCheck.sh
    log info "unlockCheck.sh 已下载到 /tmp/"

    # 安装器运行标记 — 必须在 nohup 之前写入 (避免 unlockCheck 启动瞬间读到"无标记")
    # unlockCheck.sh 的 RefreshXrayConfig 会轮询本标记+PID, 等安装器完全退出后
    # 才重拉 config/restart xray — 消除缓存命中秒级完成时与安装收尾
    # (服务状态检查 systemctl is-active xray) 的竞态, 避免 Telegram 假警报。
    # 路径: /run/nodehub/ 为 root 专属目录 (非 root 不可写), 不用 /tmp 固定路径 —
    #       root 的 "echo $$ > /tmp/固定路径" 会跟随本地用户预置的符号链接截断任意文件
    #       (不安全临时文件); /run 重启自清, 亦免除跨重启 PID 复用误判。
    # 容错: 标记写入失败仅告警不中断 (握手只是消除交叠, unlockCheck 见无标记直接继续)。
    # 清理: 正常路径 Main 收尾处 / 异常路径 OnError trap; 残留亦无害 (PID 已死)。
    if mkdir -p /run/nodehub 2>/dev/null \
        && echo $$ > /run/nodehub/installer.marker 2>/dev/null; then
        :
    else
        log warn "安装器运行标记写入失败 (/run/nodehub/installer.marker), 跳过与 unlockCheck 的退出握手"
    fi

    nohup sh /tmp/unlockCheck.sh > /tmp/unlockCheck.out 2>&1 &
    _pid=$!
    log info "unlockCheck.sh 已后台启动 (PID=${_pid})，输出: /tmp/unlockCheck.out"
}

# ============================================================
# Step 4.6: 部署 manage.py + manage.sh 兼容入口到 ~/ (节点运维菜单)
# manage.py: 菜单主体 (python3 标准库实现, 由 manage.sh 改造而来);
#            职责: 重新测试流媒体解锁 / 节点故障自检 / 重启服务 / 同步 SSL 等
# manage.sh: 兼容入口 + 远程优先自更新 — 历史用法 `sh ~/manage.sh <子命令>`
#            继续可用; 每次运行先从 NODEHUB_URL 拉最新 manage.py
#            (非空+#!+py_compile 三关校验, ≤15s 超时) 替换 ~/manage.py 后
#            exec, 拉取/校验失败自动回退本地副本 (MANAGE_LOCAL=1 可跳过)
#            → 资源站改 manage.py 即全量节点生效, 无需逐台重装
# 下载统一走 FetchValidated script (非空 + #! 开头校验 + 脏文件自愈)
# 容错: 运维脚本非节点运行必需, 下载失败仅告警不中断安装
# ============================================================
Step4_6_DeployManageScript() {
    log info "Step 4.6: 部署 manage.py + manage.sh 到 ~/"

    FetchValidated script ~/manage.py "${NODEHUB_URL}/manage.py" \
        || { log warn "manage.py 部署失败 (节点可正常运行, 稍后可手动重试)"; return 0; }
    chmod +x ~/manage.py

    FetchValidated script ~/manage.sh "${NODEHUB_URL}/manage.sh" \
        || { log warn "manage.sh 兼容入口部署失败 (可直接用 python3 ~/manage.py, 不影响功能)"; return 0; }
    chmod +x ~/manage.sh

    log info "manage.py 已部署到 ~/ ($(wc -c < ~/manage.py) bytes) — 用法: python3 ~/manage.py (兼容入口: sh ~/manage.sh)"
}


# ============================================================
# Step Final: 安装成功后自删除脚本本体 — 避免安装方式泄漏
# 触发: 仅 Main() 全部步骤成功后调用 (失败路径不删, 便于重跑/排查)
# 跳过: KEEP_INSTALLER=1 (保留脚本供调试) | 管道安装 ($0=sh, 无实体文件)
# 安全: 仅当文件存在且以 #! 开头才删, 避免误删无关文件; 删除失败仅告警不中断
# 注: 父 shell 内存中的执行命令 (history) 无法由本脚本清除, 如需彻底抹除
#       请在安装命令前加空格 (HISTCONTROL=ignorespace) 或事后手动清理 history
# ============================================================
SelfDestruct() {
    if [ "${KEEP_INSTALLER:-0}" = "1" ]; then
        log info "KEEP_INSTALLER=1, 保留安装脚本: ${_SCRIPT_PATH}"
        return 0
    fi

    # 管道方式安装 (curl ... | sh) 时 $0 是解释器名, 无实体脚本可删
    case "${_SCRIPT_NAME}" in
        sh|bash|dash|ash|zsh)
            log debug "管道方式安装 (${_SCRIPT_NAME}), 无脚本文件可删, 跳过自删除"
            return 0
            ;;
    esac

    if [ -f "${_SCRIPT_PATH}" ] && [ "$(head -c 2 "${_SCRIPT_PATH}" 2>/dev/null)" = "#!" ]; then
        if rm -f "${_SCRIPT_PATH}" 2>/dev/null; then
            log info "安装成功, 安装脚本已自删除: ${_SCRIPT_PATH}"
        else
            log warn "安装脚本自删除失败: ${_SCRIPT_PATH} (可手动删除)"
        fi
    else
        log debug "未找到脚本实体 (${_SCRIPT_PATH}), 跳过自删除"
    fi
}


# ============================================================
# 日志策略部署 — journald 上限 + logrotate 规则 (去重) + 每小时调度
# 与 nodeAgent.sh: EnsureJournaldCap / EnsureLogrotate 同口径 (两个脚本各自独立下发给节点, 按惯例双写;
# 存量节点由 nodeAgent 每轮幂等巡检自愈, 本函数保证新装/重装节点安装期即就位)。
# 方案: plans/log-clean-root-fix.md
# ============================================================
DeployLogPolicy() {
    DeployJournaldCap
    DeployLogrotate
}

# journald 持久日志上限 — 默认 SystemMaxUse = 根盘 10% (封顶 4G), 远高于 nodeAgent 200MB 巡检阈值,
# vacuum 后继续增长必然反复越线告警; 钉在阈值 × 3/4 (150M) 让 journald 自限。
# 生效需重启 journald: 服务 stdout/stderr 流 fd 存于 PID 1 fd store, restart 不中断 (man systemd-journald.service)
DeployJournaldCap() {
    command -v systemctl >/dev/null 2>&1 || { log debug "无 systemctl, 跳过 journald 上限配置"; return 0; }
    [ -d /run/systemd/system ] || { log debug "非 systemd 环境, 跳过 journald 上限配置"; return 0; }
    _jd_conf=/etc/systemd/journald.conf.d/99-nodehub.conf
    _jd_cap_mb="${JOURNALD_MAX_USE_MB:-150}"
    case "$_jd_cap_mb" in ''|*[!0-9]*) _jd_cap_mb=150 ;; esac
    mkdir -p "${_jd_conf%/*}" 2>/dev/null || { log warn "journald 上限配置目录创建失败: ${_jd_conf%/*}"; return 0; }
    cat > "${_jd_conf}.tmp.$$" <<JD_EOF
# NodeHub proxyInstall.sh:DeployJournaldCap / nodeAgent.sh:EnsureJournaldCap 维护 (幂等覆写, 勿手改; 调整用 .env JOURNALD_MAX_USE_MB)
# journald 持久日志上限, 须低于 LOG_CLEAN_JOURNAL_MB=200 巡检阈值, 否则反复告警
[Journal]
SystemMaxUse=${_jd_cap_mb}M
JD_EOF
    if ! mv -f "${_jd_conf}.tmp.$$" "$_jd_conf" 2>/dev/null; then
        rm -f "${_jd_conf}.tmp.$$" 2>/dev/null || true
        log warn "journald 上限配置写入失败: ${_jd_conf} (nodeAgent 每轮巡检会重试)"
        return 0
    fi
    if [ -d /var/log/journal ]; then
        if systemctl restart systemd-journald 2>/dev/null; then
            journalctl --vacuum-size="${_jd_cap_mb}M" >/dev/null 2>&1 || true
            log info "journald 持久日志上限已配置并生效: ${_jd_conf} SystemMaxUse=${_jd_cap_mb}M"
        else
            log warn "journald 上限配置已写入但重启失败 (下次重启后生效): ${_jd_conf}"
        fi
    else
        log info "journald 上限配置已写入 (当前无持久 journal, 持久化后生效): ${_jd_conf}"
    fi
    return 0
}

# logrotate 规则 + 每小时调度
#   * 规则路径与 /etc/logrotate.d 已有规则去重: logrotate 对同一 pattern 先加载者生效, 后加载者判 duplicate
#     跳过且退出码 1; apt nginx 自带 nginx 规则 (daily, 无 maxsize) 先于 nodehub 加载 → 已有人管的目录不重复声明
#   * 每小时执行 (cron.d, 绝对路径): 发行版默认每日一次, maxsize 100M 日内不生效, 高流量节点 access.log
#     日增数百 MB 即破 nodeAgent 512MB 兜底阈值
DeployLogrotate() {
    command -v logrotate >/dev/null 2>&1 || {
        if command -v apt-get >/dev/null 2>&1; then
            apt-get update -qq >/dev/null 2>&1 || true
            DEBIAN_FRONTEND=noninteractive apt-get install -y logrotate >/dev/null 2>&1 || true
        fi
    }
    if ! command -v logrotate >/dev/null 2>&1; then
        log warn "logrotate 未能安装，日志体积兜底清理仍可工作 (nodeAgent 发现超限时会重试安装)"
        return 0
    fi
    mkdir -p /etc/logrotate.d 2>/dev/null || true

    _lr_paths="/var/log/nginx/*.log /var/log/xray/*.log /root/nodeLogs"
    _lr_others=$(grep -ls '/var/log/' /etc/logrotate.d/* | grep -v nodehub 2>/dev/null || true)
    _lr_c=""
    for _lr_f in $_lr_others; do _lr_c="${_lr_c}$(cat "$_lr_f" 2>/dev/null)"; done
    case "$_lr_c" in *'/var/log/nginx'*) _lr_paths="$(printf '%s' "$_lr_paths" | sed 's#/var/log/nginx/\*\.log ##')" ;; esac
    case "$_lr_c" in *'/var/log/xray'*)  _lr_paths="$(printf '%s' "$_lr_paths" | sed 's#/var/log/xray/\*\.log ##')"  ;; esac
    cat > /etc/logrotate.d/nodehub <<LOGROTATE_EOF
${_lr_paths} {
    daily
    rotate 7
    missingok
    notifempty
    compress
    delaycompress
    copytruncate
    maxsize 100M
}
LOGROTATE_EOF
    if logrotate --debug /etc/logrotate.d/nodehub >/dev/null 2>&1; then
        log info "logrotate 规则已配置 (100M, 保留7份): $(printf '%s' "$_lr_paths" | tr '
' ' ')"
    else
        log warn "logrotate 配置校验失败: /etc/logrotate.d/nodehub"
    fi

    _lr_bin=$(command -v logrotate)
    if [ -d /etc/cron.d ]; then
        cat > /etc/cron.d/nodehub-logrotate <<CRON_EOF
# NodeHub proxyInstall.sh:DeployLogrotate / nodeAgent.sh:EnsureLogrotate 维护 (勿手改) — 每小时执行, 让 logrotate.d/nodehub 的 maxsize 100M 生效
SHELL=/bin/sh
PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin
17 * * * * root ${_lr_bin} /etc/logrotate.conf >/dev/null 2>&1
CRON_EOF
        log info "logrotate 每小时调度已配置: /etc/cron.d/nodehub-logrotate"
    else
        log debug "无 /etc/cron.d, 跳过 logrotate 每小时调度 (沿用发行版每日调度)"
    fi
    return 0
}

# ============================================================
# 主流程
# ============================================================
Main() {
    LoadEnv
    DetectPanel
    InitSystem
    DeployLogPolicy
    Step0_ApplyId
    Step1_Register
    # node_name 解析与持久化 (= node_id, alias 展示名)
    ResolveNodeName
    PersistNodeName
    # stat_user = md5(IP): stat 检索主键 (-u), 须在 ProbeHardware 采集 node_ip 之后
    DeriveStatIdentity
    # ServerStatus 移至注册后安装: -u=stat_user=md5(IP) (按 IP 检索) / alias=node_name=node_id
    Step0_5_InstallServerStatus
    Step1_5_DownloadSSL
    Step2_5_InstallAriaNg
    Step2_6_PreSyncUnlock
    Step3_InstallNginx
    Step3_InstallXray
    Step3_5_SetupHy2PortHop
    ConfigureFirewall
    Step2_ResolveDns
    Step4_DeployCrontab
    Step4_5_LaunchUnlockCheck
    Step4_6_DeployManageScript

    log info "===== 安装完成 ====="
    log info "node_id=${NODE_ID}"
    log info "node_name=${node_name:-无} (= node_id, alias 展示名); 读取: cat ~/node.name | grep node_name ~/node.env | jq -r .node_name ~/node.json"
    if [ -n "${STAT_USER:-}" ]; then
        log info "固定节点 (node_class=static): stat 检索键 = STAT_USER (人工命名) — 按 IP 算 md5 的检索契约不适用于本节点"
    else
        log info "stat_user=${stat_user:-未派生} = md5(IP) (IPv4 优先) — 外部项目按 IP 算 md5 匹配 username 即可检索; 读取: grep stat_user ~/node.env | cat ~/node.stat_user"
    fi
    log info "node_ids=${node_ids:-无}"
    log info "node_port=${node_port}"
    log info "API_PANEL=${API_PANEL}"
    log info "配置文件: ~/node.env | ~/node.json | ~/config.json"

    # 面板信息
    if [ -n "${_PANEL_DETECTED:-}" ]; then
        log info "面板: ${_PANEL_DETECTED} (${_PANEL_TYPE:-未知})"
        [ -n "${_PANEL_TRANSPORT:-}" ] && log info "传输模式: ${_PANEL_TRANSPORT}"

        # 写入备注到 ~/node.env
        SetNodeEnv "panel_detected" "${_PANEL_DETECTED}"
        SetNodeEnv "panel_type" "${_PANEL_TYPE:-unknown}"
        [ -n "${_PANEL_TRANSPORT:-}" ] && SetNodeEnv "panel_transport" "${_PANEL_TRANSPORT}"
        SetNodeEnv "panel_remark" "auto-detected-by-proxyInstall"
    fi

    # 服务状态 — 异常时红色标注
    _xray_status=$(systemctl is-active xray 2>/dev/null) || true
    _nginx_status=$(systemctl is-active nginx 2>/dev/null) || true
    # stat_client: 先检测是否安装 (unit 文件存在), 未安装直接标"未安装" —
    # 区别于 "inactive" (装了没跑); 无监控告警语义见 Step0_5 (原则上所有节点都应装监控)
    if [ -f /etc/systemd/system/stat_client.service ]; then
        _stat_status=$(systemctl is-active stat_client 2>/dev/null) || true
    else
        _stat_status="未安装"
    fi
    [ -z "$_xray_status" ]  && _xray_status="未知"
    [ -z "$_nginx_status" ] && _nginx_status="未知"
    [ -z "$_stat_status" ]  && _stat_status="未知"

    # 面板模式下 nginx 状态不做异常判断 (由面板管理)
    if [ -n "${_PANEL_DETECTED:-}" ]; then
        log info "服务状态: xray=${_xray_status} nginx=${_nginx_status} (面板管理) stat_client=${_stat_status}"
    elif [ "$_xray_status" = "active" ] && [ "$_nginx_status" = "active" ] && [ "$_stat_status" = "active" ]; then
        log info "服务状态: xray=${_xray_status} nginx=${_nginx_status} stat_client=${_stat_status}"
    else
        [ "$_xray_status" != "active" ]  && log error "服务状态: xray=${_xray_status}"
        [ "$_nginx_status" != "active" ] && log error "服务状态: nginx=${_nginx_status}"
        [ "$_stat_status" != "active" ]  && log error "服务状态: stat_client=${_stat_status}"
    fi

    # 安装器即将正常退出 — 清除运行标记, 通知 unlockCheck 可开始刷新配置
    # (异常路径由 OnError trap 兜底; 标记残留无害: unlockCheck 见死 PID 直接继续)
    rm -f /run/nodehub/installer.marker 2>/dev/null || true

    # 安装成功，清除 EXIT trap
    trap - EXIT

    # 安装成功后自删除脚本本体 (避免安装方式泄漏; KEEP_INSTALLER=1 可保留调试)
    SelfDestruct
}

Main "$@"
