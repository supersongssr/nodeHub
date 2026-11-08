# 方案: manage.py unlock 全自动重测闭环 + manage.sh 远程化执行

> 状态: **已实施** (待节点环境验收)
> 创建: 2026-11-08 · 实施: 2026-11-08
> 涉及: `manage.py` · `manage.sh` · `proxyInstall.sh`(仅注释) · `tests/`
> 关联: [`plans/unlock/unlock-不阻塞.md`](unlock-不阻塞.md) (unlockCheck.sh 独立脚本与解锁闭环的由来)

---

## 1. 需求与现状差距

| # | 需求 | 现状 | 差距 |
|---|---|---|---|
| 1 | 删 `/tmp/media_unlock` 等结果文件后重测 | ✅ `manage.py unlock` 已清 6 个结果缓存文件再跑 | 无 |
| 2 | 重测结果上报面板 → 拿回新 config.json → 重启 xray | ✅ 逻辑**已完整存在**于 `unlockCheck.sh`: `SubmitUnlockCheck`(POST `/api/node/unlock_check`) + `RefreshXrayConfig`(POST `/api/node/config` → JSON 校验 → xray -test 预检 → 备份 → 双写落盘 → restart → 健康验证 → 失败回滚 + TG 告警) | `manage.py` 层"发射后不管": 后台启动 + 交互询问"是否等待", 不呈现上报/配置刷新/xray 重启结果, 退出码恒 0, 无法自动化判定成败 |
| 3 | 自动化执行; `manage.sh` 调用**远程** `manage.py` 运行 | `manage.sh` 只定位本地 manage.py (同目录 > `~/manage.py` > `/tmp/manage.py`); manage.py 更新需重装节点或手动操作 | 全新: manage.sh 远程优先自更新机制 |

**关键结论 (设计原则): 不在 manage.py 里用 Python 重写上报/拉配置/重启逻辑。**
`unlockCheck.sh` 的 `RefreshXrayConfig` 是带全套容错的成熟实现 (备份→预检→双写→健康验证→
回滚→XrayDownNotify TG 告警→安装器握手等待)。manage.py 只做 **编排 + 结果核验 + 呈现**,
职责单一, 不重复造轮子 (与仓库 owner 一贯裁定口径一致)。

## 2. 目标链路

```
sh ~/manage.sh unlock                     (或 python3 ~/manage.py unlock)
  │
  ├─ manage.sh (改): 远程优先
  │    ① MANAGE_LOCAL=1 → 跳过远程 (离线/调试逃生门)
  │    ② 读 NODEHUB_URL (~/.env + ~/node.env, 自动补 https://)
  │    ③ 下载 ${NODEHUB_URL}/manage.py → 校验 → 替换 ~/manage.py
  │       拉取/校验失败 → warn 一行 → 本地 ~/manage.py 兜底 (现状链路不变)
  │    ④ exec python3 ~/manage.py "$@"  (退出码/TTY 透传, 不变)
  │
  └─ manage.py unlock (重构, 非交互全自动):
       ① 定位/下载 unlockCheck.sh          (不变)
       ② 清 6 个 /tmp 结果缓存            (不变: media_unlock(.clean).txt,
       │                                   media_check(.clean).txt,
       │                                   check_google_scholar_unlock.json,
       │                                   notebooklm_check_result.json)
       ③ 前台运行 sh unlockCheck.sh — 实时回显 + 落 /tmp/unlockCheck.out
          │  (去掉"是否等待"交互询问)
          └─ unlockCheck.sh 内部闭环 (零改动):
               RunUnlockCheck → ParseUnlockInfo
               → POST /api/node/unlock_check        ← 上报面板
               → RefreshXrayConfig                   ← 拉回新 config.json
                 (无变化→跳过重启 | 有变化→校验→落盘→restart xray→健康验证)
       ④ 解析输出里程碑 + 主动核验 xray is-active → 四项汇总:
            检测 ✓/✗ · 上报 ✓(面板响应)/✗ · 配置 无变化|已更新|✗ · xray active/✗
       ⑤ 展示 media_unlock.txt / media_check.txt 原始结果 (不变)
       ⑥ 退出码: 全链路绿 = 0, 任一环节红 = 1 (cron/批量可判)
```

