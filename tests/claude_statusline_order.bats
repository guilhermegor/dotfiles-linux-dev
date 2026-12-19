#!/usr/bin/env bats
#
# statusLine after plugins (dotfiles-linux-dev#1234): claude-hud is installed by
# the plugins step, after the settings step, so the statusLine write must also
# run after plugins. One "all" run on an empty CLAUDE_DIR must end with
# statusLine set when the claude-hud install succeeds, and warn when it fails.
#
# `claude` is a PATH stub and CLAUDE_DIR/HOME are temp dirs -- never the real
# ~/.claude/.

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    TMP="$(mktemp -d)"
    mkdir -p "$TMP/home" "$TMP/bin"
    CLAUDE_HOME="$TMP/home/.claude"
    export TMP REPO_ROOT CLAUDE_HOME
}

teardown() {
    rm -rf "$TMP"
}

# Stub claude: `claude plugin install <name>@<mkt> --scope user` creates the
# cache and a user-scope entry like the real CLI; FAIL_KEY makes that key fail.
stub_claude() {
    cat > "$TMP/bin/claude" <<'STUB'
#!/bin/bash
echo "$*" >> "$TMP/calls"
key="$3"
[ "$key" != "${FAIL_KEY:-}" ] || exit 1
name="${key%@*}"; mkt="${key#*@}"
dir="$CLAUDE_CONFIG_DIR/plugins"
mkdir -p "$dir/cache/$mkt/$name/1.0.0"
f="$dir/installed_plugins.json"
[ -f "$f" ] || echo '{"plugins":{}}' > "$f"
jq --arg k "$key" '.plugins[$k] = [{scope:"user",version:"1.0.0"}]' "$f" \
    > "$f.tmp" && mv "$f.tmp" "$f"
STUB
    chmod +x "$TMP/bin/claude"
}

# Source main.sh (the registry, not main) and run every STEPS entry in order.
# Steps unrelated to statusLine are no-ops; settings, plugins and statusline
# run for real.
run_all() {
    stub_claude
    run env HOME="$TMP/home" CLAUDE_CONFIG_DIR="$CLAUDE_HOME" \
        PATH="$TMP/bin:$PATH" LOG_FILE="$TMP/log" DOTFILES_DIR="$REPO_ROOT" \
        FAIL_KEY="${1:-}" bash -c '
        source "$REPO_ROOT/ai_clients/claude/main.sh"
        for fn in install_hooks install_slash_commands install_skills \
                  install_agents install_claude_md install_shared_agents_md \
                  install_rules run_marketplaces install_lsp_servers \
                  install_mcp_servers install_profiles configure_claude_mem \
                  prune_orphans setup_state_sync bootstrap_plugin; do
            eval "$fn() { :; }"
        done
        run_all_steps
    '
}

statusline_cmd() {
    jq -r '.statusLine.command // empty' "$CLAUDE_HOME/settings.json"
}

@test "registry: statusline step comes after plugins" {
    run bash -c "source '$REPO_ROOT/ai_clients/claude/main.sh' 2>/dev/null
        printf '%s\n' \"\${STEPS[@]%%|*}\""
    [ "$status" -eq 0 ]
    local plugins_line statusline_line
    plugins_line=$(grep -nx plugins <<< "$output" | cut -d: -f1)
    statusline_line=$(grep -nx statusline <<< "$output" | cut -d: -f1)
    [ -n "$plugins_line" ] && [ -n "$statusline_line" ]
    [ "$statusline_line" -gt "$plugins_line" ]
}

@test "fresh CLAUDE_DIR: one full run ends with statusLine set" {
    run_all
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    grep -q "plugin install claude-hud@claude-hud --scope user" "$TMP/calls"
    [[ "$(statusline_cmd)" == *"claude-hud/claude-hud"* ]]
    [[ "$output" != *"statusLine not set"* ]]
}

@test "fresh CLAUDE_DIR: base settings merge still runs in the settings step" {
    run_all
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ "$(jq -r '.permissions.defaultMode' "$CLAUDE_HOME/settings.json")" = auto ]
}

@test "claude-hud install fails: run warns and leaves no statusLine" {
    run_all "claude-hud@claude-hud"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [[ "$output" == *"statusLine not set"* ]]
    [ -z "$(statusline_cmd)" ]
}

@test "statusline step alone writes statusLine when the cache exists" {
    mkdir -p "$CLAUDE_HOME/plugins/cache/claude-hud/claude-hud/0.1.0"
    run env CLAUDE_DIR="$CLAUDE_HOME" bash -c '
        print_status() { echo "$1: $2"; }
        SCRIPT_DIR="$REPO_ROOT/ai_clients/claude"
        source "$SCRIPT_DIR/lib/settings.sh"
        configure_statusline'
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [[ "$(statusline_cmd)" == *"claude-hud/claude-hud"* ]]
}
