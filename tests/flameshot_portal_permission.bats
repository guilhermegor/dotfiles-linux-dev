#!/usr/bin/env bats
#
# Unit tests for grant_flameshot_portal_permission (distro_config/install_lib/system_utils.sh),
# issue #1284.
#
# Strategy: source the lib and stub `flatpak`, `command_exists` and the session variables, so
# no test ever writes to the real permission store.

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    # shellcheck source=../distro_config/install_lib/_common.sh
    source "$REPO_ROOT/distro_config/install_lib/_common.sh"
    # shellcheck source=../distro_config/install_lib/system_utils.sh
    source "$REPO_ROOT/distro_config/install_lib/system_utils.sh"

    export XDG_SESSION_TYPE=wayland
    export XDG_CURRENT_DESKTOP="ubuntu:GNOME"
    SET_LOG="$BATS_TEST_TMPDIR/set.log"
    STORE="$BATS_TEST_TMPDIR/store"
    : > "$SET_LOG"
    : > "$STORE"

    command_exists() { [ "$1" = "flatpak" ]; }
    # Models the permission store: `permissions` prints it, `permission-set` appends to it.
    flatpak() {
        case "$1" in
            permissions) cat "$STORE" ;;
            permission-set)
                echo "$*" >> "$SET_LOG"
                if [ -z "${STUB_SET_FAILS:-}" ]; then
                    printf 'screenshot\tscreenshot\t%s\tyes\t0x00\n' "$4" >> "$STORE"
                fi
                ;;
        esac
    }
}

@test "grants the permission on GNOME Wayland" {
    run grant_flameshot_portal_permission
    [ "$status" -eq 0 ]
    [[ "$output" == *"Granted Flameshot"* ]]
    grep -q "permission-set screenshot screenshot org.flameshot.Flameshot yes" "$SET_LOG"
}

@test "is idempotent: an existing grant is not rewritten" {
    printf 'screenshot\tscreenshot\torg.flameshot.Flameshot\tyes\t0x00\n' > "$STORE"
    run grant_flameshot_portal_permission
    [ "$status" -eq 0 ]
    [[ "$output" == *"already granted"* ]]
    [ ! -s "$SET_LOG" ]
}

@test "a denied entry is replaced by a grant" {
    printf 'screenshot\tscreenshot\torg.flameshot.Flameshot\tno\t0x00\n' > "$STORE"
    run grant_flameshot_portal_permission
    [ "$status" -eq 0 ]
    [ -s "$SET_LOG" ]
}

@test "skips on X11" {
    export XDG_SESSION_TYPE=x11
    run grant_flameshot_portal_permission
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ ! -s "$SET_LOG" ]
}

@test "skips on a non-GNOME Wayland desktop" {
    export XDG_CURRENT_DESKTOP="KDE"
    run grant_flameshot_portal_permission
    [ "$status" -eq 0 ]
    [ ! -s "$SET_LOG" ]
}

@test "prints the manual step when the grant does not stick" {
    export STUB_SET_FAILS=1
    run grant_flameshot_portal_permission
    [ "$status" -eq 0 ]
    [[ "$output" == *"run manually: flatpak permission-set screenshot screenshot org.flameshot.Flameshot yes"* ]]
}

@test "prints the manual step when flatpak is missing" {
    command_exists() { return 1; }
    run grant_flameshot_portal_permission
    [ "$status" -eq 0 ]
    [[ "$output" == *"flatpak not found"* ]]
    [ ! -s "$SET_LOG" ]
}
