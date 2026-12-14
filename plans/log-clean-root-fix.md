# 「日志自动清理 — journald 超限」反复告警根治方案 (log-clean-root-fix)

> 状态: 已实施 v1.0 · 2026-12-02 · 决策: Q1 150M / Q2 自动重启 / Q3 access_log 走面板模板 (本仓库不含, 节点侧 B4 备选未启用) / Q4 同批 / Q5 面板机手工落地
> 关联: `nodeAgent.sh` CleanLogs / CheckDiskUsage / EnsureLogrotate, `proxyInstall.sh` DeployLogrotate
> 事件背景: 2026-11-30 起多节点反复推送
> `🚨 日志自动清理 — 单文件超 512MB / journald 超 200MB 阈值, 已兜底截断: ✂ journald (209MB → 128MB) vacuum 收缩`
> (节点 1291 / 209.141.35.23 为例; 触发明细**只有 journald**, nginx/xray 文件未超限)

## 0. 结论 (TL;DR)

| 问题 | 根因 | 解法 | 落地时机 |
| --- | --- | --- | --- |
| journald 告警反复 (本次) | journald 自身默认上限 = 根盘 10% (封顶 4G), **远高于** 脚本 200MB 巡检阈值 → vacuum 后继续涨, 再次越线再次告警, 死循环 | 给 journald 写 drop-in `SystemMaxUse=150M` (阈值 × 3/4), 让它**自限**在阈值之下 | 存量节点: nodeAgent 自更新后首轮 (≤2h, 无需重装); 新装节点: proxyInstall 安装期 |
| 同一告警的「文件超 512MB」分支 (高流量节点, 潜在同类复发) | ① 发行版默认每日只跑一次 logrotate, `maxsize 100M` 一天内不生效; ② apt 安装的 nginx 自带 `/etc/logrotate.d/nginx`, 按字母序先于 `nodehub` 加载, **后者对 nginx 日志整条被判 duplicate 跳过** (本机 logrotate 3.21 实测, 退出码 1) | ① logrotate 改每小时执行; ② nodehub 规则与发行版规则去重 (无人管的路径才接管); ③ 源头减量: 代理站点 `access_log off` (面板模板, 需你决策) | 同上 |
| 告警文案答非所问 | 「处置建议」是静态文本, journald 越线却建议装 logrotate / 精简 access_log (二者对 journald 毫无作用) | 文案按触发源动态生成, 并写明自愈动作已做/未做及原因 | 随 A/B 一起 |

**必须**: 巡检阈值 (512MB / 200MB) 与兜底截断逻辑**保持不变**, 仅退化为纯安全网 (理论上不再触发);
自愈动作全部幂等、恒 return 0 不阻断上报; 失败只在状态迁移时告警一次 (对齐 CheckVnstatHealth 口径)。

## 1. 根因分析

### 1.1 journald: 阈值与上限不一致 = 必然死循环

```
journald.conf(5): SystemMaxUse= 默认 = 所在文件系统的 10%, 封顶 4G
                  SystemMaxFileSize= 默认 = SystemMaxUse 的 1/8
                  MaxRetentionSec= 默认 0 (不按时间清理)
```

* 20G 根盘 → journald 自认为可以占到 2G; 10G 盘 → 1G。脚本却按 200MB 巡检。
* 脚本 `journalctl --vacuum-size=200M` 只删**归档**文件 (活动文件不动), 所以 209M 落到 128M 而非 200M。
* vacuum 不改变 journald 的上限 → 下次照常涨过 200M → 再 vacuum → 再告警。
  涨速取决于节点日志量 (sshd 爆破 / cron / xray stdout 等), 慢则几天一轮, 快则几小时一轮,
  多节点叠加即「频繁报告」。**告警里建议的 logrotate / access_log 与 journald 完全无关, 照做无效。**

### 1.2 文件分支: logrotate 规则被遮蔽 + 调度太稀 (同类告警的另一触发源, 一并处理)

* `maxsize 100M` 只在 logrotate **被调用时**检查; Debian 12 为 `logrotate.timer` 每日 00:00 (cron.daily 在 systemd 下跳过), 其他发行版为 cron.daily。
  高流量节点 access.log 日增数百 MB (2026-10-29 事故: 9 天 5.1G ≈ 570MB/天) → 日内即破 512MB → CleanLogs 截断 + 告警 → 次日再来。
