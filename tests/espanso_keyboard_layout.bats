#!/usr/bin/env bats
#
# lib/espanso_layout.sh (#1278): split a GNOME source into Espanso's
# keyboard_layout, never override a hand-set one, and fail when the service
# does not stay up. `espanso` and `gsettings` are stubs; no real service,
# config or session is touched.
#
# Run locally: bats tests/espanso_keyboard_layout.bats

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    TMP="$BATS_TEST_TMPDIR"
    mkdir -p "$TMP/bin" "$TMP/state"
    export ESPANSO_CONFIG_FILE="$TMP/cfg/config/default.yml"
    export ESPANSO_STABLE_SECS=0
    export STATE="$TMP/state"
    export PATH="$TMP/bin:$PATH"

    cat > "$TMP/bin/espanso" << 'STUB'
#!/bin/bash
echo "$*" >> "$STATE/calls"
case "$1" in
    status)
        if [ -f "$STATE/running" ]; then echo "espanso is running"; else echo "espanso is not running"; fi ;;
    start | restart)
        if [ -z "${ESPANSO_STUB_DIES:-}" ]; then touch "$STATE/running"; else rm -f "$STATE/running"; fi ;;
    log) echo "panicked: unable to create xkb keymap" ;;
esac
STUB
    cat > "$TMP/bin/gsettings" << 'STUB'
#!/bin/bash
cat "$STATE/sources"
STUB
    chmod +x "$TMP/bin/espanso" "$TMP/bin/gsettings"
    echo "[('xkb', 'us+alt-intl'), ('xkb', 'br')]" > "$STATE/sources"
}

# shellcheck disable=SC1091
load_lib() {
    source "$REPO_ROOT/lib/common.sh"
    source "$REPO_ROOT/lib/espanso_layout.sh"
}

@test "split: us+alt-intl gives layout and variant" {
    load_lib
    run espanso_split_layout "us+alt-intl"
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "us" ]
    [ "${lines[1]}" = "alt-intl" ]
}

@test "split: plain us has no variant" {
    load_lib
    run espanso_split_layout "us"
    [ "${#lines[@]}" -eq 1 ]
    [ "${lines[0]}" = "us" ]
}

@test "write: creates the block with layout and variant" {
    load_lib
    run espanso_write_keyboard_layout "us+alt-intl"
    [ "$status" -eq 0 ]
    grep -qx 'keyboard_layout:' "$ESPANSO_CONFIG_FILE"
    grep -qx '  layout: us' "$ESPANSO_CONFIG_FILE"
    grep -qx '  variant: alt-intl' "$ESPANSO_CONFIG_FILE"
}

@test "write: plain us writes no variant line" {
    load_lib
    run espanso_write_keyboard_layout "us"
    [ "$status" -eq 0 ]
    grep -qx '  layout: us' "$ESPANSO_CONFIG_FILE"
    run grep -c 'variant:' "$ESPANSO_CONFIG_FILE"
    [ "$output" = "0" ]
}

@test "write: keeps every other line and replaces only our earlier block" {
    mkdir -p "$(dirname "$ESPANSO_CONFIG_FILE")"
    printf '%s\n' '# my comment' 'toggle_key: ALT' '' \
        '# us, split for Espanso on Wayland (dotfiles-linux-dev espanso layout fix)' \
        'keyboard_layout:' '  layout: us' 'backend: Clipboard' > "$ESPANSO_CONFIG_FILE"
    load_lib
    run espanso_write_keyboard_layout "us+alt-intl"
    [ "$status" -eq 0 ]
    grep -qx '# my comment' "$ESPANSO_CONFIG_FILE"
    grep -qx 'toggle_key: ALT' "$ESPANSO_CONFIG_FILE"
    grep -qx 'backend: Clipboard' "$ESPANSO_CONFIG_FILE"
    run grep -c '^keyboard_layout:' "$ESPANSO_CONFIG_FILE"
    [ "$output" = "1" ]
    grep -qx '  variant: alt-intl' "$ESPANSO_CONFIG_FILE"
}

@test "write: adopts the block already on this machine and is idempotent" {
    mkdir -p "$(dirname "$ESPANSO_CONFIG_FILE")"
    printf '%s\n' '# some header' '' \
        '# us+alt-intl, split for Espanso on Wayland (dotfiles-linux-dev espanso layout fix)' \
        'keyboard_layout:' '  layout: us' '  variant: alt-intl' > "$ESPANSO_CONFIG_FILE"
    cp "$ESPANSO_CONFIG_FILE" "$TMP/before"
    load_lib
    ESPANSO_LAYOUT_CHANGED=0
    run espanso_write_keyboard_layout "us+alt-intl"
    [ "$status" -eq 0 ]
    cmp "$ESPANSO_CONFIG_FILE" "$TMP/before"
}

@test "write: a second run does not duplicate the block" {
    load_lib
    espanso_write_keyboard_layout "us+alt-intl" > /dev/null
    espanso_write_keyboard_layout "us+alt-intl" > /dev/null
    run grep -c '^keyboard_layout:' "$ESPANSO_CONFIG_FILE"
    [ "$output" = "1" ]
}

@test "write: a user-set keyboard_layout is kept" {
    mkdir -p "$(dirname "$ESPANSO_CONFIG_FILE")"
    printf '%s\n' 'keyboard_layout:' '  layout: de' > "$ESPANSO_CONFIG_FILE"
    cp "$ESPANSO_CONFIG_FILE" "$TMP/before"
    load_lib
    run espanso_write_keyboard_layout "us+alt-intl"
    [ "$status" -eq 0 ]
    cmp "$ESPANSO_CONFIG_FILE" "$TMP/before"
}

@test "sync: reads the first GNOME source on Wayland" {
    load_lib
    XDG_SESSION_TYPE=wayland run espanso_sync_layout
    [ "$status" -eq 0 ]
    grep -qx '  variant: alt-intl' "$ESPANSO_CONFIG_FILE"
}

@test "sync: does nothing on X11" {
    load_lib
    XDG_SESSION_TYPE=x11 run espanso_sync_layout
    [ "$status" -eq 0 ]
    [ ! -e "$ESPANSO_CONFIG_FILE" ]
}

@test "service that stays up passes" {
    load_lib
    run espanso_service_stays_up start
    [ "$status" -eq 0 ]
    [[ "$output" == *"espanso service is running"* ]]
}

@test "service that dies fails the step with the last log line" {
    load_lib
    ESPANSO_STUB_DIES=1 run espanso_service_stays_up start
    [ "$status" -ne 0 ]
    [[ "$output" == *"unable to create xkb keymap"* ]]
}

@test "apply restarts a running service and starts a stopped one" {
    load_lib
    run espanso_apply_and_verify
    [ "$status" -eq 0 ]
    grep -qx 'start' "$STATE/calls"
    : > "$STATE/calls"
    run espanso_apply_and_verify
    grep -qx 'restart' "$STATE/calls"
}

@test "no get.espanso.org is left in the repo" {
    run git -C "$REPO_ROOT" grep -n "get\.espanso\.org" -- . ':!tests/espanso_keyboard_layout.bats'
    [ "$status" -eq 1 ]
}
