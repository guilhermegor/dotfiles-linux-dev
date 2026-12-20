#!/usr/bin/env bats
#
# Unit tests for enable_copyq_autostart (distro_config/install_lib/system_utils.sh), issue #1322.
#
# Strategy: temp HOME, a fake packaged .desktop and a stubbed command_exists, so nothing
# touches the real autostart directory.

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    # shellcheck source=../distro_config/install_lib/_common.sh
    source "$REPO_ROOT/distro_config/install_lib/_common.sh"
    # shellcheck source=../distro_config/install_lib/system_utils.sh
    source "$REPO_ROOT/distro_config/install_lib/system_utils.sh"

    export HOME="$BATS_TEST_TMPDIR/home"
    mkdir -p "$HOME"
    export COPYQ_DESKTOP_FILE="$BATS_TEST_TMPDIR/copyq.desktop"
    echo "[Desktop Entry]" > "$COPYQ_DESKTOP_FILE"
    DEST="$HOME/.config/autostart/com.github.hluk.copyq.desktop"

    command_exists() { [ "$1" = "copyq" ]; }
}

@test "creates the autostart entry" {
    run enable_copyq_autostart
    [ "$status" -eq 0 ]
    cmp -s "$COPYQ_DESKTOP_FILE" "$DEST"
}

@test "re-run keeps a single entry and does not overwrite it" {
    enable_copyq_autostart
    echo "# user edit" >> "$DEST"
    run enable_copyq_autostart
    [ "$status" -eq 0 ]
    grep -q "user edit" "$DEST"
    [ "$(find "$HOME/.config/autostart" -type f | wc -l)" -eq 1 ]
}

@test "skips when CopyQ is absent" {
    command_exists() { return 1; }
    run enable_copyq_autostart
    [ "$status" -eq 0 ]
    [ ! -e "$HOME/.config/autostart" ]
}

@test "warns when the packaged desktop entry is missing" {
    rm "$COPYQ_DESKTOP_FILE"
    run enable_copyq_autostart
    [ "$status" -eq 0 ]
    [[ "$output" == *"autostart not enabled"* ]]
    [ ! -e "$DEST" ]
}
