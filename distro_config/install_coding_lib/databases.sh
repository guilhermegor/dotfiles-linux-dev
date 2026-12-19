#!/bin/bash
#
# distro_config/install_coding_lib/databases.sh
#
# Database engines + clients. Sourced by install_coding.sh.

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    echo "databases.sh is meant to be sourced, not executed." >&2
    exit 1
fi

PGDG_REPO_URL="https://apt.postgresql.org/pub/repos/apt"
PGADMIN_REPO_URL="https://ftp.postgresql.org/pub/pgadmin/pgadmin4/apt"
# Fallback suites, newest first. Prepend the next LTS / stable when the vendor publishes it.
PGADMIN_UBUNTU_SUITES=(resolute noble jammy)
PGADMIN_DEBIAN_SUITES=(trixie bookworm)

# PostgreSQL 17 removed adminpack, so create it only when the server offers it (#1253).
# $LOG_FILE lives under $HOME (user-owned), so the user shell opens the redirects
# correctly even though the commands run under sudo -u postgres.
# shellcheck disable=SC2024
_create_adminpack() {
    local available

    if [ "${DRY_RUN:-0}" = "1" ]; then
        print_status "info" "[dry-run] would create the adminpack extension if the server offers it"
        return 0
    fi

    if ! available="$(sudo -u postgres psql -tAc \
        "SELECT 1 FROM pg_available_extensions WHERE name = 'adminpack'" 2>> "$LOG_FILE")"; then
        print_status "warning" "Could not query PostgreSQL extensions, adminpack not checked"
        return 0
    fi

    if [ "$available" != "1" ]; then
        print_status "info" "adminpack is not offered by this PostgreSQL version, skipping"
        return 0
    fi

    print_status "info" "Installing adminpack extension..."
    if sudo -u postgres psql -c "CREATE EXTENSION IF NOT EXISTS adminpack;" &>> "$LOG_FILE"; then
        print_status "success" "adminpack extension installed"
    else
        print_status "warning" "Could not install adminpack extension (may need manual setup)"
    fi
}

# _install_postgres_server SERVER_PKG [PKG...] — install, then succeed only when SERVER_PKG
# (always the first argument) is in the package database. The manager's exit code alone lies in
# both directions (#632), so the database has the last word, as for pgAdmin4 and DBeaver (#1253).
_install_postgres_server() {
    if [ "${DRY_RUN:-0}" = "1" ]; then
        $INSTALL_CMD "$@"
        return 0
    fi
    if ! install_packages_verified "$@" || ! package_landed "$1"; then
        print_status "error" "PostgreSQL was not installed ($1 is missing)"
        return 1
    fi
}

# Write the PGDG source only when its suite for this release exists. Without one, the
# distribution's own PostgreSQL is installed instead; another release's PGDG packages are never
# mixed in (#1277).
_add_pgdg_source() {
    local suite status
    suite="$(_pgadmin_base_release | cut -d' ' -f2)-pgdg"
    status=$(apt_release_status "$PGDG_REPO_URL" "$suite")
    if [ "$status" != "200" ]; then
        print_status "warning" "PGDG has no suite '$suite' (HTTP $status), using the distribution's PostgreSQL"
        return 0
    fi
    print_status "info" "Adding PostgreSQL repository..."
    run_or_echo sudo apt install -y curl ca-certificates
    run_or_echo sudo install -d /usr/share/postgresql-common/pgdg
    run_or_echo sudo curl -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc --fail https://www.postgresql.org/media/keys/ACCC4CF8.asc
    echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] $PGDG_REPO_URL $suite main" \
        | run_or_echo sudo tee /etc/apt/sources.list.d/pgdg.list > /dev/null
}

install_postgresql() {
    print_status "section" "POSTGRESQL"

    [ "$PACKAGE_MANAGER" = "apt" ] && remove_dead_toolkit_sources

    if command_exists psql; then
        print_status "info" "PostgreSQL already installed"
        # Installed from the vendor apt repo → its key can rotate under us (#353).
        if [ -f /etc/apt/sources.list.d/pgdg.list ]; then
            refresh_apt_keyring https://www.postgresql.org/media/keys/ACCC4CF8.asc \
                /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc || return 1
        fi
        return 0
    fi

    case "$PACKAGE_MANAGER" in
        apt)
            _add_pgdg_source
            print_status "info" "Installing PostgreSQL..."
            sudo apt update
            _install_postgres_server postgresql postgresql-contrib || return 1
            ;;
        dnf|yum)
            print_status "info" "Installing PostgreSQL..."
            _install_postgres_server postgresql-server postgresql-contrib || return 1

            if [ ! -d "/var/lib/pgsql/data/base" ]; then
                print_status "info" "Initializing PostgreSQL database..."
                run_or_echo sudo postgresql-setup --initdb
            fi

            run_or_echo sudo systemctl enable postgresql
            run_or_echo sudo systemctl start postgresql
            ;;
        pacman)
            print_status "info" "Installing PostgreSQL..."
            _install_postgres_server postgresql || return 1

            if [ ! -d "/var/lib/postgres/data" ]; then
                print_status "info" "Initializing PostgreSQL database..."
                sudo -u postgres initdb -D /var/lib/postgres/data
            fi

            run_or_echo sudo systemctl enable postgresql
            run_or_echo sudo systemctl start postgresql
            ;;
        zypper)
            print_status "info" "Installing PostgreSQL..."
            _install_postgres_server postgresql-server postgresql-contrib || return 1

            run_or_echo sudo systemctl enable postgresql
            run_or_echo sudo systemctl start postgresql
            ;;
    esac

    _create_adminpack

    print_status "warning" "PostgreSQL installed. You should set a password for the postgres user:"
    print_status "config" "Run: sudo -u postgres psql"
    print_status "config" "Then: ALTER USER postgres WITH PASSWORD 'your_password';"
    print_status "config" "Then: \\q to exit"

    print_status "success" "PostgreSQL installed"
}

