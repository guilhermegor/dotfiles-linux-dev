#!/usr/bin/env bats
#
# prune must not delete private synced state or toolkit-installed plugins (dotfiles-linux-dev#1294).
#   - a path tracked by the ai-state git dir is never offered for removal
#   - a real orphan (untracked, no source) still is
#   - claude-hud@claude-hud (installed by run_plugins) is not "absent from source"
#   - every plugin run_plugins() installs is listed in source settings.json
#
# Temp HOME and a fake state git dir only; the real ~/.claude is never touched.
#
# Run locally:  bats tests/

REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
print_status() { printf '%s\n' "$*"; }

# prune.sh's `declare -A` is local to the function that sources it, so source and run together.
run_prune() {
    # shellcheck source=../ai_clients/claude/lib/prune.sh
    source "$REPO_ROOT/ai_clients/claude/lib/prune.sh"
    run "$1" <<< "$2"
}

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    T="$BATS_TEST_TMPDIR"
    export HOME="$T/home"
    export GIT_CONFIG_GLOBAL="$T/gitconfig"
    export AI_STATE_GIT_DIR="$HOME/.ai-clients-state/claude.git"
    SCRIPT_DIR="$T/source"
    CLAUDE_DIR="$T/home/.claude"
    mkdir -p "$SCRIPT_DIR" "$CLAUDE_DIR/skills/private-skill" "$CLAUDE_DIR/skills/real-orphan"
    : > "$CLAUDE_DIR/skills/private-skill/SKILL.md"
    : > "$CLAUDE_DIR/skills/real-orphan/SKILL.md"

    git init -q --bare "$AI_STATE_GIT_DIR"
    git --git-dir="$AI_STATE_GIT_DIR" --work-tree="$CLAUDE_DIR" add skills/private-skill/SKILL.md

}

@test "a skill tracked by the ai-state git dir is not offered and survives a yes" {
    run_prune _prune_file_artifacts y
    [ "$status" -eq 0 ]
    [[ "$output" != *private-skill* ]]
    [ -d "$CLAUDE_DIR/skills/private-skill" ]
}

@test "a real orphan is still offered and removed" {
    run_prune _prune_file_artifacts y
    [ "$status" -eq 0 ]
    [[ "$output" == *"skills: real-orphan"* ]]
    [ ! -e "$CLAUDE_DIR/skills/real-orphan" ]
}

@test "without a state git dir nothing is shielded" {
    rm -rf "$AI_STATE_GIT_DIR"
    run_prune _prune_file_artifacts y
    [ "$status" -eq 0 ]
    [ ! -e "$CLAUDE_DIR/skills/private-skill" ]
}

@test "an unreadable state git dir fails closed: nothing is offered" {
    printf 'garbage\n' > "$AI_STATE_GIT_DIR/index"
    run_prune _prune_file_artifacts y
    [ "$status" -eq 0 ]
    [ -d "$CLAUDE_DIR/skills/private-skill" ]
    [ -d "$CLAUDE_DIR/skills/real-orphan" ]
}

@test "a state git dir with no index fails closed" {
    rm -f "$AI_STATE_GIT_DIR/index"
    run_prune _prune_file_artifacts y
    [ "$status" -eq 0 ]
    [ -d "$CLAUDE_DIR/skills/private-skill" ]
}

@test "the prompts do not claim removals are recoverable" {
    run_prune _prune_file_artifacts n
    [[ "$output" != *recoverable* ]]
    run grep -c 'recoverable from git' "$REPO_ROOT/ai_clients/claude/lib/prune.sh"
    [ "$output" = "0" ]
}

@test "claude-hud is not offered as a stale enabledPlugins key" {
    cp "$REPO_ROOT/ai_clients/claude/settings.json" "$SCRIPT_DIR/settings.json"
    printf '{"enabledPlugins":{"claude-hud@claude-hud":true}}\n' > "$CLAUDE_DIR/settings.json"
    run_prune prune_settings_keys y
    [ "$status" -eq 0 ]
    [[ "$output" != *"claude-hud"* ]]
    run jq -e '.enabledPlugins | has("claude-hud@claude-hud")' "$CLAUDE_DIR/settings.json"
    [ "$status" -eq 0 ]
}

@test "every plugin run_plugins installs is listed in source enabledPlugins" {
    local key
    while read -r key; do
        run jq -e --arg k "$key" '.enabledPlugins | has($k)' "$REPO_ROOT/ai_clients/claude/settings.json"
        [ "$status" -eq 0 ] || { echo "missing from settings.json: $key"; return 1; }
    done < <(grep -oE '^[[:space:]]+(promote_plugin_to_user_scope|bootstrap_plugin) "[^"]+"' \
        "$REPO_ROOT/ai_clients/claude/main.sh" | grep -oE '"[^"]+"$' | tr -d '"')
}
