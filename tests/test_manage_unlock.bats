#!/usr/bin/env bats
# ============================================================
# test_manage_unlock.bats — manage.py unlock 子命令 (重测闭环编排) 测试
#
# 覆盖 (方案: plans/unlock/manage-unlock-retest.md):
#   * 全绿剧本 (检测+上报 success+配置无变化) → rc 0
#   * 配置更新剧本 (变化+落盘+xray 重启) → rc 0
#   * 上报失败 (curl 错误) → rc 1
#   * 防重入锁命中 → rc 1
#   * 脚本 [error] 行 → rc 1
#   * 脚本缺失且无 NODEHUB_URL → rc 1
#   * 缓存清理: 6 个 /tmp 结果文件先删后测
#
# 手法: stub unlockCheck.sh ($HOME/unlockCheck.sh) 按 STUB_SCENE 环境变量
#   向 stderr 打印与真实脚本一致的里程碑 log 行 (manage.py 逐行解析);
#   真实 unlockCheck.sh 检测/上报/刷新逻辑由其自身闭环保证, 不在此重测
# ============================================================

load 'test_helper'

MANAGE_PY="${PROJECT_ROOT}/manage.py"

UNLOCK_TMP_FILES=(
    /tmp/media_unlock.txt /tmp/media_unlock_clean.txt
    /tmp/media_check.txt /tmp/media_check_clean.txt
    /tmp/check_google_scholar_unlock.json
    /tmp/notebooklm_check_result.json
)

setup() {
    TEST_TMPDIR="$(mktemp -d)"
    export HOME="${TEST_TMPDIR}"
    # 隔离 /tmp 残留 (顺序执行下上一剧本的产物不泄漏到下一剧本)
    rm -f "${UNLOCK_TMP_FILES[@]}" /tmp/unlockCheck.sh /tmp/unlockCheck.out
}

teardown() {
    [ -d "${TEST_TMPDIR}" ] && rm -rf "${TEST_TMPDIR}"
    rm -f "${UNLOCK_TMP_FILES[@]}" /tmp/unlockCheck.out
}

# 生成 stub unlockCheck.sh: 按 STUB_SCENE 打印里程碑日志 (与真实脚本
# unlockCheck.sh log 输出的关键行逐字对齐, 供 manage.py 里程碑解析)
make_stub_unlock() {
    cat > "${HOME}/unlockCheck.sh" <<'STUB'
#!/bin/sh
# manage.py unlock 测试桩 — 场景经 STUB_SCENE 传入
echo "2026-01-01 00:00:00 [info] ℹ️ unlockCheck.sh v0.0.0-stub 启动 — 场景: ${STUB_SCENE:-green}" >&2
case "${STUB_SCENE:-green}" in
    green)
        echo "2026-01-01 00:00:00 [info] ℹ️ 检测脚本执行完成" >&2
        echo "2026-01-01 00:00:00 [info] ℹ️ 上报结果: {\"status\":\"success\",\"updated\":[\"netflix\"]}" >&2
        echo "2026-01-01 00:00:00 [info] ℹ️ Xray 配置无变化, 跳过重启" >&2
        echo "2026-01-01 00:00:00 [info] 📝 ===== unlockCheck.sh 完成 =====" >&2
        ;;
    green_update)
        echo "2026-01-01 00:00:00 [info] ℹ️ 检测脚本执行完成" >&2
        echo "2026-01-01 00:00:00 [info] ℹ️ 上报结果: {\"status\":\"success\",\"updated\":[\"netflix\"]}" >&2
        echo "2026-01-01 00:00:00 [info] ℹ️ 检测到 Xray 配置变化 (100 → 200 字符), 准备更新" >&2
        echo "2026-01-01 00:00:00 [info] ℹ️ 新配置已落盘: /root/config.json + /usr/local/etc/xray/config.json" >&2
        echo "2026-01-01 00:00:00 [info] ℹ️ ✅ xray 已重启并加载含解锁路由的新配置 (等待 3s, active)" >&2
        echo "2026-01-01 00:00:00 [info] 📝 ===== unlockCheck.sh 完成 =====" >&2
        ;;
    report_fail)
        echo "2026-01-01 00:00:00 [info] ℹ️ 检测脚本执行完成" >&2
        echo "2026-01-01 00:00:00 [info] ℹ️ 上报结果: curl: (28) Connection timed out" >&2
        echo "2026-01-01 00:00:00 [info] 📝 ===== unlockCheck.sh 完成 =====" >&2
        ;;
    locked)
        echo "2026-01-01 00:00:00 [warn] ⚠️ 已有 unlockCheck 进程运行中 (PID=123)，退出" >&2
        exit 0
        ;;
    error_line)
        echo "2026-01-01 00:00:00 [info] ℹ️ 检测脚本执行完成" >&2
        echo "2026-01-01 00:00:00 [info] ℹ️ 上报结果: {\"status\":\"success\",\"updated\":[\"netflix\"]}" >&2
        echo "2026-01-01 00:00:00 [error] ❌ 新配置 xray -test 校验失败, 放弃更新 (保留现有配置)" >&2
        echo "2026-01-01 00:00:00 [info] 📝 ===== unlockCheck.sh 完成 =====" >&2
        ;;
    crash)
        echo "2026-01-01 00:00:00 [error] ❌ 加载 ~/.env 失败" >&2
        exit 1
        ;;