* apt 安装 nginx 自带 `/etc/logrotate.d/nginx` (`daily`/`rotate 52`, **无 maxsize**)。logrotate 对同一 pattern
  **先加载者生效, 后加载者报 duplicate 并跳过**。字母序 `nginx` < `nodehub`, 故 `nodehub` 规则里的 nginx 路径在
  这类节点上**从未生效**, 且每次运行退出码 1 (发行版日志脚本会向 syslog 写 `logrotate: ALERT exited abnormally`)。

  本机复现 (logrotate 3.21.0, `--debug`, 同 pattern 两份规则 a-nginx / z-nodehub):
  ```
  error: z-nodehub:1 duplicate log entry for .../access.log
  error: found error in file z-nodehub, skipping
  rotating pattern: .../access.log  after 1 days (52 rotations)   ← 发行版规则胜出, 无 maxsize
  ```

### 1.3 文案

`CleanLogs` 末尾的「处置建议」是一段写死的字符串, 不区分触发源, 也不反映 `EnsureLogrotate` 是否真的执行过
(它只在**文件**超限时才跑; journald 单独越线时根本不会装 logrotate)。

## 2. 方案

### A. journald 上限自愈 — `EnsureJournaldCap()` (必做)

* 配置: `/etc/systemd/journald.conf.d/99-nodehub.conf` (drop-in; `/etc` 下 admin 优先级, `99-` 排最后覆盖其他 drop-in;
  唯一指令 `SystemMaxUse=`; `SystemMaxFileSize` 不写, 默认自动取其 1/8 ≈ 19M, 轮转粒度足够细)
* 上限取值: `JOURNALD_MAX_USE_MB` (可选 env), 默认 `LOG_CLEAN_JOURNAL_MB × 3/4` = **150M**, 且强制 < 阈值。
  两个数**绑定派生**, 以后改阈值不会再次失配。`LOG_CLEAN_JOURNAL_MB=0` (关闭巡检) 则不接管 journald 配置。
* 幂等: 每轮上报前比对 drop-in 内容, 一致即 debug 留痕返回 (成本 = 读一个小文件); 不一致才写 (临时文件 + `mv` 原子落盘)。
* 生效: 写入后 `systemctl restart systemd-journald`。
  * 安全依据 (man systemd-journald.service): 服务 stdout/stderr 流的 fd 存于 PID 1 的 fd store, **`systemctl restart` 不中断这些流, stop/start 才会断**。该机制自 systemd 219 引入 (NEWS), 全部在网节点均具备; 运行时仍以 `systemctl show systemd-journald -p FileDescriptorStoreMax` > 0 为门禁, 不满足则**不重启** (配置留待下次开机生效, 期间继续靠 vacuum 兜底)。
  * 仅当 `/var/log/journal` 存在 (持久 journal, 真正占盘) 才重启 + 主动 `journalctl --vacuum-size=<cap>M` 收缩一次:
    journald 只在**轮转时**才按上限回收归档, 不主动收缩的话首轮 CleanLogs 仍会按旧的 209M 越线告警。
  * 无持久 journal (volatile, 只占 tmpfs) → 只落配置不重启。
* 告警语义 (对齐 CheckVnstatHealth): 成功 `log info` (不推 TG); 写入/重启失败仅**首次** `warn`, 持续失败静默 debug;
  恢复 `info`。状态文件 `~/nodeAgent.journald.state` (ok/fail)。
* 调用位置: `Main()` 中 `CheckDiskUsage` 之后、`CleanLogs` 之前 (先自愈再巡检, 存量节点首轮即静默收敛, 一次告警都不发)。

示意 (最终以实现为准):

