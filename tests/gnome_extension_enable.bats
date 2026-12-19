#!/usr/bin/env bats
#
# lib/gnome_extensions.sh (#1225): on Wayland an extension installed in the same
# session is unknown to the running shell, so it is enabled by adding its uuid to
# org.gnome.shell enabled-extensions. gsettings and gnome-extensions are stubs:
# gsettings keeps its keys in files under $TMP, nothing touches the real dconf.
#
# Run locally: bats tests/gnome_extension_enable.bats

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    TMP="$BATS_TEST_TMPDIR"
    export HOME="$TMP/home" CALLS="$TMP/calls.log" KEYS="$TMP/keys"
    export GNOME_EXTENSIONS_USER_DIR="$TMP/user-ext" GNOME_EXTENSIONS_SYSTEM_DIR="$TMP/system-ext"
    mkdir -p "$HOME" "$KEYS" "$TMP/bin" "$GNOME_EXTENSIONS_USER_DIR" "$GNOME_EXTENSIONS_SYSTEM_DIR"
    : > "$CALLS"
    cat > "$TMP/bin/gsettings" <<'STUB'
#!/bin/bash
echo "gsettings $*" >> "$CALLS"
case "$1" in
    get) cat "$KEYS/$3" 2>/dev/null || echo "@as []" ;;
    set) printf '%s\n' "$4" > "$KEYS/$3" ;;
esac
exit "${GSETTINGS_RC:-0}"
STUB
    # gnome-extensions: `list` prints $SHELL_KNOWS (what the running shell has scanned).
    cat > "$TMP/bin/gnome-extensions" <<'STUB'
#!/bin/bash
echo "gnome-extensions $*" >> "$CALLS"
[ "$1" = list ] && printf '%s\n' ${SHELL_KNOWS:-}
exit 0
STUB
    chmod +x "$TMP/bin/"*
    export PATH="$TMP/bin:$PATH"

    # shellcheck source=../lib/common.sh
    source "$REPO_ROOT/lib/common.sh"
    # shellcheck source=../lib/gnome_extensions.sh
    source "$REPO_ROOT/lib/gnome_extensions.sh"
}

enabled() {
    cat "$KEYS/enabled-extensions"
}

@test "adds the uuid once and keeps the existing entries" {
    echo "['ding@rastersoft.com', 'ubuntu-dock@ubuntu.com']" > "$KEYS/enabled-extensions"
    gnome_extension_add_to_enabled "Vitals@CoreCoding.com"
    [ "$(enabled)" = "['ding@rastersoft.com', 'ubuntu-dock@ubuntu.com', 'Vitals@CoreCoding.com']" ]
}

@test "never duplicates an uuid already listed" {
    echo "['ding@rastersoft.com', 'Vitals@CoreCoding.com']" > "$KEYS/enabled-extensions"
    gnome_extension_add_to_enabled "Vitals@CoreCoding.com"
    gnome_extension_add_to_enabled "Vitals@CoreCoding.com"
    [ "$(enabled)" = "['ding@rastersoft.com', 'Vitals@CoreCoding.com']" ]
    run grep -c 'set org.gnome.shell enabled-extensions' "$CALLS"
    [ "$output" = "0" ]
}

@test "starts from the empty @as [] form" {
    gnome_extension_add_to_enabled "gsconnect@andyholmes.github.io"
    [ "$(enabled)" = "['gsconnect@andyholmes.github.io']" ]
}

@test "drops the uuid from disabled-extensions, keeping the others" {
    echo "['a@x', 'Vitals@CoreCoding.com']" > "$KEYS/disabled-extensions"
    gnome_extension_add_to_enabled "Vitals@CoreCoding.com"
    [ "$(cat "$KEYS/disabled-extensions")" = "['a@x']" ]
}

@test "installed is detected by the user extension dir" {
    mkdir "$GNOME_EXTENSIONS_USER_DIR/claudestatus-bar@dotfiles-dev"
    gnome_extension_installed "claudestatus-bar@dotfiles-dev"
}

@test "installed is detected by the system extension dir" {
    mkdir "$GNOME_EXTENSIONS_SYSTEM_DIR/gsconnect@andyholmes.github.io"
    gnome_extension_installed "gsconnect@andyholmes.github.io"
}

@test "an absent extension dir is not installed" {
    run gnome_extension_installed "Vitals@CoreCoding.com"
    [ "$status" -ne 0 ]
}

