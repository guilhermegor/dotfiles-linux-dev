#!/usr/bin/env bats
#
# The npm-based AI CLI steps use whichever Node is active, not only asdf's (#1265).
#
# Strategy: throwaway $HOME and a PATH holding only stubs plus the system coreutils. Every stub
# logs its call to $CALLS. Libs are sourced in install_coding.sh's glob order (ai_clients.sh
# before languages.sh), so this also covers ensure_node_for resolving at call time.

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    TMP="$(mktemp -d)"
    export HOME="$TMP/home" LOG_FILE="$TMP/log" CALLS="$TMP/calls"
    unset NVM_DIR ASDF_DATA_DIR DRY_RUN
    mkdir -p "$HOME" "$TMP/bin"
    touch "$CALLS"
    export PATH="$TMP/bin:/usr/bin:/bin"

    source "$REPO_ROOT/lib/common.sh"
    source "$REPO_ROOT/distro_config/install_coding_lib/ai_clients.sh"
    source "$REPO_ROOT/distro_config/install_coding_lib/languages.sh"

    # Host copies of these tools must not decide a test: only stubs in $TMP count.
    command_exists() {
        case "$1" in
        asdf|node|npm|claude|copilot) [[ "$(command -v "$1")" == "$TMP"/* ]] ;;
        *) command -v "$1" &> /dev/null ;;
        esac
    }
}

teardown() {
    rm -rf "$TMP"
}

# stub_bin NAME [DIR] — an executable that only logs its call.
stub_bin() {
    local dir="${2:-$TMP/bin}"
    mkdir -p "$dir"
    printf '#!/bin/bash\necho "%s $*" >> "$CALLS"\n' "$1" > "$dir/$1"
    chmod +x "$dir/$1"
}

# assert_npm_install_only STEP PACKAGE — STEP installs PACKAGE and never looks for another Node.
assert_npm_install_only() {
    stub_bin claude
    stub_bin copilot
    run "$1"
    [ "$status" -eq 0 ]
    [[ "$output" != *"Node.js is not installed"* ]]
    grep -qxF "npm install -g $2" "$CALLS"
    run grep -c "^asdf" "$CALLS"
    [ "$output" = "0" ]
}

# assert_fails_without_node STEP — no Node and no asdf: STEP fails before any npm install.
assert_fails_without_node() {
    stub_bin npm
    run "$1"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Node.js is not installed"* ]]
    [ ! -s "$CALLS" ]
}

@test "Claude Code uses the node on PATH when asdf is missing" {
    stub_bin node
    stub_bin npm
    assert_npm_install_only install_claude_code "@anthropic-ai/claude-code"
}

@test "Copilot CLI uses the node on PATH when asdf is missing" {
    stub_bin node
    stub_bin npm
    assert_npm_install_only install_github_copilot_cli "@github/copilot"
}

@test "an asdf with no Node is left alone when another node is active" {
    stub_bin node
    stub_bin npm
    stub_bin asdf
    assert_npm_install_only install_claude_code "@anthropic-ai/claude-code"
}

@test "a node only nvm provides is loaded instead of installing another" {
    stub_bin node "$TMP/nvm-bin"
    stub_bin npm "$TMP/nvm-bin"
    mkdir -p "$HOME/.nvm"
    echo "PATH=\"$TMP/nvm-bin:\$PATH\"" > "$HOME/.nvm/nvm.sh"
    assert_npm_install_only install_github_copilot_cli "@github/copilot"
}

@test "Claude Code fails when node is missing and cannot be installed" {
    assert_fails_without_node install_claude_code
}

@test "Copilot CLI fails when node is missing and cannot be installed" {
    assert_fails_without_node install_github_copilot_cli
}
