#!/usr/bin/env bats
#
# Unit tests for drivers/setup_keyboard.sh layout merging, against a fake
# `gsettings` backed by files (never the real session).
#
# Run locally: bats tests/

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    SCRIPT="$REPO_ROOT/drivers/setup_keyboard.sh"
    TMP="$(mktemp -d)"
    export GS_DIR="$TMP/gs"
    unset XCOMPOSEFILE
    mkdir -p "$GS_DIR" "$TMP/bin"
    cat > "$TMP/bin/gsettings" << 'EOF'
#!/bin/bash
# get <schema> <key> | set <schema> <key> <value>; GS_DROP_SET=1 ignores sets.
f="$GS_DIR/$2.$3"
case "$1" in
    get) cat "$f" ;;
    set) [[ -n "${GS_DROP_SET:-}" ]] || printf '%s\n' "$4" > "$f" ;;
esac
EOF
    chmod +x "$TMP/bin/gsettings"
    export PATH="$TMP/bin:$PATH"
    echo "@a(ss) []" > "$GS_DIR/org.gnome.desktop.input-sources.sources"
    echo "@as []" > "$GS_DIR/org.gnome.desktop.wm.keybindings.switch-input-source"
}

teardown() {
    rm -rf "$TMP"
}

# Run configure_keyboard_layouts in a subshell with the script sourced.
configure() {
    bash -c 'source "$1" && configure_keyboard_layouts' _ "$SCRIPT"
}

sources() { cat "$GS_DIR/org.gnome.desktop.input-sources.sources"; }
keys() { cat "$GS_DIR/org.gnome.desktop.wm.keybindings.switch-input-source"; }

@test "empty sources become us+alt-intl then br" {
    run configure
    [ "$status" -eq 0 ]
    [ "$(sources)" = "[('xkb', 'us+alt-intl'), ('xkb', 'br')]" ]
}

@test "existing us+alt-intl stays first and br is appended" {
    echo "[('xkb', 'us+alt-intl')]" > "$GS_DIR/org.gnome.desktop.input-sources.sources"
    run configure
    [ "$status" -eq 0 ]
    [ "$(sources)" = "[('xkb', 'us+alt-intl'), ('xkb', 'br')]" ]
}

@test "br already present is not duplicated" {
    echo "[('xkb', 'br'), ('xkb', 'us')]" > "$GS_DIR/org.gnome.desktop.input-sources.sources"
    run configure
    [ "$status" -eq 0 ]
    [ "$(sources)" = "[('xkb', 'us+alt-intl'), ('xkb', 'br')]" ]
}

@test "user-added extra source survives" {
    echo "[('xkb', 'us'), ('xkb', 'de')]" > "$GS_DIR/org.gnome.desktop.input-sources.sources"
    run configure
    [ "$status" -eq 0 ]
    [ "$(sources)" = "[('xkb', 'us+alt-intl'), ('xkb', 'de'), ('xkb', 'br')]" ]
}

@test "Super+space is added when missing, other keys kept" {
    echo "['XF86Keyboard']" > "$GS_DIR/org.gnome.desktop.wm.keybindings.switch-input-source"
    run configure
    [ "$status" -eq 0 ]
    [ "$(keys)" = "['XF86Keyboard', '<Super>space']" ]
}

@test "Super+space is not duplicated" {
    echo "['<Super>space', 'XF86Keyboard']" > "$GS_DIR/org.gnome.desktop.wm.keybindings.switch-input-source"
    run configure
    [ "$status" -eq 0 ]
    [ "$(keys)" = "['<Super>space', 'XF86Keyboard']" ]
}

@test "read-back mismatch exits non-zero" {
    GS_DROP_SET=1 run configure
    [ "$status" -ne 0 ]
    [[ "$output" == *"read back"* ]]
}

@test "duplicate existing sources collapse to one" {
    echo "[('xkb', 'br'), ('xkb', 'us+alt-intl'), ('xkb', 'br'), ('xkb', 'us+alt-intl')]" \
        > "$GS_DIR/org.gnome.desktop.input-sources.sources"
    run configure
    [ "$status" -eq 0 ]
    [ "$(sources)" = "[('xkb', 'us+alt-intl'), ('xkb', 'br')]" ]
}

@test "plain us (installer default) becomes us+alt-intl with br once" {
    echo "[('xkb', 'us')]" > "$GS_DIR/org.gnome.desktop.input-sources.sources"
    run configure
    [ "$status" -eq 0 ]
    [ "$(sources)" = "[('xkb', 'us+alt-intl'), ('xkb', 'br')]" ]
}

@test "us+intl chosen by the user is preserved" {
    echo "[('xkb', 'us+intl')]" > "$GS_DIR/org.gnome.desktop.input-sources.sources"
    run configure
    [ "$status" -eq 0 ]
    [ "$(sources)" = "[('xkb', 'us+intl'), ('xkb', 'br')]" ]
}

@test "us+dvorak chosen by the user is preserved" {
    echo "[('xkb', 'br'), ('xkb', 'us+dvorak')]" > "$GS_DIR/org.gnome.desktop.input-sources.sources"
    run configure
    [ "$status" -eq 0 ]
    [ "$(sources)" = "[('xkb', 'us+dvorak'), ('xkb', 'br')]" ]
}

@test "plain us beside us+alt-intl collapses to one entry" {
    echo "[('xkb', 'us'), ('xkb', 'us+alt-intl'), ('xkb', 'br')]" \
        > "$GS_DIR/org.gnome.desktop.input-sources.sources"
    run configure
    [ "$status" -eq 0 ]
    [ "$(sources)" = "[('xkb', 'us+alt-intl'), ('xkb', 'br')]" ]
}

