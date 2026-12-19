#!/usr/bin/env bats
#
# Unit tests for install_glow (#1214). Every external command is a stub: nothing
# is downloaded or installed.

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    HOME="$(mktemp -d)"
    export HOME
    STUBS="$HOME/stubs"
    mkdir -p "$STUBS"
    LOG_FILE="$HOME/install.log"
    export LOG_FILE

    # shellcheck source=../distro_config/install_lib/_common.sh
    source "$REPO_ROOT/distro_config/install_lib/_common.sh"
    export PACKAGE_MANAGER="apt"
    # shellcheck source=../distro_config/install_lib/system_utils.sh
    source "$REPO_ROOT/distro_config/install_lib/system_utils.sh"
    PATH="$STUBS:/usr/bin:/bin"
}

teardown() {
    rm -rf "$HOME"
}

# stub NAME BODY: executable that logs its argv to $HOME/NAME.calls, then runs BODY.
stub() {
    printf '#!/bin/bash\necho "$*" >> "%s/%s.calls"\n%s\n' "$HOME" "$1" "$2" > "$STUBS/$1"
    chmod +x "$STUBS/$1"
}

@test "INSTALL_REGISTRY has an install_glow entry and the registry validates" {
    local found=0 entry
    for entry in "${INSTALL_REGISTRY[@]}"; do
        [[ "$entry" == install_glow:* ]] && found=1
    done
    [ "$found" -eq 1 ]
    run validate_registry
    [ "$status" -eq 0 ]
}

@test "install_glow skips the download when glow is already installed" {
    stub glow 'exit 0'
    stub curl 'exit 1'
    run install_glow
    [ "$status" -eq 0 ]
    [[ "$output" == *"already installed"* ]]
    [ ! -e "$HOME/curl.calls" ]
}

@test "install_glow installs the official .deb when its checksum matches" {
    stub dpkg 'echo amd64'
    stub sudo 'exit 0'
    # shellcheck disable=SC2016
    stub curl 'case "$*" in
  *-w*) echo https://github.com/charmbracelet/glow/releases/tag/v2.1.1 ;;
  *checksums.txt*) out="${*: -2:1}"; printf "%s  glow_2.1.1_amd64.deb\n" "$(printf deb | sha256sum | cut -d" " -f1)" > "$out" ;;
  *) out="${*: -2:1}"; printf deb > "$out" ;;
esac'
    run install_glow
    [ "$status" -eq 0 ]
    grep -q "apt-get install -y .*glow.deb" "$HOME/sudo.calls"
    grep -q "download/v2.1.1/glow_2.1.1_amd64.deb" "$HOME/curl.calls"
}

@test "install_glow refuses a .deb whose checksum does not match" {
    stub dpkg 'echo amd64'
    stub sudo 'exit 0'
    # shellcheck disable=SC2016
    stub curl 'case "$*" in
  *-w*) echo https://github.com/charmbracelet/glow/releases/tag/v2.1.1 ;;
  *checksums.txt*) out="${*: -2:1}"; echo "deadbeef  glow_2.1.1_amd64.deb" > "$out" ;;
  *) out="${*: -2:1}"; printf deb > "$out" ;;
esac'
    run install_glow
    [ "$status" -ne 0 ]
    [ ! -e "$HOME/sudo.calls" ]
}

@test "install_glow fails on an unsupported architecture without downloading" {
    stub dpkg 'echo riscv64'
    stub curl 'exit 0'
    run install_glow
    [ "$status" -ne 0 ]
    [ ! -e "$HOME/curl.calls" ]
}

@test "install_glow on a non-apt system uses install_package whatever the architecture" {
    PACKAGE_MANAGER="dnf"
    stub dpkg 'echo riscv64'
    install_package() { echo "pkg $*" > "$HOME/pkg.calls"; }
    run install_glow
    [ "$status" -eq 0 ]
    grep -q "^pkg glow" "$HOME/pkg.calls"
}

@test "install_glow succeeds when apt exits nonzero but glow landed" {
    stub dpkg 'echo amd64'
    stub sudo 'exit 100'
    stub dpkg-query 'echo "install ok installed"'
    # shellcheck disable=SC2016
    stub curl 'case "$*" in
  *-w*) echo https://github.com/charmbracelet/glow/releases/tag/v2.1.1 ;;
  *checksums.txt*) out="${*: -2:1}"; printf "%s  glow_2.1.1_amd64.deb\n" "$(printf deb | sha256sum | cut -d" " -f1)" > "$out" ;;
  *) out="${*: -2:1}"; printf deb > "$out" ;;
esac'
    run install_glow
    [ "$status" -eq 0 ]
}