## 3. 改动一: `manage.py` — `action_unlock_check` 重构

### 3.1 行为对比

| 项 | 现在 | 改为 |
|---|---|---|
| unlockCheck.sh 运行方式 | 后台 `start_new_session` 启动即返回 | 前台子进程等待退出 (Ctrl+C 可中断: 去掉 `start_new_session`, KeyboardInterrupt 捕获后提示"已中断") |
| 交互询问 | "是否等待检测完成并查看结果? [Y/n]" | **移除**, 菜单/CLI 行为统一, 全自动 |
| 输出可见性 | 事后 `tail -20` 日志 | 运行中实时回显 log 行 (tee: 回显 + 落 `/tmp/unlockCheck.out`) |
| 上报/配置/xray 结果 | 不可见 | 里程碑解析 + 汇总呈现 (见 3.2) |
| 退出码 | 恒 0 | 闭环判定 (见 3.3) |

### 3.2 里程碑解析 (从捕获输出逐行匹配)

| 输出行包含 | 汇总项 | 判定 |
|---|---|---|
| `已有 unlockCheck 进程运行中` | 防重入 | 提示"已有实例运行 (安装器/上轮未结束), 稍后重试" → **rc 1** |
| `检测脚本执行完成` | 检测 | 到达 = ✓; 未到达 = ✗ |
| `上报结果: ` (最后一处) | 上报 | 展示面板原始响应; 响应含 `"status":"success"` = ✓; 含 `error`/`curl:` = ✗; 其它 = ✗ (保守判失败, 同时展示原文供人工判) |
| `Xray 配置无变化, 跳过重启` | 配置 | ✓ (已拉取, 与当前一致, 幂等无需重启) |
| `检测到 Xray 配置变化` + `新配置已落盘` | 配置 | ✓ (已更新) |
| `xray 已重启并加载含解锁路由的新配置` | xray | ✓ |
| `[error]` / `xray 异常告警:` 行 | 错误 | 收集列出 → ✗ |
| `===== unlockCheck.sh 完成 =====` | 总体 | 到达 |
| (脚本退出后) `systemctl is-active xray` | xray 主动核验 | active = ✓ (兜底: log 解析遗漏也能抓住非 active) |

注: `xray 未安装` / `xray.service 未安装` 分支按 info 呈现 (独立运行场景), 不判失败;
上报成功判定依赖面板响应格式 `{"status":"success",...}` (SPanel/NPanel 现行一致, 见
unlock-不阻塞.md §8 API 契约)。

### 3.3 退出码语义

```
0 = 检测完成 + 上报 success + (配置无变化 | 配置已更新且 xray active)
1 = 任一: unlockCheck.sh 下载失败 / 已有实例运行 / 检测未完成 /
    上报失败 / 配置刷新 [error] / xray 非 active
```

### 3.4 代码骨架

```python
def action_unlock_check(args):
    title("🔓 流媒体解锁检测 (重测 → 上报 → 配置刷新)")
    script = _locate_or_download_unlock_script()   # 现定位/下载逻辑抽出为函数
    if not script:
        return 1
    _clear_result_cache()                          # 现 6 文件清理, 原样保留
    try:
        rc, milestones = _run_unlock_script(script) # 前台 + tee 回显 + 里程碑收集
    except KeyboardInterrupt:
        warn("已中断 (缓存已清, 下次运行将重新探测)")
        return 1
    _show_raw_results()                             # media_unlock.txt / media_check.txt (现逻辑)
    _show_summary(milestones)                       # 四项汇总 + 错误列表 + xray 核验
    return rc
```

菜单入口 1 与 CLI `unlock` 走同一实现 (交互差异消失); `usage()`/菜单文案同步更新。

## 4. 改动二: `manage.sh` — 远程优先拉取最新 manage.py

### 4.1 流程 (重写, ~70 行 POSIX sh)