# Print "<family> <codename>" of the Ubuntu/Debian release this system is based on.
# Mint and Pop!_OS name their base in UBUNTU_CODENAME, LMDE in DEBIAN_CODENAME.
_pgadmin_base_release() (
    unset ID VERSION_CODENAME UBUNTU_CODENAME DEBIAN_CODENAME
    # shellcheck source=/dev/null
    . "${OS_RELEASE_FILE:-/etc/os-release}" || exit 1
    if [ "$ID" = "ubuntu" ] || [ -n "$UBUNTU_CODENAME" ]; then
        echo "ubuntu ${UBUNTU_CODENAME:-$VERSION_CODENAME}"
    else
        echo "debian ${DEBIAN_CODENAME:-$VERSION_CODENAME}"
    fi
)

_pgadmin_suite_exists() {
    apt_release_exists "$PGADMIN_REPO_URL/$1" pgadmin4
}

# Print the suite to use: this release's own, else the newest fallback that exists.
_resolve_pgadmin_suite() {
    local family codename suite
    local fallbacks=("${PGADMIN_DEBIAN_SUITES[@]}")

    read -r family codename <<< "$(_pgadmin_base_release)"
    [ "$family" = "ubuntu" ] && fallbacks=("${PGADMIN_UBUNTU_SUITES[@]}")

    for suite in ${codename:+"$codename"} "${fallbacks[@]}"; do
        if _pgadmin_suite_exists "$suite"; then
            [ "$suite" = "$codename" ] \
                || print_status "warning" "pgAdmin has no suite for '$codename', using '$suite'" >&2
            echo "$suite"
            return 0
        fi
    done
    return 1
}

install_pgadmin() {
    local suite
    local keyring="/usr/share/keyrings/packages-pgadmin-org.gpg"

    print_status "section" "PGADMIN4"

    if [ "$PACKAGE_MANAGER" != "apt" ]; then
        print_status "error" "This step installs pgAdmin4 from the vendor apt repository only"
        return 1
    fi

    # Probe before writing: a source for a missing suite breaks every later apt update (#1253).
    if ! suite="$(_resolve_pgadmin_suite)"; then
        print_status "error" "No pgAdmin apt suite could be reached, repository not added"
        return 1
    fi

    print_status "info" "Adding pgAdmin repository (suite: $suite)..."
    # Compare-and-replace on every run, never "skip if present" (#353).
    refresh_apt_keyring https://www.pgadmin.org/static/packages_pgadmin_org.pub \
        "$keyring" --dearmor || return 1

    # Rewritten on every run, so a source left for a missing suite is repaired.
    if ! echo "deb [signed-by=$keyring] $PGADMIN_REPO_URL/$suite pgadmin4 main" \
        | run_or_echo sudo tee /etc/apt/sources.list.d/pgadmin4.list; then
        print_status "error" "Could not write the pgAdmin apt source"
        return 1
    fi

    run_or_echo sudo apt update \
        || print_status "warning" "apt update reported errors, trying the install anyway"

    print_status "info" "Installing pgAdmin4..."
    if [ "${DRY_RUN:-0}" = "1" ]; then
        $INSTALL_CMD pgadmin4
        return 0
    fi
    if ! install_packages_verified pgadmin4 || ! package_landed pgadmin4; then
        print_status "error" "pgAdmin4 was not installed"
        return 1
    fi

    print_status "success" "pgAdmin4 installed"

    print_status "warning" "To configure pgAdmin4 web mode, run:"
    print_status "config" "sudo /usr/pgadmin4/bin/setup-web.sh"
}

install_dbeaver() {
    print_status "section" "DBEAVER"

    if ! command_exists snap; then
        print_status "error" "snap not found. DBeaver requires snapd."
        return 1
    fi

    if snap list dbeaver-ce &> /dev/null; then
        print_status "info" "DBeaver already installed"
        return 0
    fi

    print_status "info" "Installing DBeaver Community Edition..."
    run_or_echo sudo snap install dbeaver-ce --classic \
        || print_status "warning" "snap install exited non-zero, checking the result"
    [ "${DRY_RUN:-0}" = "1" ] && return 0

    if ! snap list dbeaver-ce &> /dev/null; then
        print_status "error" "DBeaver was not installed"
        return 1
    fi

    print_status "success" "DBeaver installed"
}

install_sqlite() {
    print_status "section" "SQLITE"

    if command_exists sqlite3; then
        print_status "info" "SQLite already installed"
        return 0
    fi

    print_status "info" "Installing SQLite..."
    install_package "sqlite3" "sqlite3" "sqlite" "sqlite" || {
        print_status "error" "Failed to install SQLite"
        return 1
    }

    print_status "success" "SQLite installed"
}

INSTALL_REGISTRY+=(
    "install_postgresql:PostgreSQL::"
    "install_pgadmin:pgAdmin4:Data:pgadmin4.desktop"
    "install_dbeaver:DBeaver:Data:dbeaver-ce_dbeaver-ce.desktop"
    "install_sqlite:SQLite::"
)