@test "configure_espanso_layout is a no-op when espanso is not installed" {
    export ESPANSO_CONFIG_FILE="$TMP/espanso.yml"
    run bash -c 'source "$1"; command_exists() { [ "$1" != espanso ] && command -v "$1" > /dev/null; }; configure_espanso_layout' _ "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -e "$TMP/espanso.yml" ]
}

@test "configure_espanso_layout writes the split layout and restarts" {
    export ESPANSO_CONFIG_FILE="$TMP/espanso.yml" ESPANSO_STABLE_SECS=0 XDG_SESSION_TYPE=wayland
    cat > "$TMP/bin/espanso" << 'STUB'
#!/bin/bash
echo "$*" >> "$TMP_CALLS"
[ "$1" = status ] && echo "espanso is running"
exit 0
STUB
    chmod +x "$TMP/bin/espanso"
    export TMP_CALLS="$TMP/calls"
    echo "[('xkb', 'us+alt-intl')]" > "$GS_DIR/org.gnome.desktop.input-sources.sources"
    run bash -c 'source "$1" && configure_espanso_layout' _ "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -qx '  variant: alt-intl' "$TMP/espanso.yml"
    grep -qx 'restart' "$TMP/calls"
}

# Run a script function with HOME stubbed (never the real ~/.XCompose).
with_home() {
    HOME="$TMP/home" bash -c 'source "$1" && "$2"' _ "$SCRIPT" "$1"
}

@test "configure_xcompose creates ~/.XCompose with include and the two lines" {
    mkdir -p "$TMP/home"
    run with_home configure_xcompose
    [ "$status" -eq 0 ]
    grep -qxF 'include "%L"' "$TMP/home/.XCompose"
    grep -qxF '<dead_acute> <c> : "ç" ccedilla' "$TMP/home/.XCompose"
    grep -qxF '<dead_acute> <C> : "Ç" Ccedilla' "$TMP/home/.XCompose"
    run grep -q '<apostrophe>' "$TMP/home/.XCompose"
    [ "$status" -ne 0 ]
}

@test "configure_xcompose is idempotent" {
    mkdir -p "$TMP/home"
    run with_home configure_xcompose
    [ "$status" -eq 0 ]
    cp "$TMP/home/.XCompose" "$TMP/first"
    run with_home configure_xcompose
    [ "$status" -eq 0 ]
    cmp "$TMP/first" "$TMP/home/.XCompose"
}

@test "configure_xcompose keeps a user file and appends only missing lines" {
    mkdir -p "$TMP/home"
    printf '%s\n' 'include "%L"' '<Multi_key> <a> <b> : "X"' \
        '<dead_acute> <c> : "ç" ccedilla' > "$TMP/home/.XCompose"
    run with_home configure_xcompose
    [ "$status" -eq 0 ]
    grep -qxF '<Multi_key> <a> <b> : "X"' "$TMP/home/.XCompose"
    [ "$(grep -cxF '<dead_acute> <c> : "ç" ccedilla' "$TMP/home/.XCompose")" -eq 1 ]
    grep -qxF '<dead_acute> <C> : "Ç" Ccedilla' "$TMP/home/.XCompose"
    [ "$(grep -c 'include' "$TMP/home/.XCompose")" -eq 1 ]
}

@test "configure_xcompose terminates a user file lacking a trailing newline" {
    mkdir -p "$TMP/home"
    printf 'include "%%L"\n<Multi_key> <a> <b> : "X"' > "$TMP/home/.XCompose"
    run with_home configure_xcompose
    [ "$status" -eq 0 ]
    grep -qxF '<Multi_key> <a> <b> : "X"' "$TMP/home/.XCompose"
    grep -qxF '<dead_acute> <c> : "ç" ccedilla' "$TMP/home/.XCompose"
}

@test "configure_xcompose warns when the user file lacks include" {
    mkdir -p "$TMP/home"
    : > "$TMP/home/.XCompose"
    run with_home configure_xcompose
    [ "$status" -eq 0 ]
    [[ "$output" == *'lacks include'* ]]
}

# verify_configuration with a controlled HOME / XDG_CONFIG_HOME / XCOMPOSEFILE.
verify() {
    XDG_CONFIG_HOME="$TMP/xdg" \
        bash -c 'HOME="$1" && source "$2" && verify_configuration' _ "$TMP/home" "$SCRIPT"
}

@test "verify_configuration accepts both cedilla lines and no shadow" {
    mkdir -p "$TMP/home"
    run with_home configure_xcompose
    run verify
    [[ "$output" == *'XCompose file has the cedilla sequences'* ]]
    [[ "$output" != *'shadows'* ]]
}

@test "verify_configuration warns when the uppercase line is missing" {
    mkdir -p "$TMP/home"
    printf '%s\n' '<dead_acute> <c> : "ç" ccedilla' > "$TMP/home/.XCompose"
    run verify
    [[ "$output" == *'cedilla sequences not found'* ]]
}

@test "verify_configuration warns on a foreign XCOMPOSEFILE and a gtk-4.0 Compose" {
    mkdir -p "$TMP/home" "$TMP/xdg/gtk-4.0"
    : > "$TMP/xdg/gtk-4.0/Compose"
    XCOMPOSEFILE="$TMP/other" run verify
    [[ "$output" == *"XCOMPOSEFILE=$TMP/other shadows"* ]]
    [[ "$output" == *"$TMP/xdg/gtk-4.0/Compose shadows"* ]]
}

@test "verify_configuration ignores XCOMPOSEFILE pointing at ~/.XCompose" {
    mkdir -p "$TMP/home"
    XCOMPOSEFILE="$TMP/home/.XCompose" run verify
    [[ "$output" != *'XCOMPOSEFILE='* ]]
}