```
sh manage.sh <args>
  ① MANAGE_LOCAL=1 → 直接走 ④ (跳过网络, 离线/调试逃生门)
  ② 读 NODEHUB_URL: [ -f ~/.env ] && . ~/.env; . ~/node.env
     (同 unlockCheck.sh LoadEnv 口径; 无 scheme 自动补 https://)
     未配置 → warn, 走 ④
  ③ 下载 ${NODEHUB_URL}/manage.py → /tmp/manage.py.fetch.$$
       wget --timeout=15 --tries=1   (短超时, 不阻塞运维)
       校验三关: 非空 + head -c2 == "#!" + python3 -m py_compile 通过
       通过 → chmod 755 → mv → ~/manage.py (保持本地兜底副本新鲜)
            → 打印 "已拉取远程 manage.py (RUN_VERSION 见菜单)" → exec
       失败 → warn 一行 ("远程拉取失败, 使用本地副本") → 走 ④
  ④ 本地定位 (现逻辑保留): 同目录 > ~/manage.py > /tmp/manage.py
     (校验非空 + #! 开头; 顺序不变 — 节点上 manage.sh 就在 ~, 与远程目标同一文件)
  ⑤ exec python3 <manage.py> "$@"    (退出码/TTY 交互透传, 不变)
```

### 4.2 设计要点

- **每次调用都拉远程** (无版本缓存): manage.sh 是手动运维入口, 调用频率低,
  换来的是"改资源站文件即全量生效, 无需登节点" — 这正是需求 3 的核心收益。
- **本地副本兜底**: NODEHUB_URL 不可达/远程文件损坏 (py_compile 拦截) 时,
  自动回退 `~/manage.py`, 运维能力不因资源站故障而失效。
- **逃生门**: `MANAGE_LOCAL=1 sh manage.sh ...` 强制本地 (离线排障/开发调试)。
- **开发场景**: 仓库内 `./manage.sh` 会命中"同目录"本地文件, 开发者直接
  `python3 manage.py` 测试; 远程优先仅影响节点部署形态。
