#!/usr/bin/env bats
#
# _install_clipboard_tools (#1275): wl-clipboard and xclip, which copy-path needs, are installed
# with the other system utilities and left alone when already present. The package manager is a
# stub that records its arguments; nothing is installed.

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    TMP="$(mktemp -d)"
    export TMP LOG_FILE="$TMP/log" INSTALL_LOG="$TMP/install.log"
    : > "$LOG_FILE"
    : > "$INSTALL_LOG"
    mkdir -p "$TMP/bin"
    printf '#!/bin/bash\necho "$*" >> "$INSTALL_LOG"\n' > "$TMP/bin/pkg_install"
    cat > "$TMP/bin/dpkg-query" <<'STUB'
#!/bin/bash
for present in $PRESENT; do
    [ "${!#}" = "$present" ] && printf 'install ok installed'
done
exit 0
STUB
    chmod +x "$TMP/bin/"*
    export PATH="$TMP/bin:$PATH"
    export PRESENT=""

    # shellcheck source=../distro_config/install_lib/_common.sh
    source "$REPO_ROOT/distro_config/install_lib/_common.sh"
    # shellcheck source=../distro_config/install_lib/system_utils.sh
    source "$REPO_ROOT/distro_config/install_lib/system_utils.sh"
    PACKAGE_MANAGER=apt
    INSTALL_CMD="pkg_install"
}

teardown() {
    rm -rf "$TMP"
}

@test "clipboard tools: both are requested when neither is present" {
    run _install_clipboard_tools
    [ "$status" -eq 0 ]
    grep -qxF "wl-clipboard" "$INSTALL_LOG"
    grep -qxF "xclip" "$INSTALL_LOG"
}

@test "clipboard tools: an installed one is not requested again" {
    PRESENT="xclip" run _install_clipboard_tools
    [ "$status" -eq 0 ]
    grep -qxF "wl-clipboard" "$INSTALL_LOG"
    run grep -qxF "xclip" "$INSTALL_LOG"
    [ "$status" -ne 0 ]
}

@test "clipboard tools: a second run installs nothing" {
    PRESENT="xclip wl-clipboard" run _install_clipboard_tools
    [ "$status" -eq 0 ]
    [ ! -s "$INSTALL_LOG" ]
}

@test "clipboard tools: a failed install is a warning and does not stop the run" {
    printf '#!/bin/bash\nexit 100\n' > "$TMP/bin/pkg_install"
    run _install_clipboard_tools
    [ "$status" -eq 0 ]
    [[ "$output" == *"wl-clipboard installation failed"* ]]
    [[ "$output" == *"xclip installation failed"* ]]
}

@test "clipboard tools: install_utilities calls the step" {
    grep -q '^    _install_clipboard_tools$' "$REPO_ROOT/distro_config/install_lib/system_utils.sh"
}
