#!/usr/bin/env bats
#
# Step isolation in ai_clients/claude/main.sh (dotfiles-linux-dev#1267): one
# failing step or MCP server must not stop the ones after it; the run reports
# the failures and exits non-zero. Everything runs against a temp HOME with
# stubs -- never the real ~/.claude.

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    TMP="$(mktemp -d)"
    mkdir -p "$TMP/home" "$TMP/bin"
    export TMP REPO_ROOT
}

teardown() {
    rm -rf "$TMP"
}

# Source main.sh (registry only), replace every step with a recorder, make the
# steps named in FAIL_STEPS fail, then run the given main.sh arguments.
run_main() {
    run env HOME="$TMP/home" CLAUDE_CONFIG_DIR="$TMP/home/.claude" \
        LOG_FILE="$TMP/log" FAIL_STEPS="${FAIL_STEPS:-}" bash -c '
        source "$REPO_ROOT/ai_clients/claude/main.sh"
        ai_clients_upstream_guard() { :; }
        check_prerequisites() { :; }
        dispatch_step() {
            echo "ran:$1" >> "$TMP/ran"
            case " $FAIL_STEPS " in
                *" $1 "*) false; echo "after-failure:$1" >> "$TMP/ran" ;;
            esac
        }
        main "$@"
    ' _ "$@"
}

@test "all: a failing step does not stop later ones, exit is non-zero" {
    FAIL_STEPS="plugins" run_main all
    [ "$status" -ne 0 ]
    grep -qx "ran:plugins" "$TMP/ran"
    grep -qx "ran:mcp_servers" "$TMP/ran"
    grep -qx "ran:lsp_servers" "$TMP/ran"
    [[ "$output" == *"STEP FAILURES"* ]]
    [[ "$output" == *"- plugins"* ]]
}

@test "a step keeps its own set -e behaviour" {
    FAIL_STEPS="settings" run_main all
    run grep -q "after-failure" "$TMP/ran"
    [ "$status" -ne 0 ]
}

@test "explicit step list: failure does not stop later steps" {
    FAIL_STEPS="settings" run_main settings rules
    [ "$status" -ne 0 ]
    grep -qx "ran:rules" "$TMP/ran"
}

@test "all steps pass: exit 0 and DONE printed" {
    run_main all
    [ "$status" -eq 0 ]
    [[ "$output" == *"DONE"* ]]
    [[ "$output" != *"STEP FAILURES"* ]]
}

@test "mcp_servers: failing server skips nothing else" {
    FIX="$TMP/fix"
    mkdir -p "$FIX/ai_clients/claude/lib"
    cp "$REPO_ROOT/ai_clients/claude/lib/mcp_servers.sh" "$FIX/ai_clients/claude/lib/"
    printf 'X=1\n' > "$FIX/.env"
    run env HOME="$TMP/home" LOG_FILE="$TMP/log" FIX="$FIX" bash -c '
        source "$REPO_ROOT/ai_clients/lib/utils.sh"
        SCRIPT_DIR="$FIX/ai_clients/claude"
        source "$FIX/ai_clients/claude/lib/mcp_servers.sh"
        for fn in _install_context7 _install_tavily _install_playwright_mcp \
                  _install_chrome_devtools_mcp _install_linear _install_notion \
                  _install_axiom; do
            eval "$fn() { echo ran:$fn >> \"$TMP/mcp\"; }"
        done
        _install_notesnook() { echo ran:notesnook >> "$TMP/mcp"; false; echo after >> "$TMP/mcp"; }
        install_mcp_servers
    '
    [[ "$output" == *"MCP server(s) failed: notesnook"* ]]
    [ "$status" -ne 0 ]
    grep -qx "ran:_install_axiom" "$TMP/mcp"
    grep -qx "ran:_install_linear" "$TMP/mcp"
    run grep -qx "after" "$TMP/mcp"
    [ "$status" -ne 0 ]
}

@test "notesnook build: npm output goes to LOG_FILE, not the terminal" {
    cat > "$TMP/bin/npm" <<'STUB'
#!/bin/bash
echo "npm-noise: $*"
STUB
    chmod +x "$TMP/bin/npm"
    mkdir "$TMP/nn"
    run env HOME="$TMP/home" LOG_FILE="$TMP/log" PATH="$TMP/bin:$PATH" bash -c '
        source "$REPO_ROOT/ai_clients/lib/utils.sh"
        source "$REPO_ROOT/ai_clients/claude/lib/mcp_servers.sh"
        _build_notesnook "$TMP/nn"
    '
    [ "$status" -eq 0 ]
    [[ "$output" != *"npm-noise"* ]]
    grep -q "npm-noise: pkg set dependencies.better-sqlite3=^13.2.0" "$TMP/log"
    grep -q "npm-noise: install" "$TMP/log"
}
