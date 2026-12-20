#!/usr/bin/env bats
#
# Unit tests for drivers/displaylink.sh against stubbed lsusb, dpkg-query,
# curl, gpg, sudo and friends — nothing here touches apt, the network or the
# kernel. Every sudo call is only logged, so a test can read what would run.
#
# Run locally: bats tests/displaylink.bats

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    SCRIPT="$REPO_ROOT/drivers/displaylink.sh"
    TMP="$(mktemp -d)"
    LOG="$TMP/sudo.log"
    : > "$LOG"
    mkdir -p "$TMP/bin"
    export LOG
    export INSTALLED=""
    export LSUSB_OUT="Bus 003 Device 011: ID 17e9:6006 DisplayLink"
    export SB_STATE="SecureBoot disabled"
    export EVDI_LOADED=1
    export SERVICE_ACTIVE=1
    export KEY_FPR="5CEC0E83E4F6A8BA057792723ACFAA65A892E5A5"

    stub lsusb 'echo "$LSUSB_OUT"'
    stub dpkg-query 'for p in $INSTALLED; do [ "$p" = "${@: -1}" ] && echo "install ok installed" && exit 0; done; exit 1'
    stub sudo 'echo "sudo $*" >> "$LOG"'
    stub curl 'while [ $# -gt 0 ]; do [ "$1" = "-o" ] && : > "$2"; shift; done'
    stub dpkg-deb 'if [ "$1" = "-e" ]; then mkdir -p "$3"; for f in control md5sums prerm $CTL_EXTRA; do : > "$3/$f"; done
else mkdir -p "$3/usr/share/keyrings" "$3/etc/apt/sources.list.d"; fi'
    export CTL_EXTRA=""
    stub gpg 'printf "pub:::::::::\nfpr:::::::::%s:\nsub:::::::::\nfpr:::::::::SUBKEYFPR:\n" "$KEY_FPR"; [ -n "$EXTRA_KEY_FPR" ] && printf "pub:::::::::\nfpr:::::::::%s:\n" "$EXTRA_KEY_FPR"; exit 0'
    export EXTRA_KEY_FPR=""
    stub mokutil 'echo "$SB_STATE"'
    stub lsmod '[ "$EVDI_LOADED" = 1 ] && echo "evdi 123 0"; exit 0'
    stub systemctl '[ "$SERVICE_ACTIVE" = 1 ]'
    export PATH="$TMP/bin:$PATH"
}

teardown() {
    rm -rf "$TMP"
}

stub() {
    printf '#!/bin/bash\n%s\n' "$2" > "$TMP/bin/$1"
    chmod +x "$TMP/bin/$1"
}

@test "no DisplayLink device on the bus is a no-op" {
    LSUSB_OUT="" run bash "$SCRIPT"

    [ "$status" -eq 0 ]
    [[ "$output" == *"No DisplayLink USB device"* ]]
    [ ! -s "$LOG" ]
}

@test "already installed and healthy changes nothing" {
    INSTALLED="synaptics-repository-keyring displaylink-driver" run bash "$SCRIPT"

    [ "$status" -eq 0 ]
    [[ "$output" == *"displaylink-driver already installed"* ]]
    [ ! -s "$LOG" ]
}

@test "Secure Boot on warns that evdi must be signed or enrolled" {
    INSTALLED="displaylink-driver" SB_STATE="SecureBoot enabled" run bash "$SCRIPT"

    [ "$status" -eq 0 ]
    [[ "$output" == *"Secure Boot is ON"* ]]
    [[ "$output" == *"signed or MOK-enrolled"* ]]
}

@test "fresh install adds the keyring, updates apt and installs the driver" {
    run bash "$SCRIPT"

    [ "$status" -eq 0 ]
    [[ "$output" == *"Keyring fingerprint verified"* ]]
    grep -q "^sudo apt-get install -y .*keyring.deb$" "$LOG"
    grep -q "^sudo apt-get update$" "$LOG"
    grep -q "^sudo apt-get install -y displaylink-driver$" "$LOG"
}

@test "a keyring whose key fingerprint differs is refused" {
    KEY_FPR="0000000000000000000000000000000000000000" run bash "$SCRIPT"

    [ "$status" -eq 1 ]
    [[ "$output" == *"fingerprint mismatch"* ]]
    [ ! -s "$LOG" ]
}

@test "a keyring holding a second primary key is refused" {
    EXTRA_KEY_FPR="1111111111111111111111111111111111111111" run bash "$SCRIPT"

    [ "$status" -eq 1 ]
    [[ "$output" == *"fingerprint mismatch"* ]]
    [ ! -s "$LOG" ]
}

@test "a keyring package that gained a postinst is refused" {
    CTL_EXTRA="postinst" run bash "$SCRIPT"

    [ "$status" -eq 1 ]
    [[ "$output" == *"unexpected content (ctl/postinst)"* ]]
    [ ! -s "$LOG" ]
}

@test "an inherited FRESH_INSTALL does not turn a real failure into pending" {
    INSTALLED="displaylink-driver" FRESH_INSTALL=1 EVDI_LOADED=0 run bash "$SCRIPT"

    [ "$status" -eq 1 ]
}

@test "fresh install with evdi not yet loaded is pending, not a failure" {
    EVDI_LOADED=0 SERVICE_ACTIVE=0 run bash "$SCRIPT"

    [ "$status" -eq 0 ]
    [[ "$output" == *"replug the dock or reboot"* ]]
}

@test "DRY_RUN previews the install and skips verification" {
    EVDI_LOADED=0 DRY_RUN=1 run bash "$SCRIPT"

    [ "$status" -eq 0 ]
    [[ "$output" == *"[dry-run] sudo apt-get install -y displaylink-driver"* ]]
    [[ "$output" == *"skipping verification"* ]]
    [ ! -s "$LOG" ]
}

@test "evdi not loaded after install is reported as failure" {
    INSTALLED="displaylink-driver" EVDI_LOADED=0 run bash "$SCRIPT"

    [ "$status" -eq 1 ]
    [[ "$output" == *"evdi kernel module is not loaded"* ]]
}

@test "inactive displaylink-driver service is reported as failure" {
    INSTALLED="displaylink-driver" SERVICE_ACTIVE=0 run bash "$SCRIPT"

    [ "$status" -eq 1 ]
    [[ "$output" == *"service is not active"* ]]
}
