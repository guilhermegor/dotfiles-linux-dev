#!/usr/bin/env bats
#
# The conflict check in set_custom_shortcuts.sh must see installed terminal
# shortcut schemas, not only gsd media-keys (dotfiles-linux-dev#1220): a global
# custom binding is grabbed by the shell first, so a terminal key it shadows
# stops working. gsettings is stubbed: `list-recursively <schema>` prints
# $LISTINGS/<schema with / and : replaced by _> or fails as an absent schema.

SCRIPT="${BATS_TEST_DIRNAME}/../distro_config/set_custom_shortcuts.sh"
PTYXIS="org.gnome.Ptyxis.Shortcuts"
LEGACY="org.gnome.Terminal.Legacy.Keybindings__org_gnome_terminal_legacy_keybindings_"

setup() {
    export HOME="$BATS_TEST_TMPDIR/home" LISTINGS="$BATS_TEST_TMPDIR/listings"
    mkdir -p "$HOME" "$LISTINGS" "$BATS_TEST_TMPDIR/bin"
    cat > "$BATS_TEST_TMPDIR/bin/gsettings" <<'STUB'
#!/bin/bash
[ "$1" = list-recursively ] || exit 0
f="$LISTINGS/$(tr '/:' '__' <<< "$2")"
[ -f "$f" ] || { echo "No such schema \"$2\"" >&2; exit 1; }
cat "$f"
STUB
    printf '#!/bin/bash\nexit 0\n' > "$BATS_TEST_TMPDIR/bin/dconf"
    chmod +x "$BATS_TEST_TMPDIR/bin/"*
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
    printf '%s\n' \
        "org.gnome.settings-daemon.plugins.media-keys screensaver ['<Super>l']" \
        "org.gnome.settings-daemon.plugins.media-keys custom-keybindings ['/x/custom4/']" \
        > "$LISTINGS/org.gnome.settings-daemon.plugins.media-keys"
}

# verify? yes; continue despite a conflict? no
run_verify() {
    run bash "$SCRIPT" <<< $'y\nn'
}

@test "Ptyxis copy/paste on Ctrl+Shift+C/V no longer collides with copy-path" {
    printf '%s\n' \
        "$PTYXIS copy-clipboard '<ctrl><shift>c'" \
        "$PTYXIS paste-clipboard '<ctrl><shift>v'" > "$LISTINGS/$PTYXIS"
    run_verify
    [ "$status" -eq 0 ]
    [[ "$output" == *"All keybindings are available"* ]]
}

@test "a Ptyxis shortcut holding one of our keys is reported as a conflict" {
    printf '%s\n' \
        "$PTYXIS close-tab '<ctrl><shift>w'" \
        "$PTYXIS copy-clipboard '<shift><super>C'" > "$LISTINGS/$PTYXIS"
    run_verify
    [ "$status" -eq 1 ]
    [[ "$output" == *"Conflict found in terminal shortcut: $PTYXIS copy-clipboard"* ]]
    [[ "$output" == *"Aborting due to keybinding conflicts."* ]]
}

@test "a GNOME Terminal legacy keybinding (<Control> spelling) is a conflict" {
    printf '%s\n' "x paste '<Control><Shift>Escape'" > "$LISTINGS/$LEGACY"
    run_verify
    [ "$status" -eq 1 ]
    [[ "$output" == *"Conflict found in terminal shortcut: x paste"* ]]
}

@test "a media-keys array value holding one of our keys is still a conflict" {
    printf '%s\n' \
        "org.gnome.settings-daemon.plugins.media-keys help ['<Super>j', '<Super>F1']" \
        >> "$LISTINGS/org.gnome.settings-daemon.plugins.media-keys"
    run_verify
    [ "$status" -eq 1 ]
    [[ "$output" == *"Conflict found in default keybinding:"*"help"* ]]
}

@test "absent terminal schemas are skipped, not reported" {
    run_verify
    [ "$status" -eq 0 ]
    [[ "$output" == *"All keybindings are available"* ]]
    [[ "$output" != *"No such schema"* ]]
}
