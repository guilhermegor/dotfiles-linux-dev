#!/usr/bin/env bats
#
# #1227: set_ubuntu_ui_interface must set a green-blue Yaru theme that is
# actually installed. Ubuntu 25.10 ships Yaru-prussiangreen and no
# Yaru-viridian; setting the absent viridian broke every icon on the desktop.
#
# Strategy: UW_THEME_ROOT points at a temp dir holding fake icons/ and themes/
# trees, and a PATH-stubbed `gsettings` lists keys from $IFACE_KEYS and logs
# every write to $GS_LOG, so no test reads /usr/share or touches live dconf.
#
# Run locally: bats tests/

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    STUBS="$(mktemp -d)"
    export UW_THEME_ROOT="$STUBS/share"
    mkdir -p "$UW_THEME_ROOT/icons" "$UW_THEME_ROOT/themes"
    export GS_LOG="$STUBS/gsettings.log"
    : > "$GS_LOG"
    cat > "$STUBS/gsettings" <<'S'
#!/bin/bash
case "$1" in
    list-keys) printf '%s\n' ${IFACE_KEYS:-} ;;
    set) echo "$*" >> "$GS_LOG" ;;
esac
exit 0
S
    chmod +x "$STUBS/gsettings"
    export PATH="$STUBS:$PATH"
    export IFACE_KEYS="gtk-theme icon-theme color-scheme accent-color"
    unset DRY_RUN

    # shellcheck source=../distro_config/ubuntu_workspace.sh
    source "$REPO_ROOT/distro_config/ubuntu_workspace.sh"
}

teardown() { rm -rf "$STUBS"; }

install_variant() {
    mkdir -p "$UW_THEME_ROOT/icons/$1" "$UW_THEME_ROOT/icons/$1-dark" \
        "$UW_THEME_ROOT/themes/$1" "$UW_THEME_ROOT/themes/$1-dark"
}

@test "25.10 layout (prussiangreen, no viridian): prussiangreen is set" {
    install_variant Yaru-prussiangreen
    install_variant Yaru-blue
    run set_ubuntu_ui_interface
    [ "$status" -eq 0 ]
    grep -qxF "set org.gnome.desktop.interface gtk-theme Yaru-prussiangreen-dark" "$GS_LOG"
    grep -qxF "set org.gnome.desktop.interface icon-theme Yaru-prussiangreen" "$GS_LOG"
    grep -qxF "set org.gnome.desktop.wm.preferences theme Yaru-prussiangreen-dark" "$GS_LOG"
    [[ "$output" == *"[✓]"*"Yaru-prussiangreen"* ]]
}

@test "older layout (viridian only): viridian is set" {
    install_variant Yaru-viridian
    run set_ubuntu_ui_interface
    [ "$status" -eq 0 ]
    grep -qxF "set org.gnome.desktop.interface gtk-theme Yaru-viridian-dark" "$GS_LOG"
    grep -qxF "set org.gnome.desktop.interface icon-theme Yaru-viridian" "$GS_LOG"
    grep -qxF "set org.gnome.desktop.wm.preferences theme Yaru-viridian-dark" "$GS_LOG"
}

@test "both installed: prussiangreen is preferred over viridian" {
    install_variant Yaru-viridian
    install_variant Yaru-prussiangreen
    run set_ubuntu_ui_interface
    [ "$status" -eq 0 ]
    grep -qxF "set org.gnome.desktop.interface icon-theme Yaru-prussiangreen" "$GS_LOG"
    run grep -q "viridian" "$GS_LOG"
    [ "$status" -ne 0 ]
}

@test "neither installed: no gsettings write and a warning instead of success" {
    install_variant Yaru-blue
    run set_ubuntu_ui_interface
    [ "$status" -eq 0 ]
    [ ! -s "$GS_LOG" ]
    [[ "$output" == *"[!]"*"No green-blue Yaru theme"* ]]
    [[ "$output" != *"[✓]"* ]]
}

@test "icon theme without its -dark GTK theme does not count as installed" {
    mkdir -p "$UW_THEME_ROOT/icons/Yaru-prussiangreen"
    run set_ubuntu_ui_interface
    [ "$status" -eq 0 ]
    [ ! -s "$GS_LOG" ]
}

@test "accent-color key present: accent-color is set to teal" {
    install_variant Yaru-prussiangreen
    run set_ubuntu_ui_interface
    [ "$status" -eq 0 ]
    grep -qxF "set org.gnome.desktop.interface accent-color teal" "$GS_LOG"
}

@test "accent-color key absent (pre-GNOME 47): accent-color is not written" {
    install_variant Yaru-viridian
    export IFACE_KEYS="gtk-theme icon-theme color-scheme"
    run set_ubuntu_ui_interface
    [ "$status" -eq 0 ]
    run grep -q "accent-color" "$GS_LOG"
    [ "$status" -ne 0 ]
}
