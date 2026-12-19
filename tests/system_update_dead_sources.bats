#!/usr/bin/env bats
#
# remove_dead_toolkit_sources and update_system (#1277): a 404 toolkit source is removed before
# `apt update`, anything else is left alone, a failing third-party source is named and the
# upgrade still runs. curl and sudo are stubs: no network, no root, /etc/apt untouched.

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    TMP="$(mktemp -d)"
    export TMP LOG_FILE="$TMP/log" APT_SOURCES_DIR="$TMP/sources"
    unset DRY_RUN
    : > "$LOG_FILE"; : > "$TMP/sudo.log"
    mkdir -p "$TMP/bin" "$APT_SOURCES_DIR"

    cat > "$TMP/bin/curl" <<'STUB'
#!/bin/bash
url="${!#}"
[ "${OFFLINE:-0}" = 1 ] && { printf 000; exit 6; }
case "$url" in
    */questing-pgdg/Release|*/questing/dists/pgadmin4/Release) printf "${PROBE_CODE:-404}" ;;
    *) printf 200 ;;
esac
STUB
    cat > "$TMP/bin/sudo" <<'STUB'
#!/bin/bash
echo "$*" >> "$TMP/sudo.log"
case "$*" in
    "rm -f "*) rm -f "${*:3}" ;;
    "apt update") echo "${APT_UPDATE_OUT:-}"; exit "${APT_UPDATE_RC:-0}" ;;
esac
exit 0
STUB
    chmod +x "$TMP/bin/"*
    export PATH="$TMP/bin:$PATH"

    # shellcheck source=../distro_config/install_lib/_common.sh
    source "$REPO_ROOT/distro_config/install_lib/_common.sh"
    PACKAGE_MANAGER=apt
    UPDATE_CMD="sudo apt update"
    UPGRADE_CMD="sudo apt upgrade -y"
    # shellcheck disable=SC1091
    source <(sed -n '/^update_system() {/,/^}/p' "$REPO_ROOT/distro_config/install_programs.sh")

    echo "deb [signed-by=/k] https://apt.postgresql.org/pub/repos/apt questing-pgdg main" \
        > "$APT_SOURCES_DIR/pgdg.list"
    echo "deb [signed-by=/k] https://ftp.postgresql.org/pub/pgadmin/pgadmin4/apt/questing pgadmin4 main" \
        > "$APT_SOURCES_DIR/pgadmin4.list"
    echo "deb https://apt.postgresql.org/pub/repos/apt questing-pgdg main" \
        > "$APT_SOURCES_DIR/foreign.list"
}

teardown() {
    rm -rf "$TMP"
}

@test "dead sources: 404 toolkit sources are removed, a foreign one is untouched" {
    run remove_dead_toolkit_sources
    [ "$status" -eq 0 ]
    [ ! -e "$APT_SOURCES_DIR/pgdg.list" ]
    [ ! -e "$APT_SOURCES_DIR/pgadmin4.list" ]
    [ -e "$APT_SOURCES_DIR/foreign.list" ]
}

@test "dead sources: an offline probe removes nothing" {
    OFFLINE=1 run remove_dead_toolkit_sources
    [ "$status" -eq 0 ]
    [ -e "$APT_SOURCES_DIR/pgdg.list" ]
    [ -e "$APT_SOURCES_DIR/pgadmin4.list" ]
}

@test "dead sources: a non-404 error removes nothing" {
    PROBE_CODE=503 run remove_dead_toolkit_sources
    [ "$status" -eq 0 ]
    [ -e "$APT_SOURCES_DIR/pgdg.list" ]
}

@test "dead sources: a live source is kept" {
    PROBE_CODE=200 run remove_dead_toolkit_sources
    [ -e "$APT_SOURCES_DIR/pgdg.list" ]
    [ -e "$APT_SOURCES_DIR/pgadmin4.list" ]
}

@test "update_system: removes dead sources before apt update" {
    run update_system
    [ "$status" -eq 0 ]
    [ ! -e "$APT_SOURCES_DIR/pgdg.list" ]
    [[ "$(grep -n 'rm -f' "$TMP/sudo.log" | head -1 | cut -d: -f1)" -lt \
        "$(grep -n 'apt update' "$TMP/sudo.log" | head -1 | cut -d: -f1)" ]]
}

@test "update_system: a failing source is named and the upgrade still runs" {
    PROBE_CODE=200 APT_UPDATE_RC=100 APT_UPDATE_OUT="Err:5 https://example.org/apt stable InRelease" \
        run update_system
    [ "$status" -eq 0 ]
    [[ "$output" == *"Failing source: Err:5 https://example.org/apt"* ]]
    grep -q "apt upgrade -y" "$TMP/sudo.log"
}
