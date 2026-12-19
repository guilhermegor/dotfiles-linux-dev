#!/usr/bin/env bats
#
# distro_config/install_coding_lib/databases.sh (#1253): pgAdmin suite fallback, honest success
# for pgAdmin4 and DBeaver, adminpack only when offered. curl, gpg, sudo, dpkg-query and snap
# are stubs: no network, no root, nothing installed.

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    TMP="$(mktemp -d)"
    export TMP LOG_FILE="$TMP/log" OS_RELEASE_FILE="$TMP/os-release"
    export SUITES="" AVAILABLE_EXT="" INSTALL_LANDS=1
    unset DRY_RUN
    : > "$LOG_FILE"
    : > "$TMP/sudo.log"
    mkdir -p "$TMP/bin"

    # A Release probe answers 200 for suites listed in $SUITES, 000 when $OFFLINE=1, else 404.
    # A key download always succeeds.
    cat > "$TMP/bin/curl" <<'STUB'
#!/bin/bash
url="${!#}"
for a in "$@"; do
    case "$a" in http*) url="$a" ;; esac
done
if [[ "$url" == */Release ]]; then
    dist="${url%/Release}"; dist="${dist##*/dists/}"
    base="${url%/dists/*}"
    name="$dist"; [ "$dist" = pgadmin4 ] && name="${base##*/}"
    echo "$name" >> "$TMP/probes"
    [ "${OFFLINE:-0}" = 1 ] && { printf 000; exit 6; }
    [[ " $SUITES " == *" $name "* ]] && printf 200 || printf 404
    exit 0
fi
while [ $# -gt 0 ]; do [ "$1" = -o ] && echo key > "$2"; shift; done
exit 0
STUB
    cat > "$TMP/bin/gpg" <<'STUB'
#!/bin/bash
while [ $# -gt 0 ]; do [ "$1" = -o ] && echo bin > "$2"; shift; done
STUB
    # Never runs its arguments: records them and fakes the effects the tests look at.
    cat > "$TMP/bin/sudo" <<'STUB'
#!/bin/bash
echo "$*" >> "$TMP/sudo.log"
case "$*" in
    "tee /etc/apt/sources.list.d/pgadmin4.list") cat > "$TMP/pgadmin4.list" ;;
    "tee /etc/apt/sources.list.d/pgdg.list") cat > "$TMP/pgdg.list" ;;
    "rm -f "*) rm -f "${*:3}" ;;
    "apt update") exit "${APT_UPDATE_RC:-0}" ;;
    "apt-get install"*|"snap install"*)
        [ "$INSTALL_LANDS" = 1 ] && touch "$TMP/landed"
        exit "${INSTALL_RC:-0}" ;;
    *pg_available_extensions*) [ "${PSQL_RC:-0}" = 0 ] || exit "$PSQL_RC"; echo "$AVAILABLE_EXT" ;;
esac
exit 0
STUB
    cat > "$TMP/bin/dpkg-query" <<'STUB'
#!/bin/bash
[ -e "$TMP/landed" ] && printf 'install ok installed'
STUB
    cat > "$TMP/bin/snap" <<'STUB'
#!/bin/bash
[ "$*" = "list dbeaver-ce" ] && [ -e "$TMP/landed" ]
STUB
    chmod +x "$TMP/bin/"*
    export PATH="$TMP/bin:$PATH"

    # shellcheck source=../distro_config/install_lib/_common.sh
    source "$REPO_ROOT/distro_config/install_lib/_common.sh"
    # shellcheck source=../distro_config/install_coding_lib/databases.sh
    source "$REPO_ROOT/distro_config/install_coding_lib/databases.sh"
    PACKAGE_MANAGER=apt
    INSTALL_CMD="sudo apt-get install -y"
    printf 'ID=ubuntu\nVERSION_CODENAME=questing\nUBUNTU_CODENAME=questing\n' > "$OS_RELEASE_FILE"
}

teardown() {
    rm -rf "$TMP"
}

@test "pgadmin: the release's own suite is used when it exists" {
    SUITES="questing resolute" run install_pgadmin
    [ "$status" -eq 0 ]
    [[ "$(cat "$TMP/pgadmin4.list")" == "deb "*"/apt/questing pgadmin4 main" ]]
    [[ "$output" != *"has no suite"* ]]
    [[ "$output" == *"pgAdmin4 installed"* ]]
}