- **校验与 FetchValidated 同口径** (非空 + #!), 追加 py_compile — manage.py 是
  将被 root 执行的 Python, 语法校验是最廉价的坏文件拦截。

### 4.3 `manage.py update` 子命令同步扩展

- 更新列表 `nodeAgent.sh / nodeMonitor.sh / unlockCheck.sh` **追加 `manage.py`、`manage.sh`**
  (经资源站自更新; manage.py 下载到临时文件 + `os.replace` 原子替换 — Python 已加载
  旧文件到内存, 替换自身安全, 提示"下次运行生效")。
- 直接 `python3 ~/manage.py` 的用户由此获得更新; 经 `sh manage.sh` 的用户每次已是最新。

### 4.4 proxyInstall.sh (仅注释)

Step 4.6 部署逻辑**不变** (仍 FetchValidated 部署 manage.sh + manage.py 到 ~/),
仅注释补充: "manage.sh 每次运行自动从 NODEHUB_URL 拉取最新 manage.py, 远程失败回退本地副本"。

## 5. 自动化执行形态

| 场景 | 命令 | 说明 |
|---|---|---|
| 一键全闭环 | `sh ~/manage.sh unlock` | 最新代码 → 清缓存 → 重测 → 上报 → 拉配置 → 重启 → 汇总; rc 0/1 |
| 批量节点 | `for h in n1 n2; do ssh root@$h sh manage.sh unlock; done` | rc 透传, 可判每个节点成败 |
| 定时 (可选, **不默认部署**) | `0 5 * * 1 root sh /root/manage.sh unlock >> /root/nodeLogs 2>&1` | proxyInstall 注释已裁定"无需每日巡检, /tmp 缓存重启自清"; cron 仅作为管理员可选项写入文档, 不由安装器部署 |

## 6. 风险与对策

| 风险 | 影响 | 对策 |
|---|---|---|
| 远程 manage.py 语法损坏 | 节点运维命令失效 | py_compile 拦截 + 本地副本兜底; 修复 = 改资源站文件, 无需登节点 |
| 远程 manage.py 运行时 bug | 对应子命令异常 | 同上回滚路径; py_compile 无法拦运行时 bug — 靠资源站发布纪律 (RUN_VERSION 可见, 菜单头显示版本) |
| NODEHUB_URL 不可达 | manage.sh 启动慢 ≤15s | `--timeout=15 --tries=1` + 失败即本地; `MANAGE_LOCAL=1` |
| unlockCheck 防重入锁命中 (安装器并发/上轮未完) | 本次重测未执行 | 识别日志提示 + rc 1; RefreshXrayConfig 已有安装器 marker 握手等待 |
| xray 重启秒级断连 | 用户瞬断 | 与现状一致: 配置无变化时幂等跳过重启 (unlockCheck.sh 既有行为) |
| /tmp 固定路径威胁模型 | 理论劫持 | 沿用 owner 2026-09-30 won't fix 裁定口径 (unlockCheck.sh 头注释), 本方案不新增暴露面 (fetch 临时文件同类) |
| 面板响应格式变化 → 上报误判失败 | rc 误报 | 汇总行同时展示面板原始响应, 人工一眼可判; 判定失败不影响节点侧已落盘的检测/配置 |
| 移除"不等待"选项 | 菜单用户被迫等待 1-3 分钟 | 实时回显进度, 等待即观察; Ctrl+C 可中断 (缓存已清, 重跑继续) |

## 7. 测试与验收

### 7.1 新增 bats 测试 (复用 `tests/test_helper.bash` 体系)

| 文件 | 覆盖 |
|---|---|
| `tests/test_manage_unlock.bats` | stub `unlockCheck.sh` (写标记行即模拟检测/上报/配置刷新/防重入各剧本) + 临时 HOME 假 .env → 断言: rc 0 全绿剧本 / rc 1 (上报失败、已有实例、error 行) / 6 个缓存文件确被删除 / 非交互无 prompt 阻塞 |
| `tests/test_manage_sh_remote.bats` | 本地 `python3 -m http.server` 充当资源站 → 断言: 远程优先替换 `~/manage.py` / 远程 404 回退本地 / 坏 Python 文件被 py_compile 拦截回退 / `MANAGE_LOCAL=1` 不发起请求 |

### 7.2 手工验收清单

1. 节点 `sh ~/manage.sh unlock` → 四项汇总全绿, rc 0, xray active;
2. 资源站 manage.py 改一版 (RUN_VERSION+1) → 再跑 → 菜单头显示新版本 (远程生效);
3. 断 NODEHUB_URL (改 hosts) → `sh manage.sh status` 仍可用 (本地兜底, warn 一行);
4. `manage.py update` → 5 个脚本 (含 manage.py/manage.sh) 更新成功;
5. 安装器运行中并发触发 unlock → 提示"已有实例运行" rc 1, 不误报其它错误。

## 8. 实施清单

| # | 文件 | 改动 | 规模 |
|---|---|---|---|
| 1 | `manage.py` | `action_unlock_check` 重构 (前台编排/里程碑解析/汇总/退出码); `update` 追加 manage.py+manage.sh 自更新; usage/菜单文案 | ~150 行增改 |
| 2 | `manage.sh` | 重写为远程优先 + 兜底链 + `MANAGE_LOCAL` | ~70 行 |
| 3 | `proxyInstall.sh` | Step 4.6 注释补充 (逻辑不变) | ~5 行 |
| 4 | `tests/test_manage_unlock.bats` | 新增 | ~90 行 |
| 5 | `tests/test_manage_sh_remote.bats` | 新增 | ~70 行 |

## 9. 开放问题 (请审核时裁定)

1. **上报成功判定** 以 `"status":"success"` 子串为准 (SPanel/NPanel 现行一致) — 若面板
   还有其它成功响应形态, 请指出; 也可放宽为"无 error/curl 字样即算成功"。
2. **菜单"不等待"选项移除** — 统一为等待+实时回显; 若仍想保留后台模式, 可加
   `unlock --bg` 子命令参数 (默认前台)。
3. **manage.sh 每次运行都拉远程** (无 mtime/版本缓存) — 手动运维频率下可接受;
   如后续接入高频调用 (如面板批量触发), 再加缓存判断。
