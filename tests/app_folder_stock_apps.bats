#!/usr/bin/env bats
#
# #1231: stock Ubuntu 25.10 (GNOME 49) apps sat loose in the app grid because
# no folder declared their ids. Each id is a static candidate of its folder,
# placed only when its .desktop exists. Reads are stubbed; DRY_RUN=1 routes
# every `gsettings set` to stdout.
#
# Run locally: bats tests/app_folder_stock_apps.bats

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    HOME="$(mktemp -d)"
    export HOME DRY_RUN=1
    mkdir -p "$HOME/.local/share/applications"

    gsettings() {
        [ "$1" = "get" ] && { echo "''"; return 0; }
        return 0
    }
    export -f gsettings
    dconf() { return 0; }
    export -f dconf

    # id<TAB>folder, as the issue's table assigns them.
    STOCK_APPS="org.gnome.Calendar.desktop	Planning
org.gnome.Snapshot.desktop	Media
org.gnome.Loupe.desktop	Media
org.gnome.Ptyxis.desktop	Code
org.gnome.Papers.desktop	Office
desktop-security-center_desktop-security-center.desktop	Seguranca
org.gnome.Sysprof.desktop	Monitoring
spotify_spotify.desktop	Media
notion-snap-reborn_notion-snap-reborn.desktop	Planning"

    # shellcheck source=../distro_config/ubuntu_workspace.sh
    source "$REPO_ROOT/distro_config/ubuntu_workspace.sh"
}

teardown() {
    rm -rf "$HOME"
}

folder_apps() {
    grep -oE "folders/$2/ apps \[[^]]*\]" <<< "$1"
}

installed_system_wide() {
    local dir
    for dir in /usr/share/applications /var/lib/snapd/desktop/applications \
               /var/lib/flatpak/exports/share/applications; do
        [ -f "$dir/$1" ] && return 0
    done
    return 1
}

@test "each stock app lands in its folder when its .desktop exists" {
    local id folder
    while IFS=$'\t' read -r id folder; do
        : > "$HOME/.local/share/applications/$id"
    done <<< "$STOCK_APPS"

    run organize_app_folders
    [ "$status" -eq 0 ]

    local bad=""
    while IFS=$'\t' read -r id folder; do
        [[ "$(folder_apps "$output" "$folder")" == *"'$id'"* ]] || bad+=" $id->$folder"
    done <<< "$STOCK_APPS"
    [ -z "$bad" ] || { echo "not placed:$bad"; return 1; }
}

@test "each stock app lands in exactly one folder" {
    local id folder
    while IFS=$'\t' read -r id folder; do
        : > "$HOME/.local/share/applications/$id"
    done <<< "$STOCK_APPS"

    run organize_app_folders
    [ "$status" -eq 0 ]

    local count bad=""
    while IFS=$'\t' read -r id folder; do
        count=$(grep -oE "folders/[A-Za-z]+/ apps \[[^]]*'$id'[^]]*\]" <<< "$output" | wc -l)
        [ "$count" -eq 1 ] || bad+=" $id($count)"
    done <<< "$STOCK_APPS"
    [ -z "$bad" ] || { echo "placed in 0 or 2+ folders:$bad"; return 1; }
}

# An id absent from every application dir is skipped without a warning. The
# system dirs are not writable from a test, so an id the host really has
# installed cannot be made absent and is left out of this check.
@test "an absent stock app is skipped silently" {
    local id folder checked=0 bad=""
    run organize_app_folders
    [ "$status" -eq 0 ]

    while IFS=$'\t' read -r id folder; do
        installed_system_wide "$id" && continue
        checked=$((checked + 1))
        [[ "$output" != *"$id"* ]] || bad+=" $id"
    done <<< "$STOCK_APPS"

    [ "$checked" -gt 0 ] || skip "every stock app is installed on this host"
    [ -z "$bad" ] || { echo "absent ids still written or reported:$bad"; return 1; }
}
