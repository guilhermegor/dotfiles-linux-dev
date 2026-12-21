#!/usr/bin/env bats
#
# Unit tests for the guards of drivers/tplink_wifi_adapter.sh: it must change
# nothing unless the exact adapter is plugged in and the kernel lacks a driver.
# lsusb is a stub; every command that changes the system only records its call.
#
# Run locally: bats tests/

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    SCRIPT="$REPO_ROOT/drivers/tplink_wifi_adapter.sh"
    TMP="$(mktemp -d)"
    export CALLS="$TMP/calls.log" LSUSB_OUT="$TMP/lsusb.out" MODULES_ALIAS="$TMP/modules.alias"
    mkdir -p "$TMP/bin"
    : > "$CALLS"
    : > "$LSUSB_OUT"
    : > "$MODULES_ALIAS"
    printf '#!/bin/bash\ncat "$LSUSB_OUT"\n' > "$TMP/bin/lsusb"
    local cmd
    # git fails so the build path stops at its own "cd rtw88 || exit 1".
    for cmd in sudo git make reboot mokutil dkms; do
        printf '#!/bin/bash\necho "%s $*" >> "$CALLS"\nexit 1\n' "$cmd" > "$TMP/bin/$cmd"
    done
    chmod +x "$TMP/bin/"*
    export PATH="$TMP/bin:$PATH"
}

teardown() {
    rm -rf "$TMP"
}

@test "no TP-Link device: nothing runs" {
    run bash "$SCRIPT"

    [ "$status" -eq 0 ]
    [[ "$output" == *"nothing changed"* ]]
    [ ! -s "$CALLS" ]
}

@test "a TP-Link device that is not a supported adapter: nothing runs, id is shown" {
    echo "Bus 001 Device 004: ID 2357:0604 TP-Link Bluetooth Adapter" > "$LSUSB_OUT"

    run bash "$SCRIPT"

    [ "$status" -eq 0 ]
    [[ "$output" == *"0604"*"nothing changed"* ]]
    [ ! -s "$CALLS" ]
}

@test "supported adapter the kernel already drives: nothing to build" {
    echo "Bus 001 Device 004: ID 2357:012d TP-Link Archer T3U" > "$LSUSB_OUT"
    echo "alias usb:v2357p012Dd*dc*dsc*dp*icFFiscFFipFFin* rtw88_8822bu" > "$MODULES_ALIAS"

    run bash "$SCRIPT"

    [ "$status" -eq 0 ]
    [[ "$output" == *"nothing to build"* ]]
    [ ! -s "$CALLS" ]
}

@test "supported adapter but the kernel driver list is unreadable: error, nothing runs" {
    echo "Bus 001 Device 004: ID 2357:012d TP-Link Archer T3U" > "$LSUSB_OUT"
    rm "$MODULES_ALIAS"

    run bash "$SCRIPT"

    [ "$status" -eq 1 ]
    [[ "$output" == *"nothing changed"* ]]
    [ ! -s "$CALLS" ]
}

@test "supported adapter without a kernel driver: the build starts" {
    printf '%s\n' "Bus 001 Device 003: ID 2357:0604 TP-Link Bluetooth" \
        "Bus 001 Device 004: ID 2357:012d TP-Link Archer T3U" > "$LSUSB_OUT"
    # The build path clones into the user's home: point it at an empty one.
    USER="no-such-user-$$" run bash "$SCRIPT"

    grep -q '^sudo apt install linux-headers' "$CALLS"
}

@test "the script never reboots on its own" {
    run grep -nE '^[[:space:]]*(sudo )?reboot' "$SCRIPT"

    [ "$status" -eq 1 ]
}