@test "pgadmin: a 404 suite falls back to the newest LTS and says so" {
    SUITES="resolute noble jammy" run install_pgadmin
    [ "$status" -eq 0 ]
    [[ "$(cat "$TMP/pgadmin4.list")" == "deb "*"/apt/resolute pgadmin4 main" ]]
    [[ "$output" == *"no suite for 'questing', using 'resolute'"* ]]
}

@test "pgadmin: the fallback skips an LTS the vendor does not publish" {
    SUITES="noble jammy" run install_pgadmin
    [ "$status" -eq 0 ]
    [[ "$(cat "$TMP/pgadmin4.list")" == *"/apt/noble pgadmin4 main" ]]
}

@test "pgadmin: a re-run replaces a dead source" {
    echo "deb https://example.test/apt/questing pgadmin4 main" > "$TMP/pgadmin4.list"
    SUITES="resolute" run install_pgadmin
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$TMP/pgadmin4.list")" -eq 1 ]
    [[ "$(cat "$TMP/pgadmin4.list")" != *questing* ]]
}

@test "pgadmin: no reachable suite fails and writes nothing" {
    run install_pgadmin
    [ "$status" -eq 1 ]
    [ ! -s "$TMP/sudo.log" ]
    [ "$(paste -sd' ' "$TMP/probes")" = "questing resolute noble jammy" ]
    [[ "$output" != *"pgAdmin4 installed"* ]]
}

@test "pgadmin: Debian falls back to Debian suites only" {
    printf 'ID=debian\nVERSION_CODENAME=forky\n' > "$OS_RELEASE_FILE"
    UBUNTU_CODENAME=forky SUITES="resolute trixie bookworm" run install_pgadmin
    [ "$status" -eq 0 ]
    [[ "$(cat "$TMP/pgadmin4.list")" == *"/apt/trixie pgadmin4 main" ]]
}

@test "pgadmin: a derivative uses its Ubuntu base, not its own codename" {
    printf 'ID=linuxmint\nVERSION_CODENAME=xia\nUBUNTU_CODENAME=noble\n' > "$OS_RELEASE_FILE"
    SUITES="resolute noble" run install_pgadmin
    [ "$status" -eq 0 ]
    [[ "$(cat "$TMP/pgadmin4.list")" == *"/apt/noble pgadmin4 main" ]]
}

@test "pgadmin: a failed install is not reported as success" {
    SUITES="resolute" INSTALL_LANDS=0 INSTALL_RC=100 run install_pgadmin
    [ "$status" -ne 0 ]
    [[ "$output" == *"pgAdmin4 was not installed"* ]]
    [[ "$output" != *"pgAdmin4 installed"* ]]
}

@test "pgadmin: exit 0 without the package is not success either" {
    SUITES="resolute" INSTALL_LANDS=0 run install_pgadmin
    [ "$status" -ne 0 ]
    [[ "$output" != *"pgAdmin4 installed"* ]]
}

@test "pgadmin: an unrelated apt update error does not stop the install" {
    SUITES="resolute" APT_UPDATE_RC=100 run install_pgadmin
    [ "$status" -eq 0 ]
    [[ "$output" == *"apt update reported errors"* ]]
}

@test "pgadmin: a failed step reaches the failure summary" {
    run_install install_pgadmin pgAdmin4
    [ "${INSTALL_FAILURES[*]}" = pgAdmin4 ]
}

@test "pgadmin: DRY_RUN calls no sudo and claims no success" {
    INSTALL_CMD="run_or_echo $INSTALL_CMD"
    SUITES="resolute" DRY_RUN=1 run install_pgadmin
    [ "$status" -eq 0 ]
    [ ! -s "$TMP/sudo.log" ]
    [[ "$output" != *"pgAdmin4 installed"* ]]
}

@test "adminpack: skipped with an info line when the server does not offer it" {
    run _create_adminpack
    [ "$status" -eq 0 ]
    [[ "$output" == *"not offered"* ]]
    [[ "$output" != *"Could not"* ]]
    [[ "$(cat "$TMP/sudo.log")" != *"CREATE EXTENSION"* ]]
}

