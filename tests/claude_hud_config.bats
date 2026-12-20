#!/usr/bin/env bats
#
# claude-hud options (dotfiles-linux-dev#1335): configure_statusline deep-merges
# config/claude-hud.json into the plugin's config.json. CLAUDE_DIR is a temp dir.

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    TMP="$(mktemp -d)"
    export CLAUDE_DIR="$TMP/.claude"
    CFG="$CLAUDE_DIR/plugins/claude-hud/config.json"
    mkdir -p "$CLAUDE_DIR/plugins/cache/claude-hud/claude-hud/1.0.0"
    export SCRIPT_DIR="$REPO_ROOT/ai_clients/claude"
    source "$REPO_ROOT/ai_clients/lib/utils.sh"
    source "$SCRIPT_DIR/lib/settings.sh"
}

teardown() {
    rm -rf "$TMP"
}

@test "creates config.json and its directory when missing" {
    run configure_statusline
    [ "$status" -eq 0 ]
    [ "$(jq -r '.display.sevenDayThreshold' "$CFG")" = "0" ]
}

@test "keeps a live-only key and overrides the threshold" {
    mkdir -p "$(dirname "$CFG")"
    echo '{"display":{"sevenDayThreshold":80,"showTools":true},"other":1}' > "$CFG"
    run configure_statusline
    [ "$status" -eq 0 ]
    [ "$(jq -r '.display.sevenDayThreshold' "$CFG")" = "0" ]
    [ "$(jq -r '.display.showTools' "$CFG")" = "true" ]
    [ "$(jq -r '.other' "$CFG")" = "1" ]
}

@test "is idempotent" {
    configure_statusline
    first="$(cat "$CFG")"
    configure_statusline
    [ "$(cat "$CFG")" = "$first" ]
}

@test "leaves an unparsable config.json untouched" {
    mkdir -p "$(dirname "$CFG")"
    echo '{broken' > "$CFG"
    run configure_statusline
    [ "$status" -eq 0 ]
    [ "$(cat "$CFG")" = "{broken" ]
    [[ "$output" == *"not a JSON object"* ]]
}

@test "leaves a valid but non-object config.json untouched" {
    mkdir -p "$(dirname "$CFG")"
    echo '[]' > "$CFG"
    run configure_statusline
    [ "$status" -eq 0 ]
    [ "$(cat "$CFG")" = "[]" ]
}

@test "treats an empty config.json as missing" {
    mkdir -p "$(dirname "$CFG")"
    : > "$CFG"
    run configure_statusline
    [ "$status" -eq 0 ]
    [ "$(jq -r '.display.sevenDayThreshold' "$CFG")" = "0" ]
}

@test "fails loudly and leaves no temp file when the source is missing" {
    SCRIPT_DIR="$TMP/nowhere"
    run configure_hud_options
    [ "$status" -ne 0 ]
    [[ "$output" == *"missing or not a JSON object"* ]]
    [ ! -e "$CFG.tmp" ]
}
