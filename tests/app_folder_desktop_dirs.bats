#!/usr/bin/env bats
#
# #1249: find_app_desktop_file (nested in organize_app_folders) must resolve a
# launcher that exists only in /usr/local/share/applications (where
# install_f3_qt writes f3-qt.desktop) or only in the per-user flatpak export
# dir. Before the fix f3-qt sat loose in the app grid and was listed under
# "Registry apps not placed".
#
# /usr/local is not writable from a test, so organize_app_folders is
# re-defined with that path pointed at a temp root (FAKE_ROOT). The per-user
# flatpak dir lives under $HOME, which is already a temp dir. Reads are
# stubbed; DRY_RUN=1 routes every `gsettings set` to stdout.
#
# Run locally: bats tests/app_folder_desktop_dirs.bats

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    HOME="$(mktemp -d)"
    FAKE_ROOT="$(mktemp -d)"
    export HOME FAKE_ROOT DRY_RUN=1

    gsettings() {
        [ "$1" = "get" ] && { echo "''"; return 0; }
        return 0
    }
    export -f gsettings
    dconf() { return 0; }
    export -f dconf

    # shellcheck source=../distro_config/ubuntu_workspace.sh
    source "$REPO_ROOT/distro_config/ubuntu_workspace.sh"

    eval "$(declare -f organize_app_folders \
        | sed "s#/usr/local/share/applications#${FAKE_ROOT}/usr/local/share/applications#g")"
    mkdir -p "$FAKE_ROOT/usr/local/share/applications"
}

teardown() {
    rm -rf "$HOME" "$FAKE_ROOT"
}

infra_apps() {
    grep -oE "folders/Infra/ apps \[[^]]*\]" <<< "$1"
}

@test "the /usr/local lookup really points at the stubbed root" {
    [[ "$(declare -f organize_app_folders)" == *"$FAKE_ROOT/usr/local/share/applications/\$app_name"* ]]
}

@test "a launcher only in /usr/local/share/applications is placed (f3-qt)" {
    : > "$FAKE_ROOT/usr/local/share/applications/f3-qt.desktop"

    run organize_app_folders
    [ "$status" -eq 0 ]
    [[ "$(infra_apps "$output")" == *"'f3-qt.desktop'"* ]]
    [[ "$output" != *"f3-qt.desktop (install_f3_qt -> Infra)"* ]]
}

@test "a launcher only in the per-user flatpak export dir is placed" {
    mkdir -p "$HOME/.local/share/flatpak/exports/share/applications"
    : > "$HOME/.local/share/flatpak/exports/share/applications/f3-qt.desktop"

    run organize_app_folders
    [ "$status" -eq 0 ]
    [[ "$(infra_apps "$output")" == *"'f3-qt.desktop'"* ]]
}

@test "a launcher in neither dir is reported as not placed" {
    local dir
    for dir in /usr/share/applications /var/lib/snapd/desktop/applications \
               /var/lib/flatpak/exports/share/applications; do
        if [ -f "$dir/f3-qt.desktop" ]; then
            skip "f3-qt.desktop is installed system-wide on this host"
        fi
    done

    run organize_app_folders
    [ "$status" -eq 0 ]
    [[ "$(infra_apps "$output")" != *"'f3-qt.desktop'"* ]]
    [[ "$output" == *"f3-qt.desktop (install_f3_qt -> Infra)"* ]]
}
