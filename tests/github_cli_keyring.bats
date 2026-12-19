#!/usr/bin/env bats
#
# refresh_github_cli_keyring (distro_config/install_coding_lib/vcs.sh): GitHub rotated the gh apt
# signing key (23F3D4EA75716059 expired 2026-09) and apt failed with EXPKEYSIG, because the
# keyring was only ever fetched on first install. curl and sudo are stubbed; no network, no root.

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    TMP="$(mktemp -d)"
    export LOG_FILE="$TMP/log" GITHUB_CLI_KEYRING="$TMP/keyring.gpg" SUDO_LOG="$TMP/sudo"
    mkdir -p "$TMP/bin"
    # curl stub: writes $PUBLISHED to the -o target, or fails when CURL_FAIL=1.
    cat > "$TMP/bin/curl" <<'STUB'
#!/bin/bash
[ "${CURL_FAIL:-0}" = 1 ] && exit 22
while [ $# -gt 0 ]; do [ "$1" = -o ] && { printf '%s' "$PUBLISHED" > "$2"; }; shift; done
STUB
    # sudo stub: records the call, then runs it unprivileged.
    printf '#!/bin/bash\necho "$*" >> "$SUDO_LOG"\n"$@"\n' > "$TMP/bin/sudo"
    chmod +x "$TMP/bin/curl" "$TMP/bin/sudo"
    export PATH="$TMP/bin:$PATH"
    source "$REPO_ROOT/distro_config/install_lib/_common.sh"
    source "$REPO_ROOT/distro_config/install_coding_lib/vcs.sh"
}

teardown() {
    rm -rf "$TMP"
}

@test "an unchanged published keyring is left alone" {
    printf 'same' > "$GITHUB_CLI_KEYRING"
    PUBLISHED=same run refresh_github_cli_keyring
    [ "$status" -eq 0 ]
    [ ! -e "$SUDO_LOG" ]
}

@test "a rotated published keyring replaces the installed one" {
    printf 'expired' > "$GITHUB_CLI_KEYRING"
    PUBLISHED=rotated run refresh_github_cli_keyring
    [ "$status" -eq 0 ]
    [ "$(cat "$GITHUB_CLI_KEYRING")" = rotated ]
}

@test "a failed download is a failure, not a silent keep" {
    printf 'expired' > "$GITHUB_CLI_KEYRING"
    CURL_FAIL=1 run refresh_github_cli_keyring
    [ "$status" -eq 1 ]
    [ "$(cat "$GITHUB_CLI_KEYRING")" = expired ]
}

@test "an already-installed apt gh still refreshes the keyring" {
    fn="$(sed -n '/^install_github_cli()/,/^}/p' "$REPO_ROOT/distro_config/install_coding_lib/vcs.sh")"
    already="$(printf '%s\n' "$fn" | sed -n '/command_exists gh/,/return 0/p')"
    [[ "$already" == *refresh_github_cli_keyring* ]]
}

# install_github_cli end to end: gh, dpkg, apt and sudo are all stubs, the list path is a temp file.
gh_stubs() {
    printf '#!/bin/bash\necho gh 0\n' > "$TMP/bin/gh"
    printf '#!/bin/bash\necho amd64\n' > "$TMP/bin/dpkg"
    printf '#!/bin/bash\necho "apt $*" >> "$SUDO_LOG"\n' > "$TMP/bin/apt"
    chmod +x "$TMP/bin/gh" "$TMP/bin/dpkg" "$TMP/bin/apt"
    export GITHUB_CLI_LIST="$TMP/github-cli.list"
}

@test "an archive gh without the official source gets the source and a reinstall" {
    gh_stubs
    PUBLISHED=key run install_github_cli
    [ "$status" -eq 0 ]
    grep -q 'cli.github.com/packages' "$GITHUB_CLI_LIST"
    grep -q 'apt update' "$SUDO_LOG"
    grep -q 'apt install -y gh' "$SUDO_LOG"
}

@test "a gh with the source already present only refreshes the keyring" {
    gh_stubs
    : > "$GITHUB_CLI_LIST"
    printf 'same' > "$GITHUB_CLI_KEYRING"
    PUBLISHED=same run install_github_cli
    [ "$status" -eq 0 ]
    [ ! -e "$SUDO_LOG" ]
}

@test "a failed keyring download on the archive path is a failure" {
    gh_stubs
    CURL_FAIL=1 run install_github_cli
    [ "$status" -eq 1 ]
    [ ! -s "$GITHUB_CLI_LIST" ]
}

@test "an existing gh on a host without apt is left alone" {
    gh_stubs
    PATH="$TMP/bin:/nonexistent" run /bin/bash -c "source '$REPO_ROOT/distro_config/install_lib/_common.sh'; source '$REPO_ROOT/distro_config/install_coding_lib/vcs.sh'; command_exists() { [ \"\$1\" != apt ] && command -v \"\$1\" >/dev/null; }; install_github_cli"
    [ "$status" -eq 0 ]
    [ ! -e "$SUDO_LOG" ]
}