```sh
EnsureJournaldCap() {
    _jc_trip_mb="${LOG_CLEAN_JOURNAL_MB:-200}"; case "$_jc_trip_mb" in ''|*[!0-9]*) _jc_trip_mb=200 ;; esac
    [ "$_jc_trip_mb" -gt 0 ] || return 0                      # 巡检关闭 → 不接管
    _jc_cap_mb="${JOURNALD_MAX_USE_MB:-$((_jc_trip_mb * 3 / 4))}"
    case "$_jc_cap_mb" in ''|*[!0-9]*) _jc_cap_mb=$((_jc_trip_mb * 3 / 4)) ;; esac
    [ "$_jc_cap_mb" -lt "$_jc_trip_mb" ] || _jc_cap_mb=$((_jc_trip_mb * 3 / 4))   # 上限必须低于阈值
    command -v systemctl >/dev/null 2>&1 || return 0
    [ -d /run/systemd/system ] || return 0                    # 非 systemd 环境
    _jc_conf=/etc/systemd/journald.conf.d/99-nodehub.conf
    _jc_want="# NodeHub nodeAgent.sh:EnsureJournaldCap 维护, 调整请用 .env JOURNALD_MAX_USE_MB
[Journal]
SystemMaxUse=${_jc_cap_mb}M"
    _jc_state_f=~/nodeAgent.journald.state; _jc_prev=$(cat "$_jc_state_f" 2>/dev/null || true)
    if [ "$(cat "$_jc_conf" 2>/dev/null)" = "$_jc_want" ]; then
        printf 'ok\n' > "$_jc_state_f" 2>/dev/null || true
        [ "$_jc_prev" = "fail" ] && log info "journald 上限配置已恢复: SystemMaxUse=${_jc_cap_mb}M"
        log debug "日志策略巡检: journald 上限 SystemMaxUse=${_jc_cap_mb}M 已就位"; return 0
    fi
    if ! { mkdir -p "${_jc_conf%/*}" 2>/dev/null && printf '%s\n' "$_jc_want" > "${_jc_conf}.tmp.$$" 2>/dev/null \
            && mv -f "${_jc_conf}.tmp.$$" "$_jc_conf" 2>/dev/null; }; then
        rm -f "${_jc_conf}.tmp.$$" 2>/dev/null || true
        printf 'fail\n' > "$_jc_state_f" 2>/dev/null || true
        if [ "$_jc_prev" != "fail" ]; then log warn "journald 上限配置写入失败: ${_jc_conf} — 期间仍按 ${_jc_trip_mb}MB 兜底 vacuum"; fi
        return 0
    fi
    _jc_note="无持久 journal, 配置待持久化后生效"
    if [ -d /var/log/journal ]; then
        _jc_fdmax=$(systemctl show systemd-journald -p FileDescriptorStoreMax 2>/dev/null | cut -d= -f2)
        if [ "${_jc_fdmax:-0}" -gt 0 ] 2>/dev/null; then
            systemctl restart systemd-journald 2>/dev/null && _jc_note="已重启 journald 生效" \
                || _jc_note="journald 重启失败 (配置已落盘, 下次重启生效)"
        else
            _jc_note="无 fd store, 未重启 journald (避免断服务 stdout 流), 下次重启生效"
        fi
        command -v journalctl >/dev/null 2>&1 && journalctl --vacuum-size="${_jc_cap_mb}M" >/dev/null 2>&1 || true
    fi
    printf 'ok\n' > "$_jc_state_f" 2>/dev/null || true
    log info "journald 上限已配置: ${_jc_conf} SystemMaxUse=${_jc_cap_mb}M (巡检阈值 ${_jc_trip_mb}MB) — ${_jc_note}"
    return 0
}
```

### B. 文件日志链路 (建议同批, 可拆开审)

**B1. logrotate 每小时执行** — `/etc/cron.d/nodehub-logrotate` (由 EnsureLogrotate / DeployLogrotate 幂等部署, 写 `command -v logrotate` 的绝对路径, cron.d 默认 PATH 不含 sbin):

```
17 * * * * root /usr/sbin/logrotate /etc/logrotate.conf >/dev/null 2>&1
```

效果: `daily + maxsize 100M` 变成「最多每小时检查一次, 超 100M 即轮转」, 单文件稳定在 ~100-125M, 512MB 阈值只在
单小时增量 >400MB 时才会被触及 (那已是需要源头减量的异常)。

