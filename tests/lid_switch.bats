#!/usr/bin/env bats
#
# Unit tests for drivers/lid_switch.sh: the logind drop-in it writes, its
# idempotence and the lid-less skip, against a temp dir with sudo/systemctl
# stubbed (no root, no real /etc write, no real logind signal).
#
# Run locally: bats tests/

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    SCRIPT="$REPO_ROOT/drivers/lid_switch.sh"
    TMP="$(mktemp -d)"
    export LOGIND_DROPIN_DIR="$TMP/logind.conf.d"
    export LID_DIR="$TMP/lid"
    export STUB_LOG="$TMP/calls.log"
    mkdir -p "$LID_DIR" "$TMP/bin"
    # sudo runs the command as the test user; systemctl only records its call.
    printf '#!/bin/bash\nexec "$@"\n' > "$TMP/bin/sudo"
    printf '#!/bin/bash\necho "systemctl $*" >> "$STUB_LOG"\n' > "$TMP/bin/systemctl"
    printf '#!/bin/bash\necho "gsettings $*" >> "$STUB_LOG"\n[ "$1" = get ] && echo "'"'"'nothing'"'"'"\nexit 0\n' > "$TMP/bin/gsettings"
    chmod +x "$TMP/bin/gsettings" "$TMP/bin/sudo" "$TMP/bin/systemctl"
    export PATH="$TMP/bin:$PATH"
}

teardown() {
    rm -rf "$TMP"
}

@test "writes all three lid keys into a drop-in" {
    run bash "$SCRIPT"

    [ "$status" -eq 0 ]
    local f="$LOGIND_DROPIN_DIR/50-lid-switch.conf"
    grep -qx '\[Login\]' "$f"
    grep -qx 'HandleLidSwitch=lock' "$f"
    grep -qx 'HandleLidSwitchExternalPower=lock' "$f"
    grep -qx 'HandleLidSwitchDocked=ignore' "$f"
    run grep -c suspend "$f"
    [ "$output" = "0" ]
}

@test "reloads logind with SIGHUP, not a restart" {
    run bash "$SCRIPT"

    [ "$status" -eq 0 ]
    grep -qx 'systemctl kill -s HUP --kill-whom=main systemd-logind' "$STUB_LOG"
    run grep -c restart "$STUB_LOG"
    [ "$output" = "0" ]
}

@test "second run changes nothing: no rewrite, no reload, no backup" {
    bash "$SCRIPT"
    local before
    before="$(cat "$LOGIND_DROPIN_DIR/50-lid-switch.conf")"
    : > "$STUB_LOG"

    run bash "$SCRIPT"

    [ "$status" -eq 0 ]
    [[ "$output" == *"already pinned"* ]]
    [ "$(cat "$LOGIND_DROPIN_DIR/50-lid-switch.conf")" = "$before" ]
    run grep -c systemctl "$STUB_LOG"
    [ "$output" = "0" ]
    local files=("$LOGIND_DROPIN_DIR"/*)
    [ "${#files[@]}" -eq 1 ]
}

@test "a drifted drop-in is backed up and restored" {
    mkdir -p "$LOGIND_DROPIN_DIR"
    printf '[Login]\nHandleLidSwitch=suspend\n' > "$LOGIND_DROPIN_DIR/50-lid-switch.conf"

    run bash "$SCRIPT"

    [ "$status" -eq 0 ]
    grep -qx 'HandleLidSwitch=lock' "$LOGIND_DROPIN_DIR/50-lid-switch.conf"
    grep -q 'HandleLidSwitch=suspend' "$LOGIND_DROPIN_DIR"/50-lid-switch.conf.bak-*
}

@test "a failed logind signal warns but does not fail the run" {
    printf '#!/bin/bash\nexit 1\n' > "$TMP/bin/systemctl"

    run bash "$SCRIPT"

    [ "$status" -eq 0 ]
    [[ "$output" == *"next boot"* ]]
}

@test "pins GNOME lid-close actions to nothing so gsd cannot suspend" {
    run bash "$SCRIPT"

    [ "$status" -eq 0 ]
    grep -qx 'gsettings set org.gnome.settings-daemon.plugins.power lid-close-ac-action nothing' "$STUB_LOG"
    grep -qx 'gsettings set org.gnome.settings-daemon.plugins.power lid-close-battery-action nothing' "$STUB_LOG"
}

@test "a GNOME pin that does not read back warns instead of claiming success" {
    printf '#!/bin/bash\n[ "$1" = get ] && echo "'"'"'suspend'"'"'"\nexit 0\n' > "$TMP/bin/gsettings"

    run bash "$SCRIPT"

    [ "$status" -eq 0 ]
    [[ "$output" == *"Could not set GNOME"* ]]
}

@test "a machine without a lid switch is a no-op" {
    rmdir "$LID_DIR"

    run bash "$SCRIPT"

    [ "$status" -eq 0 ]
    [[ "$output" == *"No lid switch"* ]]
    [ ! -e "$LOGIND_DROPIN_DIR" ]
    [ ! -e "$STUB_LOG" ]
}
