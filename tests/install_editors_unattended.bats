#!/usr/bin/env bats
#
# Issue #1254: install_vscode / install_cursor (distro_config/install_coding_lib/editors.sh)
# must never stop on the debconf question their .deb postinst asks, and must report success
# only when the package landed. wget/sudo/dpkg/dpkg-query/apt-get/debconf-set-selections/file
# are stubs; PATH holds only the stubs and coreutils, so the host's editors are invisible.

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    TMP="$(mktemp -d)"
    export HOME="$TMP/home" LOG_FILE="$TMP/log" DOWNLOADS_DIR="$TMP/dl" CALLS="$TMP/calls.log"
    export BIN="$TMP/bin" STATE="$TMP/installed"
    mkdir -p "$HOME" "$DOWNLOADS_DIR" "$BIN"
    : > "$CALLS"

    # shellcheck source=../distro_config/install_coding_lib/_common.sh
    source "$REPO_ROOT/distro_config/install_coding_lib/_common.sh"
    # shellcheck source=../distro_config/install_coding_lib/editors.sh
    source "$REPO_ROOT/distro_config/install_coding_lib/editors.sh"
    PACKAGE_MANAGER="apt"

    local tool
    for tool in bash cat rm tee grep touch chmod date basename env; do
        ln -s "$(command -v "$tool")" "$BIN/$tool"
    done

    _stub wget 'echo "wget $*" >> "$CALLS"
for a; do [ "$prev" = -O ] && echo deb > "$a"; prev="$a"; done
exit "${WGET_RC:-0}"'
    _stub sudo '"$@"'
    _stub debconf-set-selections 'echo "preseed $(cat)" >> "$CALLS"; exit "${PRESEED_RC:-0}"'
    # A successful dpkg -i / apt-get -f "lands" the package named by PKG.
    _stub dpkg 'echo "dpkg frontend=${DEBIAN_FRONTEND:-unset} $*" >> "$CALLS"
[ "${DPKG_RC:-0}" = 0 ] && bash "$BIN/_land"; exit "${DPKG_RC:-0}"'
    _stub apt-get 'echo "apt-get frontend=${DEBIAN_FRONTEND:-unset} $*" >> "$CALLS"
[ "${APT_LANDS:-0}" = 1 ] && bash "$BIN/_land"; exit 0'
    _stub _land 'echo "$PKG" > "$STATE"; printf "#!/bin/bash\n" > "$BIN/$PKG"; chmod +x "$BIN/$PKG"'
    _stub dpkg-query '[ "$(cat "$STATE" 2>/dev/null)" = "${!#}" ] || exit 1
case "$*" in *Version*) echo 9.9 ;; *) printf "install ok installed" ;; esac'
    _stub file 'echo "$1: ${FILE_KIND:-Debian binary package}"'
    ORIG_PATH="$PATH"
    PATH="$BIN"
}

teardown() {
    PATH="$ORIG_PATH"
    rm -rf "$TMP"
}

_stub() {
    printf '#!/bin/bash\n%s\n' "$2" > "$BIN/$1"
    /bin/chmod +x "$BIN/$1"
}

# _assert_unattended PKG QUESTION DEB: the preseed is the call right before a noninteractive dpkg -i.
_assert_unattended() {
    local calls
    calls="$(grep -v '^wget' "$CALLS")"
    [ "$calls" = "preseed $1 $2 boolean true
dpkg frontend=noninteractive -i $DOWNLOADS_DIR/$3" ]
}

@test "VS Code: preseeds the repo question, then installs noninteractively" {
    export PKG=code
    run install_vscode
    [ "$status" -eq 0 ]
    [[ "$output" == *"VS Code installed"* ]]
    _assert_unattended code code/add-microsoft-repo code_amd64.deb
}

@test "Cursor: preseeds the repo question, then installs noninteractively" {
    export PKG=cursor
    run install_cursor
    [ "$status" -eq 0 ]
    [[ "$output" == *"Cursor IDE installed (version: 9.9)"* ]]
    _assert_unattended cursor cursor/add-cursor-repo cursor_latest.deb
}

@test "a failed download fails the step and installs nothing" {
    export WGET_RC=4 fn
    for fn in install_vscode install_cursor; do
        : > "$CALLS"
        run "$fn"
        [ "$status" -eq 1 ]
        [[ "$output" == *"Failed to download"* ]]
        [ "$(grep -vc '^wget' "$CALLS")" -eq 0 ]
    done
}

@test "a failed install fails the step even when apt-get -f exits 0" {
    export DPKG_RC=1 fn
    for fn in install_vscode install_cursor; do
        : > "$CALLS"
        run "$fn"
        [ "$status" -eq 1 ]
        [[ "$output" == *"Failed to install"* ]]
        [[ "$output" != *"VS Code installed"* ]]
        [[ "$output" != *"Cursor IDE installed"* ]]
        grep -q '^apt-get frontend=noninteractive install -f -y$' "$CALLS"
    done
}

@test "missing dependencies fixed by a noninteractive apt-get -f count as success" {
    export DPKG_RC=1 APT_LANDS=1
    PKG=code run install_vscode
    [ "$status" -eq 0 ]
    PKG=cursor run install_cursor
    [ "$status" -eq 0 ]
}

@test "a failed preseed warns but does not block the noninteractive install" {
    export PKG=code PRESEED_RC=1
    run install_vscode
    [ "$status" -eq 0 ]
    [[ "$output" == *"Could not preseed code/add-microsoft-repo"* ]]
    grep -q '^dpkg frontend=noninteractive' "$CALLS"
}

@test "Cursor: a download that is not a .deb is removed and never installed" {
    export FILE_KIND="HTML document"
    run install_cursor
    [ "$status" -eq 1 ]
    [ ! -e "$DOWNLOADS_DIR/cursor_latest.deb" ]
    [ "$(grep -vc '^wget' "$CALLS")" -eq 0 ]
}

@test "VS Code: pacman without yay is reported as a failure, not a success" {
    PACKAGE_MANAGER="pacman"
    run install_vscode
    [ "$status" -eq 1 ]
    [[ "$output" != *"VS Code installed"* ]]
}

@test "DRY_RUN prints the unattended commands and runs none of them" {
    export DRY_RUN=1
    run install_vscode
    [ "$status" -eq 0 ]
    [[ "$output" == *"[dry-run] sudo env DEBIAN_FRONTEND=noninteractive dpkg -i"* ]]
    [[ "$output" != *"VS Code installed"* ]]
    run install_cursor
    [ "$status" -eq 0 ]
    [[ "$output" == *"[dry-run] sudo debconf-set-selections"* ]]
    [ ! -s "$CALLS" ]
}