**B2. 规则去重** — nodehub 规则生成时检测 `/etc/logrotate.d/*` 是否已有其他规则匹配 `/var/log/nginx`
(apt nginx 自带): 有 → nodehub 规则只管 `/var/log/xray/*.log ~/nodeLogs`; 无 (源码编译 nginx / 2026-10-29 那类未装 logrotate 的节点) → 接管 nginx 日志。
消除 duplicate 报错 (退出码恢复 0), 同时保证每类日志都有且只有一条规则。

**B3. `EnsureLogrotate` 从 CleanLogs 内嵌提升为顶层幂等巡检** (与 A 同位置), 每轮比对 `logrotate.d/nodehub` + `cron.d` 内容, 不一致才写。
logrotate 二进制缺失时的 `apt-get install` 保持现状 (只在发现超限时才装, 避免在全部节点上无谓跑 apt)。
`proxyInstall.sh: DeployLogrotate` 同步补 cron.d + 去重逻辑 (两个脚本各自独立, 按现有 EnsureLogrotate/DeployLogrotate 双写惯例)。

**B4. 代理站点 access_log 减量 (需你决策, 见 §7-Q3)** — 日志大头是 nginx access.log (referer 带 padding 单行 ~2KB), 对代理节点无分析价值:
* 推荐: 面板渲染 `proxy.conf` 的 server 块加 `access_log off;` (一处生效, 覆盖全部节点含面板节点; 不在本仓库)。
* 备选: 节点侧 `/etc/nginx/conf.d/00-nodehub-log.conf` 写 http 级 `access_log off;` (标准 nginx.conf 的 http 级 `access_log` 在 `include conf.d/*.conf` **之前**, http 级后者覆盖前者, 未显式声明 access_log 的 server 块继承 off); `nginx -t` 通过才 `reload`, 失败回滚删除; 仅标准布局 (`/etc/nginx/conf.d` 存在且被 nginx.conf include), 1Panel/宝塔节点跳过。
* 若保留 access_log: 改精简格式 `log_format nodehub '$remote_addr [$time_local] "$request_method" $status $body_bytes_sent $request_time';` (~80B/行, 缩 96%)。

### C. 告警文案动态化 (必做, 小改)

`CleanLogs` 第 3 步按 `_lc_detail` 内容拼建议:

| 触发源 | 文案 |
| --- | --- |
| 仅 journald | `journald 越线: 正常应由 EnsureJournaldCap 写入 SystemMaxUse 自限 — 查 cat /etc/systemd/journald.conf.d/99-nodehub.conf; systemd-analyze cat-config systemd/journald.conf \| grep -i maxuse (是否被更高优先级 drop-in 覆盖); grep journald ~/nodeLogs \| tail -3` |
| 含文件 | `单文件超限: logrotate 已每小时按 maxsize 100M 轮转仍越线 = 单小时增量 >400MB, 需源头减量 (代理站点 access_log off / 精简, 见 proxy.conf)` |

`EnsureLogrotate` 的执行结果 (`已部署修复` / `部署失败`) 继续拼入文件分支。

### D. 文档 / 测试

* README `nodeAgent.sh` 行与 `proxyInstall.sh` 行补一句「日志策略自愈 (journald SystemMaxUse / logrotate 每小时 / 规则去重)」。
* 新增 `tests/test_node_agent_log_policy.bats` (沿用 stub + `agent.lib.sh` 套路, systemctl/journalctl/apt-get 全桩, 不碰 /etc):
  T1 drop-in 缺失 → 写入 + 重启一次 + vacuum 到 cap; T2 二次运行零动作 (幂等); T3 FileDescriptorStoreMax=0 → 不重启;
  T4 写入失败 → warn 一次, 持续失败静默, 恢复 info; T5 `LOG_CLEAN_JOURNAL_MB=0` → 完全跳过; T6 上限 ≥ 阈值时强制回落;
  T7 nodehub 规则在有/无 `/etc/logrotate.d/nginx` 时的路径集合; T8 cron.d 内容幂等; T9 CleanLogs 文案按触发源分流。

## 3. 生效时机与发布路径 (回答「什么时候解决」)