@test "adminpack: created when the server offers it" {
    AVAILABLE_EXT=1 run _create_adminpack
    [ "$status" -eq 0 ]
    [[ "$(cat "$TMP/sudo.log")" == *"CREATE EXTENSION IF NOT EXISTS adminpack"* ]]
    [[ "$output" == *"adminpack extension installed"* ]]
}

@test "adminpack: an unreachable server is a warning, not 'not offered'" {
    PSQL_RC=2 run _create_adminpack
    [ "$status" -eq 0 ]
    [[ "$output" == *"Could not query"* ]]
    [[ "$(cat "$TMP/sudo.log")" != *"CREATE EXTENSION"* ]]
}

@test "dbeaver: success only when the snap is listed afterwards" {
    run install_dbeaver
    [ "$status" -eq 0 ]
    [[ "$output" == *"DBeaver installed"* ]]
}

@test "dbeaver: a failed snap install is not reported as success" {
    INSTALL_LANDS=0 INSTALL_RC=1 run install_dbeaver
    [ "$status" -eq 1 ]
    [[ "$output" != *"DBeaver installed"* ]]
}

@test "dbeaver: an installed snap is left alone" {
    touch "$TMP/landed"
    run install_dbeaver
    [ "$status" -eq 0 ]
    [ ! -s "$TMP/sudo.log" ]
}

# --- install_postgresql (#1275) ---------------------------------------------------------------

_pg_setup() {
    command_exists() { [ "$1" != psql ] && command -v "$1" &>/dev/null; }
    _create_adminpack() { :; }
    INSTALL_CMD="sudo apt-get install -y"
}

@test "postgresql: success only when the server package is installed afterwards" {
    _pg_setup
    run install_postgresql
    [ "$status" -eq 0 ]
    [[ "$output" == *"PostgreSQL installed"* ]]
}

@test "postgresql: a failed install is not reported as success" {
    _pg_setup
    INSTALL_LANDS=0 INSTALL_RC=100 run install_postgresql
    [ "$status" -ne 0 ]
    [[ "$output" == *"PostgreSQL was not installed"* ]]
    [[ "$output" != *"PostgreSQL installed"* ]]
}

@test "postgresql: exit 0 without the package is not success either" {
    _pg_setup
    INSTALL_LANDS=0 run install_postgresql
    [ "$status" -ne 0 ]
    [[ "$output" != *"PostgreSQL installed"* ]]
}

@test "postgresql: a failed step reaches the failure summary" {
    _pg_setup
    INSTALL_LANDS=0 INSTALL_RC=100 run_install install_postgresql PostgreSQL
    [ "${INSTALL_FAILURES[*]}" = PostgreSQL ]
}

@test "postgresql: a 404 PGDG suite writes no source and installs the distribution's" {
    _pg_setup
    SUITES="" run install_postgresql
    [ "$status" -eq 0 ]
    [ ! -e "$TMP/pgdg.list" ]
    [[ "$output" == *"PGDG has no suite 'questing-pgdg'"* ]]
    grep -q "apt-get install -y postgresql postgresql-contrib" "$TMP/sudo.log"
}

@test "postgresql: an existing PGDG suite is written" {
    _pg_setup
    SUITES="questing-pgdg" run install_postgresql
    [ "$status" -eq 0 ]
    [[ "$(cat "$TMP/pgdg.list")" == "deb "*"/pub/repos/apt questing-pgdg main" ]]
}

@test "postgresql: an offline probe writes no source" {
    _pg_setup
    OFFLINE=1 run install_postgresql
    [ "$status" -eq 0 ]
    [ ! -e "$TMP/pgdg.list" ]
}

@test "postgresql: a re-run removes a dead pgdg.list it wrote" {
    export APT_SOURCES_DIR="$TMP/sources"; mkdir -p "$APT_SOURCES_DIR"
    echo "deb [signed-by=/k.asc] https://apt.postgresql.org/pub/repos/apt questing-pgdg main" \
        > "$APT_SOURCES_DIR/pgdg.list"
    _pg_setup
    SUITES="" run install_postgresql
    [ "$status" -eq 0 ]
    [ ! -e "$APT_SOURCES_DIR/pgdg.list" ]
    [[ "$output" == *"Removing dead apt source"* ]]
}
