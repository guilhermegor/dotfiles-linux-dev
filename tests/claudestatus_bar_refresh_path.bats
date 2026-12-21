#!/usr/bin/env bats
#
# refresh.mjs under the GNOME session PATH (dotfiles-linux-dev#1332): nvm is not on it, so
# claudestatus must be found beside the running node. A copied node and a fake package stand in
# for the nvm install; the real claudestatus is never called and only a stand-in browser runs.

setup() {
    command -v node >/dev/null 2>&1 || skip "node not installed"
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    REFRESH="$REPO_ROOT/ai_clients/claude/claudestatus_bar/refresh.mjs"
    local real_node
    real_node="$(node -p process.execPath)"
    export HOME="$BATS_TEST_TMPDIR/home"
    NVM_BIN="$BATS_TEST_TMPDIR/nvm/bin"
    local pkg="$BATS_TEST_TMPDIR/nvm/lib/claudestatus"
    mkdir -p "$HOME" "$NVM_BIN" "$pkg/dist"
    # a copy, not a symlink: process.execPath resolves symlinks to the real install
    cp "$real_node" "$NVM_BIN/node"
    echo '{"type":"module"}' > "$pkg/package.json"
    echo 'export const listAccounts = () => [{ name: "taken" }];' > "$pkg/dist/accounts.js"
    echo 'export const fetchAllUsage = async () => [];' > "$pkg/dist/api.js"
    cat > "$pkg/dist/cli.js" <<'JS'
#!/usr/bin/env node
import fs from "fs";
fs.writeFileSync(`${process.env.HOME}/cli_call`, `${process.execPath} ${process.argv.slice(2).join(" ")}`);
JS
    chmod +x "$pkg/dist/cli.js"
    ln -s ../lib/claudestatus/dist/cli.js "$NVM_BIN/claudestatus"
    # a session PATH with the base tools only, whatever the host has in /usr/bin
    SESSION_BIN="$BATS_TEST_TMPDIR/session"
    mkdir -p "$SESSION_BIN"
    ln -s "$(type -P which)" "$(type -P env)" "$(type -P sh)" "$SESSION_BIN/"
}

refresh_add() {
    PATH="$SESSION_BIN" "$NVM_BIN/node" "$REFRESH" add "$1"
}

@test "add runs the claudestatus installed beside node when PATH lacks it" {
    run refresh_add work
    [ "$status" -eq 0 ]
    [ "$(cat "$HOME/cli_call")" = "$NVM_BIN/node add work" ]
}

@test "a missing claudestatus ends in a readable line, not the node version" {
    rm "$NVM_BIN/claudestatus"
    run refresh_add work
    [ "$status" -eq 1 ]
    [ "$output" = "claudestatus not found on PATH or beside $NVM_BIN/node" ]
}

# A stand-in browser: records its arguments, and whether claudestatus had already run (#1349).
fake_browser() {
    local b="$BATS_TEST_TMPDIR/browser"
    printf '#!/bin/sh\n[ -e "$HOME/cli_call" ] && echo after > "$HOME/order" || echo before > "$HOME/order"\necho "$@" > "$HOME/browser_call"\n' > "$b"
    chmod +x "$b"
    echo "$b"
}

@test "add opens a plain browser on the account profile before claudestatus add" {
    CLAUDESTATUS_BROWSER="$(fake_browser)" run refresh_add work
    [ "$status" -eq 0 ]
    [ "$(cat "$HOME/order")" = before ]
    local profile="$BATS_TEST_TMPDIR/nvm/lib/claudestatus/accounts/profile-work"
    [ "$(cat "$HOME/browser_call")" = "--user-data-dir=$profile --password-store=basic --no-first-run --no-default-browser-check https://claude.ai/login" ]
    [ "$(stat -c %a "$profile")" = 700 ]
    [ "$(cat "$HOME/cli_call")" = "$NVM_BIN/node add work" ]
}

@test "add with no browser on PATH runs claudestatus add alone" {
    unset CLAUDESTATUS_BROWSER
    run refresh_add work
    [ "$status" -eq 0 ]
    [ ! -e "$HOME/browser_call" ]
    [ ! -e "$BATS_TEST_TMPDIR/nvm/lib/claudestatus/accounts" ]
}

@test "add with a rejected name opens no browser" {
    CLAUDESTATUS_BROWSER="$(fake_browser)" run refresh_add taken
    [ "$status" -eq 1 ]
    [ ! -e "$HOME/browser_call" ]
}

@test "a CLAUDESTATUS_BROWSER that is not found is reported, and claudestatus add still runs" {
    CLAUDESTATUS_BROWSER="$BATS_TEST_TMPDIR/no-such-browser" run refresh_add work
    [ "$status" -eq 0 ]
    [[ "$output" == *"CLAUDESTATUS_BROWSER not found"* ]]
    [ "$(cat "$HOME/cli_call")" = "$NVM_BIN/node add work" ]
}
