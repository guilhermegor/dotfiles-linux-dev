#!/usr/bin/env bats
#
# register_marketplace (dotfiles-linux-dev#1268): with the claude CLI a missing
# clone is fetched, a present one is left alone. `claude` is a PATH stub.

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    TMP="$(mktemp -d)"
    CLAUDE_DIR="$TMP/claude"
    mkdir -p "$CLAUDE_DIR/plugins" "$TMP/bin"
    export CLAUDE_DIR TMP LOG_FILE="$TMP/log"
    export PATH="$TMP/bin:$PATH"
    print_status() { echo "$1: $2"; }
    # shellcheck source=../ai_clients/claude/lib/marketplaces.sh
    source "$REPO_ROOT/ai_clients/claude/lib/marketplaces.sh"
}

teardown() {
    rm -rf "$TMP"
}

stub_claude() {
    cat > "$TMP/bin/claude" <<STUB
#!/bin/bash
echo "\$*" >> "$TMP/calls"
exit $1
STUB
    chmod +x "$TMP/bin/claude"
}

register_entry() {
    jq -n --arg loc "$2" '{($ARGS.named.id): {source:{source:"github",repo:"o/r"},installLocation:$loc}}' \
        --arg id "$1" > "$CLAUDE_DIR/plugins/known_marketplaces.json"
}

@test "unregistered: adds through the CLI and writes no entry by hand" {
    stub_claude 0
    run register_marketplace mkt owner/repo
    [ "$status" -eq 0 ]
    grep -q "plugin marketplace add owner/repo" "$TMP/calls"
    [ "$(jq 'length' "$CLAUDE_DIR/plugins/known_marketplaces.json")" -eq 0 ]
}

@test "registered but clone missing: fetched with marketplace update" {
    stub_claude 0
    register_entry mkt "$CLAUDE_DIR/plugins/marketplaces/mkt"
    run register_marketplace mkt owner/repo
    [ "$status" -eq 0 ]
    grep -q "plugin marketplace update mkt" "$TMP/calls"
    [[ "$output" != *"already registered"* ]]
}

@test "registered and clone present: left alone" {
    stub_claude 0
    mkdir -p "$CLAUDE_DIR/plugins/marketplaces/mkt"
    register_entry mkt "$CLAUDE_DIR/plugins/marketplaces/mkt"
    run register_marketplace mkt owner/repo
    [ "$status" -eq 0 ]
    [ ! -e "$TMP/calls" ]
    [[ "$output" == *"already registered"* ]]
}

@test "CLI failure is reported but does not abort a set -e caller" {
    stub_claude 1
    run register_marketplace mkt owner/repo
    [ "$status" -eq 0 ]
    [[ "$output" == *"error"* ]]
}

@test "claude absent: writes the entry by hand" {
    mkdir -p "$TMP/nobin"
    ln -sf "$(command -v jq)" "$TMP/nobin/jq"
    ln -sf "$(command -v date)" "$TMP/nobin/date"
    ln -sf "$(command -v mkdir)" "$TMP/nobin/mkdir"
    ln -sf "$(command -v mv)" "$TMP/nobin/mv"
    run env PATH="$TMP/nobin" CLAUDE_DIR="$CLAUDE_DIR" "$(command -v bash)" -c "
        print_status() { echo \"\$1: \$2\"; }
        source '$REPO_ROOT/ai_clients/claude/lib/marketplaces.sh'
        register_marketplace mkt owner/repo"
    [ "$status" -eq 0 ]
    [ "$(jq -r '.mkt.source.repo' "$CLAUDE_DIR/plugins/known_marketplaces.json")" = owner/repo ]
}
