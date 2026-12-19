#!/usr/bin/env bats
#
# Copy Path (dotfiles-linux-dev#1262): the generated script copies the Nautilus
# selection with wl-copy or xclip and never exits in silence, and its key lives
# in Nautilus's scripts-accels file. Desktop tools are stubs; HOME is temporary.

SETUP="${BATS_TEST_DIRNAME}/../distro_config/set_custom_shortcuts.sh"

setup() {
    export HOME="$BATS_TEST_TMPDIR/home" OUT="$BATS_TEST_TMPDIR/out"
    STUBS="$BATS_TEST_TMPDIR/bin"
    ACCELS="$HOME/.config/nautilus/scripts-accels"
    COPY="$HOME/.local/share/nautilus/scripts/Copy Path"
    mkdir -p "$HOME" "$OUT" "$STUBS"
    local tool
    for tool in gsettings dconf; do
        printf '#!/bin/bash\nexit 0\n' > "$STUBS/$tool"
    done
    for tool in wl-copy xclip; do
        printf '#!/bin/bash\ncat > "$OUT/%s"\n' "$tool" > "$STUBS/$tool"
    done
    printf '#!/bin/bash\nprintf "%%s\\n" "$@" >> "$OUT/notify"\n' > "$STUBS/notify-send"
    chmod +x "$STUBS"/*
    export PATH="$STUBS:$PATH"
    unset NAUTILUS_SCRIPT_SELECTED_FILE_PATHS WAYLAND_DISPLAY
}

install_shortcuts() {
    bash "$SETUP" <<< "n" > /dev/null
}

# run the script with only the stubs (and bash/cat) reachable
run_copy_isolated() {
    ln -sf "$(command -v cat)" "$STUBS/cat"
    run env PATH="$STUBS" "$BASH" "$COPY"
}

@test "Wayland: the selected paths go to wl-copy, one per line, unchanged" {
    install_shortcuts
    export WAYLAND_DISPLAY=wayland-0
    export NAUTILUS_SCRIPT_SELECTED_FILE_PATHS=$'/tmp/a b.txt\n/tmp/it\'s.txt\n'
    run "$COPY"
    [ "$status" -eq 0 ]
    printf '%s' $'/tmp/a b.txt\n/tmp/it\'s.txt' | cmp - "$OUT/wl-copy"
    [ ! -e "$OUT/xclip" ]
    grep -qF "copied to clipboard" "$OUT/notify"
}

@test "X11: the selected paths go to xclip" {
    install_shortcuts
    export NAUTILUS_SCRIPT_SELECTED_FILE_PATHS=$'/tmp/a.txt\n'
    run "$COPY"
    [ "$status" -eq 0 ]
    [ "$(cat "$OUT/xclip")" = "/tmp/a.txt" ]
    [ ! -e "$OUT/wl-copy" ]
}

@test "Wayland without wl-copy falls back to xclip" {
    install_shortcuts
    rm "$STUBS/wl-copy"
    export WAYLAND_DISPLAY=wayland-0 NAUTILUS_SCRIPT_SELECTED_FILE_PATHS=$'/tmp/a.txt\n'
    run_copy_isolated
    [ "$status" -eq 0 ]
    [ "$(cat "$OUT/xclip")" = "/tmp/a.txt" ]
}

@test "nothing selected: notifies, fails and leaves the clipboard alone" {
    install_shortcuts
    export WAYLAND_DISPLAY=wayland-0
    run "$COPY"
    [ "$status" -eq 1 ]
    grep -qF "No path copied" "$OUT/notify"
    [ ! -e "$OUT/wl-copy" ]
    [ ! -e "$OUT/xclip" ]
}

@test "no clipboard tool: notifies and does not claim success" {
    install_shortcuts
    rm "$STUBS/wl-copy" "$STUBS/xclip"
    export NAUTILUS_SCRIPT_SELECTED_FILE_PATHS=$'/tmp/a.txt\n'
    run_copy_isolated
    [ "$status" -eq 1 ]
    grep -qF "No path copied" "$OUT/notify"
    run grep -F "copied to clipboard" "$OUT/notify"
    [ "$status" -eq 1 ]
}

@test "a failing clipboard tool is reported, not hidden" {
    install_shortcuts
    printf '#!/bin/bash\nexit 1\n' > "$STUBS/wl-copy"
    export WAYLAND_DISPLAY=wayland-0 NAUTILUS_SCRIPT_SELECTED_FILE_PATHS=$'/tmp/a.txt\n'
    run "$COPY"
    [ "$status" -eq 1 ]
    grep -qF "No path copied" "$OUT/notify"
}

@test "the key is written to scripts-accels under the installed script's name" {
    install_shortcuts
    [ "$(cat "$ACCELS")" = "<Super><Shift>c Copy Path" ]
    [ -x "$COPY" ]
}

@test "re-running replaces only the Copy Path line and keeps other scripts" {
    mkdir -p "${ACCELS%/*}"
    printf '%s\n%s\n%s' "<Alt>F3 Copy Path" "F4 My Script" "F5 Not Copy Path" > "$ACCELS"
    install_shortcuts
    install_shortcuts
    diff "$ACCELS" - <<'EOF'
F4 My Script
F5 Not Copy Path
<Super><Shift>c Copy Path
EOF
}

@test "xdotool and the paste mode are gone; the cheat-sheet lists the key" {
    run grep -nE 'xdotool|--paste|last_copied_paths' "$SETUP"
    [ "$status" -eq 1 ]
    install_shortcuts
    grep -qF '"Super+Shift+C|Copy File Path|' "$HOME/.local/bin/show-shortcuts.sh"
}
