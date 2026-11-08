#!/usr/bin/env bats
# ============================================================
# test_manage_sh_remote.bats — manage.sh 远程优先拉取 manage.py 测试
#
# 覆盖 (方案: plans/unlock/manage-unlock-retest.md):
#   * 远程拉取成功 → 替换 ~/manage.py 并执行远程版
#   * 远程 404 → 回退本地 ~/manage.py (不破坏本地副本)
#   * 远程坏 Python (语法错误) → 三关校验拒绝, 回退本地
#   * MANAGE_LOCAL=1 → 不发起远程拉取
#   * 未配置 NODEHUB_URL → 静默走本地
#
# 手法: 本地 python3 http.server 充当资源站 (127.0.0.1 随机端口);
#   manage.sh 复制到独立目录 (隔离"同目录"兜底, 强制走 ~/manage.py 链)
# ============================================================

load 'test_helper'

MANAGE_SH_SRC="${PROJECT_ROOT}/manage.sh"

setup() {
    TEST_TMPDIR="$(mktemp -d)"
    export HOME="${TEST_TMPDIR}"
    SRV_DIR="${TEST_TMPDIR}/srv"
    BIN_DIR="${TEST_TMPDIR}/bin"
    mkdir -p "$SRV_DIR" "$BIN_DIR"
    # manage.sh 复制到无 manage.py 的目录 (兜底链第二候选即 ~/manage.py)
    cp "$MANAGE_SH_SRC" "${BIN_DIR}/manage.sh"

    # 本地 http 资源站 (exec 包装, 保证 teardown kill 到 python 本体)
    SRV_PORT=$(( 18100 + $$ % 400 ))
    cat > "${TEST_TMPDIR}/srv.sh" <<EOF
#!/bin/sh
cd "${SRV_DIR}" || exit 1
exec python3 -m http.server ${SRV_PORT} --bind 127.0.0.1
EOF
    chmod +x "${TEST_TMPDIR}/srv.sh"
    "${TEST_TMPDIR}/srv.sh" >/dev/null 2>&1 &
    SRV_PID=$!

    # 等资源站就绪 (最多 ~5s)
    local _i=0
    while [ "$_i" -lt 50 ]; do
        curl -fsS -o /dev/null "http://127.0.0.1:${SRV_PORT}/" 2>/dev/null && break
        sleep 0.1
        _i=$((_i + 1))
    done
    curl -fsS -o /dev/null "http://127.0.0.1:${SRV_PORT}/" 2>/dev/null \
        || skip "无法启动本地 http 资源站 (端口 ${SRV_PORT} 冲突?)"
}

teardown() {
    kill "${SRV_PID}" 2>/dev/null || true
    [ -d "${TEST_TMPDIR}" ] && rm -rf "${TEST_TMPDIR}"
}

# 生成打标的 manage.py 副本 (RUN_VERSION 前插标记, 供断言区分来源)
make_tagged_manage() {  # $1=标记 $2=输出路径
    sed "s/^RUN_VERSION = \"v/RUN_VERSION = \"$1-v/" "${PROJECT_ROOT}/manage.py" > "$2"
}

make_local_stub() {  # 最小可执行本地副本
    printf '#!/usr/bin/env python3\nprint("LOCAL_STUB_OK")\n' > "${HOME}/manage.py"
}

@test "manage.sh: 远程拉取成功 → 替换 ~/manage.py 并执行远程版" {
    make_tagged_manage remote "${SRV_DIR}/manage.py"
    make_tagged_manage local "${HOME}/manage.py"
    echo "NODEHUB_URL=http://127.0.0.1:${SRV_PORT}" > "${HOME}/.env"

    run sh "${BIN_DIR}/manage.sh" help
    [ "$status" -eq 0 ]
    # 拉取提示 + 本地副本已被远程版替换
    [[ "$output" == *"已拉取远程 manage.py"* ]]
    grep -q 'RUN_VERSION = "remote-v' "${HOME}/manage.py"
    # 实际执行的是远程版 (usage 头含 remote- 版本号)
    [[ "$output" == *"remote-v"* ]]
}

@test "manage.sh: 远程 404 → 回退本地 ~/manage.py (副本不破坏)" {
    make_local_stub
    echo "NODEHUB_URL=http://127.0.0.1:${SRV_PORT}" > "${HOME}/.env"

    run sh "${BIN_DIR}/manage.sh" help
    [ "$status" -eq 0 ]
    [[ "$output" == *"使用本地副本"* ]]
    [[ "$output" == *"LOCAL_STUB_OK"* ]]
    grep -q LOCAL_STUB_OK "${HOME}/manage.py"
}

@test "manage.sh: 远程坏 Python (语法错误) → 校验拒绝, 回退本地" {
    printf '#!/usr/bin/env python3\ndef broken(:\n' > "${SRV_DIR}/manage.py"
    make_local_stub
    echo "NODEHUB_URL=http://127.0.0.1:${SRV_PORT}" > "${HOME}/.env"

    run sh "${BIN_DIR}/manage.sh" status
    [ "$status" -eq 0 ]
    [[ "$output" == *"使用本地副本"* ]]
    [[ "$output" == *"LOCAL_STUB_OK"* ]]
    grep -q LOCAL_STUB_OK "${HOME}/manage.py"
}

@test "manage.sh: MANAGE_LOCAL=1 → 跳过远程拉取, 直接本地" {
    # 资源站放着"合法但不同"的远程版 — 若误拉取会被执行并替换本地
    printf '#!/usr/bin/env python3\nprint("REMOTE_SHOULD_NOT_RUN")\n' > "${SRV_DIR}/manage.py"
    make_local_stub
    echo "NODEHUB_URL=http://127.0.0.1:${SRV_PORT}" > "${HOME}/.env"

    MANAGE_LOCAL=1 run sh "${BIN_DIR}/manage.sh" status
    [ "$status" -eq 0 ]
    [[ "$output" == *"LOCAL_STUB_OK"* ]]
    [[ "$output" != *"REMOTE_SHOULD_NOT_RUN"* ]]
    [[ "$output" != *"已拉取远程"* ]]
    grep -q LOCAL_STUB_OK "${HOME}/manage.py"
}

@test "manage.sh: 未配置 NODEHUB_URL → 静默走本地" {
    make_local_stub

    run sh "${BIN_DIR}/manage.sh" status
    [ "$status" -eq 0 ]
    [[ "$output" == *"LOCAL_STUB_OK"* ]]
    [[ "$output" != *"拉取"* ]]
}
