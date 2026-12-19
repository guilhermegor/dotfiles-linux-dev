#!/usr/bin/env bats
#
# claudestatus top-bar node resolution (dotfiles-linux-dev#1238): the GNOME Shell session PATH has
# no nvm, so the extension resolves node as PATH -> nvm default alias -> highest nvm version ->
# asdf shim. The order is asserted in the node test beside the extension; these tests run it and
# pin the extension to the resolver.

EXT_DIR="ai_clients/claude/claudestatus_bar/gnome-extension"

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
}

@test "resolution order passes the node test" {
    command -v node >/dev/null 2>&1 || skip "node not installed"
    run node --test "$REPO_ROOT/ai_clients/claude/claudestatus_bar/test/node_resolve.test.mjs"
    [ "$status" -eq 0 ]
    [[ "$output" == *"fail 0"* ]]
}

@test "extension.js resolves node through node_resolve.js" {
    grep -qF "from './node_resolve.js'" "$REPO_ROOT/$EXT_DIR/extension.js"
    grep -qF "resolveNodeBin(" "$REPO_ROOT/$EXT_DIR/extension.js"
}

@test "extension.js no longer falls back to the asdf shim unconditionally" {
    run grep -F "find_program_in_path('node') ??" "$REPO_ROOT/$EXT_DIR/extension.js"
    [ "$status" -ne 0 ]
}

@test "extension.js shows the node-not-found state in the menu" {
    grep -qF "err === NODE_NOT_FOUND" "$REPO_ROOT/$EXT_DIR/extension.js"
}
