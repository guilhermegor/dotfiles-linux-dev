#!/usr/bin/env bats
#
# Unit tests for distro_config/irpf_download.sh (issue #1221).
# wget and date are stubbed on PATH; wget writes a fake install4j installer
# that records its arguments. No network, no real installer, no root.

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    SCRIPT="$REPO_ROOT/distro_config/irpf_download.sh"
    TMP="$(mktemp -d)"
    export HOME="$TMP/home"
    mkdir -p "$HOME/Downloads" "$TMP/bin"
    export CALLS="$TMP/calls.log"
    : > "$CALLS"
    export PATH="$TMP/bin:$PATH"
    unset SUDO_USER

    _stub date 'echo 2026'
    # Fake install4j installer: log args, create the -dir target.
    cat > "$TMP/fake_installer" <<'INST'
#!/bin/bash
echo "installer $(basename "$0") $*" >> "$CALLS"
while [ $# -gt 0 ]; do
    [ "$1" = "-dir" ] && mkdir -p "$2"
    shift
done
INST
    export FAKE_INSTALLER="$TMP/fake_installer"
    _stub wget 'echo "wget $*" >> "$CALLS"
out=""; while [ $# -gt 0 ]; do [ "$1" = "-O" ] && out="$2"; shift; done
cp "$FAKE_INSTALLER" "$out"'
}

teardown() {
    rm -rf "$TMP"
}

_stub() {
    printf '#!/bin/bash\n%s\n' "$2" > "$TMP/bin/$1"
    chmod +x "$TMP/bin/$1"
}

@test "runs each installer with install4j's unattended -q and a pinned -dir" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -qx "installer IRPF2026.bin -q -dir $HOME/ProgramasRFB/IRPF2026" "$CALLS"
    grep -qx "installer IRPF2025.bin -q -dir $HOME/ProgramasRFB/IRPF2025" "$CALLS"
    grep -qx "installer IRPF2024.bin -q -dir $HOME/ProgramasRFB/IRPF2024" "$CALLS"
}

@test "never passes InstallBuilder's --mode unattended" {
    run bash "$SCRIPT"
    run grep -- "--mode" "$CALLS"
    [ "$status" -eq 1 ]
}

@test "skips a year already installed under ~/ProgramasRFB" {
    mkdir -p "$HOME/ProgramasRFB/IRPF2025"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"IRPF 2025 already installed"* ]]
    run grep "IRPF2025" "$CALLS"
    [ "$status" -eq 1 ]
    grep -q "installer IRPF2026.bin" "$CALLS"
}

@test "downloads nothing when all three years are installed" {
    mkdir -p "$HOME"/ProgramasRFB/IRPF{2024,2025,2026}
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -s "$CALLS" ]
    [[ "$output" == *"Process completed"* ]]
}

@test "the closing note names ~/ProgramasRFB without a space" {
    mkdir -p "$HOME"/ProgramasRFB/IRPF{2024,2025,2026}
    run bash "$SCRIPT"
    [[ "$output" == *"installed in $HOME/ProgramasRFB/"* ]]
    [[ "$output" != *"Programas RFB"* ]]
}

@test "an installer that exits 0 but creates no dir is reported as failed" {
    printf '#!/bin/bash\nexit 0\n' > "$FAKE_INSTALLER"
    run bash "$SCRIPT"
    [[ "$output" == *"Installation failed for IRPF 2026"* ]]
    [[ "$output" == *"3 failed year(s)"* ]]
}

@test "a failed download is reported and the other years still run" {
    _stub wget 'exit 4'
    run bash "$SCRIPT"
    [[ "$output" == *"Failed to download IRPF for 2026"* ]]
    [[ "$output" == *"Failed to download IRPF for 2024"* ]]
}