```
合并 main → prod.deploy (rsync 到面板 web 根)
   ├─ 新装 / 重装节点: proxyInstall 安装期 DeployLogrotate 直接带 journald drop-in + 每小时 logrotate
   └─ 存量节点 (无需任何人工操作):
        T+0~1h  各节点按自己的 cron 分钟 SelfUpdate 拉到新 nodeAgent.sh (下载发生在当轮末尾)
        T+1~2h  下一轮执行 EnsureJournaldCap: 写 drop-in → restart journald → vacuum 到 150M → ~/nodeLogs 记 info
        之后    journald 自限 ≤ ~170M (150M + 一个活动文件) < 200M 阈值 → 巡检 debug 静默, 不再推送
```

## 4. 风险评估

| 风险 | 评估 / 缓解 |
| --- | --- |
| restart journald 影响在跑服务 | man 明确 restart 安全 (fd store 保留 stdout 流); 运行时门禁 FileDescriptorStoreMax>0, 否则不重启。rsyslog 走 `/run/systemd/journal/syslog` 数据报, 重建瞬间最多丢几条 |
| 节点已有自己的 journald drop-in | 我们只多一个 `99-nodehub.conf`; 若对方文件名排序更靠后 (如 `zz-*.conf`) 且值 >200M → 巡检仍会告警, 新文案直接指向 `systemd-analyze cat-config` 排查 |
| 每小时 logrotate 的开销/副作用 | 单次毫秒级; `daily` 未到期且未超 maxsize 时不轮转; `rotate 7` + compress 下 xray access.log 最坏占盘 ~170M |
| access_log off (若采纳) | 仅影响访问记录, error_log 不变; 面板侧一行可控; 节点侧变体有 `nginx -t` 门禁 + reload (平滑) + 回滚 |
| 自愈本身反复失败刷屏 | 状态文件去重: 只在 ok→fail 迁移时 warn 一次 |

回滚: `rm /etc/systemd/journald.conf.d/99-nodehub.conf && systemctl restart systemd-journald`;
`rm /etc/cron.d/nodehub-logrotate`; 回退提交 (节点 ≤2h 自更新回旧版, 但旧版不会清理上述自愈产物, 需手动)。

## 5. 验证

* 单测: `bats tests/test_node_agent_log_policy.bats` + 既有 nodeAgent 套件回归。
* 灰度节点 (发布后 2h 内抽查 2-3 台, 含一台已告警节点):
  ```sh
  cat /etc/systemd/journald.conf.d/99-nodehub.conf
  systemd-analyze cat-config systemd/journald.conf | grep -i SystemMaxUse
  journalctl --disk-usage                                  # 期望 ≤ ~170M
  logrotate --debug /etc/logrotate.conf 2>&1 | grep -iE 'duplicate|nodehub'   # 期望无 duplicate
  grep -E 'journald|logrotate' ~/nodeLogs | tail -5
  ```
* 观测: 发布后 24h 内 TG 不应再出现「日志自动清理 — … journald」; 若出现即为真实异常, 按新文案排查。

## 6. 备选方案与否决理由

| 备选 | 问题 |
| --- | --- |
| 调高 `LOG_CLEAN_JOURNAL_MB` 到 ≥ journald 默认上限 | 治标: 小盘节点日志仍可吃到 10% 根盘, 与 2026-10-29 两次写满盘的教训相悖; 且 journald 默认值随盘大小变化, 无法对齐 |
| `Storage=volatile` (journal 只留内存) | 丢全部持久日志、吃内存、重启即失, 排障能力归零 |
| CleanLogs 降级为 info 不推送 | 掩盖问题而非解决; 阈值失效后无人知晓 |
| 只发一次性补丁 (RunPatches) | 补丁窗口过后新装/重装节点又回到缺省; 幂等巡检 + 安装器双写才持久 |

## 7. 待你确认的决策点

* **Q1** journald 上限默认 150M (= 阈值 200M × 3/4, 可用 `.env JOURNALD_MAX_USE_MB` 覆盖) — 可以吗?
* **Q2** 自动 `systemctl restart systemd-journald` (有 fd store 门禁) — 同意自动重启, 还是只落配置等下次开机 (期间告警不会停)?
* **Q3** 代理站点 nginx access_log: 关闭 (推荐, 面板模板一行) / 精简格式 / 暂不动? 若要节点侧也兜底 (B4 备选) 请说明。
* **Q4** logrotate 每小时执行 (cron.d) + B2 去重 + B3 提升为顶层幂等巡检 — 同批做, 还是只做 A+C?
* **Q5** 顺带: 本机 (面板机, Debian 12) journald 当前 161.8M 同样无上限, 是否一并手工落同一 drop-in?

