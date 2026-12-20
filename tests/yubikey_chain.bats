#!/usr/bin/env bats
#
# Issue #1316: inside `make run` the yubikey target must not offer to run
# ubuntu_workspace (the chain runs it later); standalone keeps the question.
# Only offer_workspace_reorg is exercised — the real installer never runs.

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    WORK_DIR="$(mktemp -d)"
    COPY="$REPO_ROOT/drivers/.yubikey_under_test_$$.sh"
    sed '$d' "$REPO_ROOT/drivers/yubikey.sh" > "$COPY"
}

teardown() {
    rm -f "$COPY"
    rm -rf "$WORK_DIR"
}

reorg() {
    bash -c 'source "$1"; run_or_echo() { echo "RAN $*"; }; offer_workspace_reorg < /dev/null' _ "$COPY"
}

@test "inside the run chain the workspace reorg is not offered or run" {
    RUN_CHAIN_ACTIVE=1 run reorg
    [ "$status" -eq 0 ]
    [[ "$output" == *"runs later in the chain"* ]]
    [[ "$output" != *"RAN"* ]]
}

@test "standalone keeps its own path (non-interactive: skipped with guidance)" {
    run env -u RUN_CHAIN_ACTIVE bash -c "$(declare -f reorg); COPY='$COPY'; reorg"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Non-interactive"* ]]
}