esac
# 模拟检测结果落盘 (RunUnlockCheck 的重定向产物)
echo "RAW NETFLIX RESULT (fresh)" > /tmp/media_unlock.txt
echo "RAW TIKTOK RESULT (fresh)" > /tmp/media_check.txt
exit 0
STUB
    chmod +x "${HOME}/unlockCheck.sh"
}

# 预置 6 个陈旧缓存文件 (断言将被删除)
seed_cache_files() {
    local f
    for f in "${UNLOCK_TMP_FILES[@]}"; do
        echo "stale" > "$f"
    done
}

@test "unlock: 全绿剧本 (检测+上报success+配置无变化) → rc 0 + 缓存已清" {
    make_stub_unlock
    seed_cache_files
    STUB_SCENE=green run python3 "$MANAGE_PY" unlock

    [ "$status" -eq 0 ]
    # 闭环汇总四项
    [[ "$output" == *"检测: 4 组检测脚本执行完成"* ]]
    [[ "$output" == *"上报: 面板响应"* ]]
    [[ "$output" == *"配置: 已拉取, 与当前一致"* ]]
    [[ "$output" == *"闭环完成"* ]]
    # 缓存确被删除 (_clean 副本与 json 结果 stub 未重建)
    [ ! -f /tmp/media_unlock_clean.txt ]
    [ ! -f /tmp/media_check_clean.txt ]
    [ ! -f /tmp/check_google_scholar_unlock.json ]
    [ ! -f /tmp/notebooklm_check_result.json ]
    # 原始结果文件为 stub 重写的 fresh 内容 (证明先清后测)
    grep -q "RAW NETFLIX RESULT (fresh)" /tmp/media_unlock.txt
    # 原始结果同时回显
    [[ "$output" == *"RAW NETFLIX RESULT (fresh)"* ]]
}

@test "unlock: 配置更新剧本 (变化+落盘+xray重启) → rc 0" {
    make_stub_unlock
    STUB_SCENE=green_update run python3 "$MANAGE_PY" unlock

    [ "$status" -eq 0 ]
    [[ "$output" == *"配置: 检测到变化, 新 config.json 已落盘"* ]]
    [[ "$output" == *"闭环完成"* ]]
}

@test "unlock: 上报失败 (curl 错误) → rc 1" {
    make_stub_unlock
    STUB_SCENE=report_fail run python3 "$MANAGE_PY" unlock

    [ "$status" -eq 1 ]
    [[ "$output" == *"面板未返回 success"* ]]
    [[ "$output" == *"curl: (28)"* ]]
}

@test "unlock: 防重入锁命中 → rc 1" {
    make_stub_unlock
    STUB_SCENE=locked run python3 "$MANAGE_PY" unlock

    [ "$status" -eq 1 ]
    [[ "$output" == *"已有 unlockCheck 实例运行中"* ]]
}

@test "unlock: 脚本 [error] 行 → rc 1 并列出错误" {
    make_stub_unlock
    STUB_SCENE=error_line run python3 "$MANAGE_PY" unlock

    [ "$status" -eq 1 ]
    [[ "$output" == *"脚本错误"* ]]
    [[ "$output" == *"xray -test 校验失败"* ]]
}

@test "unlock: 脚本异常退出 (rc!=0) → rc 1" {
    make_stub_unlock
    STUB_SCENE=crash run python3 "$MANAGE_PY" unlock

    [ "$status" -eq 1 ]
    [[ "$output" == *"unlockCheck.sh 退出码 1"* ]]
}

@test "unlock: 脚本缺失且无 NODEHUB_URL → rc 1" {
    rm -f /tmp/unlockCheck.sh   # 确保本地两处定位均未命中
    run python3 "$MANAGE_PY" unlock

    [ "$status" -eq 1 ]
    [[ "$output" == *"未找到 unlockCheck.sh 且 NODEHUB_URL 为空"* ]]
}
