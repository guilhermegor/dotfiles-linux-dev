#!/usr/bin/env bats
#
# #1256: Miro has no Linux package, so install_miro writes a Chrome PWA entry and
# ubuntu_workspace.sh places it (or a Chrome-made Miro shortcut) in Planning.
# HOME is a temp dir and every external command is stubbed: no network, no root.
#
# Run locally: bats tests/install_miro_pwa.bats

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    TMP="$(mktemp -d)"
    export HOME="$TMP/home" LOG_FILE="$TMP/log" CALLS="$TMP/calls.log"
    APPS="$HOME/.local/share/applications"
    mkdir -p "$APPS" "$TMP/bin"
    : > "$CALLS"
    export PATH="$TMP/bin:$PATH"

    local cmd
    for cmd in sudo snap flatpak yay gtk-update-icon-cache update-desktop-database; do
        _stub "$cmd" "echo \"$cmd \$*\" >> \"\$CALLS\""
    done
    _stub google-chrome 'exit 0'
}

teardown() {
    rm -rf "$TMP"
}

_stub() {
    printf '#!/bin/bash\n%s\n' "$2" > "$TMP/bin/$1"
    chmod +x "$TMP/bin/$1"
}

load_installers() {
    # shellcheck source=../distro_config/install_lib/_common.sh
    source "$REPO_ROOT/distro_config/install_lib/_common.sh"
    # shellcheck source=../distro_config/install_lib/productivity.sh
    source "$REPO_ROOT/distro_config/install_lib/productivity.sh"
}

# Dry-run the folder pass with stubbed reads; leaves the Planning apps in $planning.
run_folders() {
    export DRY_RUN=1
    gsettings() { [ "$1" = "get" ] && echo "''"; return 0; }
    dconf() { return 0; }
    export -f gsettings dconf
    # shellcheck source=../distro_config/ubuntu_workspace.sh
    source "$REPO_ROOT/distro_config/ubuntu_workspace.sh"
    run organize_app_folders
    [ "$status" -eq 0 ]
    planning=$(grep -oE "folders/Planning/ apps \[[^]]*\]" <<< "$output" || true)
}

@test "install_miro writes a Chrome PWA entry with its icon" {
    load_installers
    run install_miro
    [ "$status" -eq 0 ]
    grep -qx 'Exec=google-chrome --app=https://miro.com/app/' "$APPS/miro.desktop"
    grep -qx 'Name=Miro' "$APPS/miro.desktop"
    grep -qx 'Icon=miro' "$APPS/miro.desktop"
    grep -qx 'Categories=Office;ProjectManagement;' "$APPS/miro.desktop"
    cmp "$REPO_ROOT/assets/miro_app.png" "$HOME/.local/share/icons/hicolor/128x128/apps/miro.png"
}

@test "install_miro calls no package manager" {
    load_installers
    run install_miro
    [ "$status" -eq 0 ]
    run grep -E '^(sudo|snap|flatpak|yay) ' "$CALLS"
    [ "$status" -eq 1 ]
}

@test "install_miro fails and writes nothing without Chrome" {
    load_installers
    command_exists() { [ "$1" != google-chrome ]; }
    run install_miro
    [ "$status" -eq 1 ]
    [ ! -e "$APPS/miro.desktop" ]
}

@test "assets/miro_app.png is a 128px square PNG" {
    local png="$REPO_ROOT/assets/miro_app.png"
    [ "$(head -c 8 "$png" | od -An -tx1 | tr -d ' \n')" = "89504e470d0a1a0a" ]
    [ "$(od -An -tu1 -j16 -N8 "$png" | tr -s ' ' | sed 's/^ //')" = "0 0 0 128 0 0 0 128" ]
}

@test "miro.desktop is placed in Planning exactly once" {
    : > "$APPS/miro.desktop"
    run_folders
    [ "$(grep -o "'miro.desktop'" <<< "$planning" | wc -l)" -eq 1 ]
}

@test "a Chrome-made Miro shortcut is placed in Planning, other ones are not" {
    printf '[Desktop Entry]\nName=Miro\n' > "$APPS/chrome-aaaa-Default.desktop"
    printf '[Desktop Entry]\nName=Casimiro\n' > "$APPS/chrome-bbbb-Default.desktop"
    run_folders
    [[ "$planning" == *"'chrome-aaaa-Default.desktop'"* ]]
    [[ "$planning" != *"chrome-bbbb-Default.desktop"* ]]
}

@test "the folder pass prints no Miro warning when Miro is absent" {
    run_folders
    [[ "$output" != *"Miro Snap"* ]]
    [[ "$output" != *"Miro Chrome app"* ]]
}
