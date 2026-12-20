#!/bin/bash
#
# drivers/displaylink.sh
#
# DisplayLink driver for USB docks (monitors on a dock stay dark without it).
# Ubuntu ships no DisplayLink driver; Synaptics distributes it through its own
# APT repository. Source of the steps below:
#   https://www.synaptics.com/products/displaylink-graphics/downloads/ubuntu
#
# Design notes:
#   - Not part of setup_all_drivers: it builds the evdi kernel module through
#     DKMS for one specific device, so it exits 0 untouched without a
#     DisplayLink device (USB vendor 17e9) on the bus.
#   - The keyring .deb carries the key apt trusts for the whole repository and
#     Synaptics publishes no checksum for it, so its key fingerprint is pinned
#     and checked before the package is installed.
#   - State-mutating commands go through run_or_echo so DRY_RUN=1 previews them.

# shellcheck source=../lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/common.sh"

# --- Constants ---
DISPLAYLINK_USB_VENDOR="17e9"
KEYRING_URL="https://www.synaptics.com/sites/default/files/Ubuntu/pool/stable/main/all/synaptics-repository-keyring.deb"
KEYRING_PACKAGE="synaptics-repository-keyring"
KEYRING_KEY_PATH="usr/share/keyrings/synaptics-repository-keyring.gpg"
# Synaptics DisplayLink Driver Public Repository Signing Key (expires 2027-10-03).
KEYRING_FINGERPRINT="5CEC0E83E4F6A8BA057792723ACFAA65A892E5A5"
DRIVER_PACKAGE="displaylink-driver"
SECURE_BOOT_DOC="https://support.displaylink.com/knowledgebase/articles/1181617"

# --- Helpers ---

is_pkg_installed() {
    dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q "install ok installed"
}

# --- Core Functions ---

# Without lsusb the check would read "no device" and skip a PC that has one,
# so a missing tool is an error, not an absence.
detect_displaylink() {
    if ! command_exists lsusb; then
        print_status "error" "lsusb not found — install it (sudo apt-get install -y usbutils) and re-run"
        exit 1
    fi
    if [ -z "$(lsusb -d "${DISPLAYLINK_USB_VENDOR}:")" ]; then
        print_status "warning" "No DisplayLink USB device (vendor ${DISPLAYLINK_USB_VENDOR}) plugged in — skipping driver install"
        exit 0
    fi
    print_status "success" "DisplayLink device detected on the USB bus"
}

# evdi is an unsigned DKMS module: with Secure Boot on the kernel refuses to
# load it until it is signed and its key enrolled. Warn, do not stop — the
# install itself still works and the guide below finishes the job.
warn_secure_boot() {
    if command_exists mokutil && mokutil --sb-state 2>/dev/null | grep -qi "SecureBoot enabled"; then
        print_status "warning" "Secure Boot is ON — the evdi module must be signed or MOK-enrolled before it loads"
        print_status "info" "Guide: ${SECURE_BOOT_DOC}"
    fi
}

# Download the keyring package into the given dir and check the key inside it
# against the pinned fingerprint. Never pipes into a shell.
fetch_verified_keyring() {
    local workdir="$1"

    curl -fsSL -o "$workdir/keyring.deb" "$KEYRING_URL" || {
        print_status "error" "Could not download $KEYRING_URL"
        return 1
    }
    dpkg-deb -x "$workdir/keyring.deb" "$workdir/pkg" || {
        print_status "error" "Downloaded keyring is not a valid .deb"
        return 1
    }

    local fingerprint
    fingerprint="$(gpg --show-keys --with-colons "$workdir/pkg/$KEYRING_KEY_PATH" 2>/dev/null |
        awk -F: '/^fpr/ {print $10; exit}')"
    if [ "$fingerprint" != "$KEYRING_FINGERPRINT" ]; then
        print_status "error" "Keyring fingerprint mismatch (got '${fingerprint:-none}', expected $KEYRING_FINGERPRINT) — not installing"
        return 1
    fi
    print_status "success" "Keyring fingerprint verified"
}

install_keyring() {
    if is_pkg_installed "$KEYRING_PACKAGE"; then
        print_status "info" "$KEYRING_PACKAGE already installed"
        return 0
    fi

    print_status "config" "Downloading the Synaptics repository keyring..."
    local workdir status=0
    workdir="$(mktemp -d)" || return 1
    if fetch_verified_keyring "$workdir"; then
        run_or_echo sudo apt-get install -y "$workdir/keyring.deb" || {
            print_status "error" "Could not install $KEYRING_PACKAGE"
            status=1
        }
    else
        status=1
    fi
    rm -rf "$workdir"
    return "$status"
}

install_driver() {
    if is_pkg_installed "$DRIVER_PACKAGE"; then
        print_status "info" "$DRIVER_PACKAGE already installed"
        return 0
    fi

    install_keyring || return 1
    print_status "config" "Installing $DRIVER_PACKAGE (builds evdi through DKMS)..."
    run_or_echo sudo apt-get update || {
        print_status "error" "apt-get update failed"
        return 1
    }
    run_or_echo sudo apt-get install -y "$DRIVER_PACKAGE" || {
        print_status "error" "Failed to install $DRIVER_PACKAGE — the evdi DKMS build is known to break on some kernels; see 'dkms status' and /var/lib/dkms/evdi/*/build/make.log"
        return 1
    }
    print_status "success" "$DRIVER_PACKAGE installed"
}

# A fresh evdi build is not loaded until the dock is replugged or the machine
# reboots, so a failure here is reported with that hint rather than hidden.
verify_installation() {
    print_status "info" "Verifying installation..."
    local ok=true

    if lsmod | grep -q '^evdi'; then
        print_status "success" "evdi kernel module is loaded"
    else
        print_status "error" "evdi kernel module is not loaded (check 'dkms status'; with Secure Boot it must be signed)"
        ok=false
    fi

    if systemctl is-active --quiet "$DRIVER_PACKAGE"; then
        print_status "success" "$DRIVER_PACKAGE service is active"
    else
        print_status "error" "$DRIVER_PACKAGE service is not active (journalctl -u $DRIVER_PACKAGE)"
        ok=false
    fi

    if $ok; then
        return 0
    fi
    print_status "info" "After a fresh install, replug the dock or reboot, then re-run: make setup_displaylink"
    return 1
}

# --- Main Execution ---
main() {
    print_status "info" "Starting DisplayLink setup"

    detect_displaylink
    warn_secure_boot
    install_driver || exit 1
    verify_installation || exit 1

    print_status "success" "DisplayLink setup completed"
}

main "$@"