@test "enable on an extension the shell has not scanned: gsettings, success, one log-out note" {
    mkdir "$GNOME_EXTENSIONS_USER_DIR/Vitals@CoreCoding.com"
    echo "['ding@rastersoft.com']" > "$KEYS/enabled-extensions"
    run gnome_extension_enable "Vitals@CoreCoding.com" "Vitals"
    [ "$status" -eq 0 ]
    [ "$(enabled)" = "['ding@rastersoft.com', 'Vitals@CoreCoding.com']" ]
    run grep -c 'gnome-extensions enable' "$CALLS"
    [ "$output" = "0" ]
}

@test "the pending-login note is printed exactly once" {
    mkdir "$GNOME_EXTENSIONS_USER_DIR/Vitals@CoreCoding.com"
    run gnome_extension_enable "Vitals@CoreCoding.com" "Vitals"
    [ "$(grep -c 'Log out and back in' <<< "$output")" -eq 1 ]
    [[ "$output" != *"not installed"* ]]
}

@test "enable on an extension the shell knows uses gnome-extensions enable, no log-out note" {
    mkdir "$GNOME_EXTENSIONS_SYSTEM_DIR/gsconnect@andyholmes.github.io"
    SHELL_KNOWS="gsconnect@andyholmes.github.io" run gnome_extension_enable "gsconnect@andyholmes.github.io" "GSConnect"
    [ "$status" -eq 0 ]
    grep -qx 'gnome-extensions enable gsconnect@andyholmes.github.io' "$CALLS"
    [[ "$output" != *"Log out"* ]]
}

@test "enable fails when the extension dir is absent, without touching gsettings" {
    run gnome_extension_enable "Vitals@CoreCoding.com" "Vitals"
    [ "$status" -ne 0 ]
    [[ "$output" == *"not installed"* ]]
    run grep -c '^gsettings set' "$CALLS"
    [ "$output" = "0" ]
}

@test "enable fails when gsettings cannot write the key" {
    mkdir "$GNOME_EXTENSIONS_USER_DIR/Vitals@CoreCoding.com"
    GSETTINGS_RC=1 run gnome_extension_enable "Vitals@CoreCoding.com" "Vitals"
    [ "$status" -ne 0 ]
}

@test "DRY_RUN=1 queries and writes nothing" {
    DRY_RUN=1 run gnome_extension_enable "Vitals@CoreCoding.com" "Vitals"
    [ "$status" -eq 0 ]
    [ ! -s "$CALLS" ]
    [[ "$output" == *"[dry-run] gnome-extensions enable Vitals@CoreCoding.com"* ]]
}

@test "configure_dim_calendar_events: installed but unscanned is enabled, not a false failure" {
    mkdir "$GNOME_EXTENSIONS_USER_DIR/dim-completed-calendar-events@marcinjahn.com"
    # shellcheck source=../distro_config/ubuntu_workspace.sh
    source "$REPO_ROOT/distro_config/ubuntu_workspace.sh"
    run configure_dim_calendar_events
    [ "$status" -eq 0 ]
    grep -q "dim-completed-calendar-events@marcinjahn.com" "$KEYS/enabled-extensions"
    [[ "$output" == *"Log out and back in"* ]]
}

@test "configure_vitals: an installed Vitals (capital V uuid) is never reported as not installed" {
    mkdir "$GNOME_EXTENSIONS_SYSTEM_DIR/Vitals@CoreCoding.com"
    # shellcheck source=../distro_config/ubuntu_workspace.sh
    source "$REPO_ROOT/distro_config/ubuntu_workspace.sh"
    run configure_vitals
    [[ "$output" != *"not installed"* ]]
    grep -q "Vitals@CoreCoding.com" "$KEYS/enabled-extensions"
}

@test "install_vitals on an installed but unscanned extension succeeds" {
    mkdir "$GNOME_EXTENSIONS_USER_DIR/Vitals@CoreCoding.com"
    # shellcheck source=../distro_config/install_lib/_common.sh
    source "$REPO_ROOT/distro_config/install_lib/_common.sh"
    # shellcheck source=../distro_config/install_lib/system_utils.sh
    source "$REPO_ROOT/distro_config/install_lib/system_utils.sh"
    run install_vitals
    [ "$status" -eq 0 ]
    [[ "$output" == *"Log out and back in"* ]]
}

@test "install_dim_calendar_events on an installed but unscanned extension succeeds" {
    mkdir "$GNOME_EXTENSIONS_USER_DIR/dim-completed-calendar-events@marcinjahn.com"
    # shellcheck source=../distro_config/install_lib/_common.sh
    source "$REPO_ROOT/distro_config/install_lib/_common.sh"
    # shellcheck source=../distro_config/install_lib/system_utils.sh
    source "$REPO_ROOT/distro_config/install_lib/system_utils.sh"
    run install_dim_calendar_events
    [ "$status" -eq 0 ]
    grep -q "dim-completed-calendar-events@marcinjahn.com" "$KEYS/enabled-extensions"
}