## 8. 附: 排查「谁在刷 journal」(可选, 一次性)

```sh
journalctl --since "-1 day" -o short | awk '{print $5}' | sort | uniq -c | sort -rn | head -10
```
若大头是 sshd 爆破 (`Failed password`), 对症处置是禁用密码登录 / fail2ban, 而非继续放大日志配额。

## 9. 追记 (2026-12-14): 节点 1291 / 209.141.35.23 「文件越线」告警复盘 — 自愈两点失效

告警: 单文件超 512MB 兜底截断 access.log (711MB), 且文案声称「logrotate 规则/每小时调度缺失或
失效, 已自动部署修复」— 但次日复查该节点 access.log 轮转后 10 小时又刷回 540MB, 复查发现
所谓修复对 nginx 根本无效。

### 9.1 根因一: §2B2 的「去重让位」逻辑放行了缺斤短两的发行版规则

apt nginx 自带 `/etc/logrotate.d/nginx` 为 daily 且无 maxsize; 旧 `_LogrotatePaths()` 凡
发行版规则提及 `/var/log/nginx` 即让位 → nodehub 规则只兜 xray/nodeLogs。每小时 cron 虽在跑,
但 apt 规则无 maxsize、daily 间隔未到 → 日内完全不轮转 (轮转后 10h 刷回 540MB 再触兜底)。
「去重让位」的前提是对方规则等效, 实际却把 nginx 日志交回给了最弱的规则。

修复: 规则文件改名 `/etc/logrotate.d/00-nodehub` (include 按字母序加载, logrotate 对同一
pattern 先加载者生效) — nodehub 恒定全量接管 nginx/xray/nodeLogs, 发行版规则被 duplicate
跳过属预期 (postrotate 重载对 copytruncate 冗余); 旧文件 `nodehub` 残留每轮清理迁移。
真实 logrotate 3.21 实测: `00-nodehub` 先加载生效, `nginx` 报 duplicate 整文件 skipping,
解析继续, 00-nodehub 条目正常轮转 (maxsize 100M 单文件 200MB 实测即转)。

### 9.2 根因二: error.log 洪水源头上游 (Plan §7 Q3 的落地)

该节点 error.log 单日轮转掉 501MB, 源头是 `worker_connections 768` 被 XHTTP 代理并发打满,
每秒刷 `[alert] worker_connections are not enough`; 同时 access.log 单行 referer 带
`x_padding` (~2-4KB) — 轮转只是兜底, 不做源头减量必然反复越线。

修复: 新增 `EnsureNginxTuning()` (Main 自愈链第 3 步, 幂等, 恒 return 0):
* `/etc/nginx/conf.d/proxy.conf` 每个 server 块插 `access_log off;` (Q3 备选 B4 的节点侧兜底,
  面板模板日后内置 off 则自然跳过);
* `nginx.conf` worker_connections < 10240 (NGINX_WORKER_CONNECTIONS 可覆盖, 0=关) 时上调,
  主上下文补 worker_rlimit_nofile = 2× (防 EMFILE 形同虚设);
* 逐文件 .nodehub-bak 备份 → nginx -t 校验 → 失败整体回滚 + warn (state 去重一次) →
  成功 nginx -s reload 一次。
CleanLogs「文件越线」处置建议同步改为核对双自愈状态 (旧文案建议人工 access_log off, 已由自愈接管)。

### 9.3 测试

tests/test_node_agent_log_policy.bats: T7 重写 (00-nodehub 接管不让位 + 旧文件迁移), T9 文案
断言更新, 新增 T10-T14 (EnsureNginxTuning 首次修复 / 幂等 / nginx -t 失败回滚与告警去重 /
关闭开关与缺文件跳过 / worker_connections 已达标只补 access_log off)。15/15 绿。
