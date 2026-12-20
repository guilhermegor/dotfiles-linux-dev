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
#     Synaptics publishes no checksum for it, so the key's fingerprint is
#     pinned and checked before the package is installed. The rest of the .deb
#     is held to what Synaptics publishes: exactly the key, one sources.list.d
#     entry (https, signed-by that key, no other options), the docs and a
#     known prerm, as regular files only, no postinst.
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
KEYRING_SOURCES_PATH="etc/apt/sources.list.d/synaptics.list"
KEYRING_SOURCES_RE='^deb \[signed-by=/usr/share/keyrings/synaptics-repository-keyring\.gpg\] https://[^ ]+ [a-z]+ [a-z-]+$'
# Relationship fields as published (empty = must be absent): a hostile one
# makes apt install, remove or replace other packages as root.
KEYRING_CONTROL_FIELDS="Package|$KEYRING_PACKAGE
Depends|gpgv
Recommends|gnupg
Breaks|apt (<< 0.7.25.1)
Pre-Depends|
Suggests|
Enhances|
Conflicts|
Replaces|
Provides|"
# Runs as root on removal/upgrade of the keyring package; pinned verbatim.
KEYRING_PRERM=$'#!/bin/bash\nrm -rf /etc/apt/apt.conf.d/99-vendor-synaptics'
DRIVER_PACKAGE="displaylink-driver"
SECURE_BOOT_DOC="https://support.displaylink.com/knowledgebase/articles/1181617"
FRESH_INSTALL=0

# --- Helpers ---

is_pkg_installed() {
    dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q " ok installed$"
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
    local workdir="$1" tool
    for tool in curl dpkg-deb gpg; do
        command_exists "$tool" || {
            print_status "error" "$tool not found — install it and re-run"
            return 1
        }
    done

    curl -fsSL --proto '=https' --proto-redir '=https' -o "$workdir/keyring.deb" "$KEYRING_URL" || {
        print_status "error" "Could not download $KEYRING_URL"
        return 1
    }
    if ! dpkg-deb -x "$workdir/keyring.deb" "$workdir/pkg" ||
        ! dpkg-deb -e "$workdir/keyring.deb" "$workdir/ctl"; then
        print_status "error" "Downloaded keyring is not a valid .deb"
        return 1
    fi

    # apt runs the package's control scripts as root and unpacks every file it
    # ships, so refuse anything beyond what the published package contains.
    # Anything that is not an allowed regular file (symlinks included) or one
    # of the directories leading to them is listed as extra.
    local extras
    extras="$(
        find "$workdir/ctl" ! -type d ! \( -type f \( -path "$workdir/ctl/control" \
            -o -path "$workdir/ctl/md5sums" -o -path "$workdir/ctl/prerm" \) \) -printf 'ctl/%P\n'
        find "$workdir/pkg" ! -type d ! \( -type f \( -path "$workdir/pkg/$KEYRING_KEY_PATH" \
            -o -path "$workdir/pkg/$KEYRING_SOURCES_PATH" \
            -o -path "$workdir/pkg/usr/share/doc/$KEYRING_PACKAGE/*" \) \) -printf 'pkg/%P\n'
        find "$workdir/pkg" -mindepth 1 -type d \
            ! -path "$workdir/pkg/etc" ! -path "$workdir/pkg/etc/apt" ! -path "$workdir/pkg/etc/apt/sources.list.d" \
            ! -path "$workdir/pkg/usr" ! -path "$workdir/pkg/usr/share" ! -path "$workdir/pkg/usr/share/doc" \
            ! -path "$workdir/pkg/usr/share/doc/$KEYRING_PACKAGE" ! -path "$workdir/pkg/usr/share/keyrings" \
            -printf 'pkg/%P/\n'
    )"
    if [ -n "$extras" ]; then
        print_status "error" "Keyring package has unexpected content (${extras//$'\n'/ }) — not installing"
        return 1
    fi

    # dpkg applies the archive's owner and mode to every entry, directories
    # included, so read them from the archive itself: root/root, no group- or
    # world-write, no setuid/setgid/sticky.
    local listing bad
    listing="$(dpkg-deb -c "$workdir/keyring.deb")" || {
        print_status "error" "Could not list the keyring package — not installing"
        return 1
    }
    bad="$(awk '$2 != "root/root" || $1 !~ /^[-d][r-][w-][x-][r-]-[x-][r-]-[x-]$/ {print $NF}' <<<"$listing")"
    if [ -n "$bad" ]; then
        print_status "error" "Keyring package has entries with unsafe owner or mode (${bad//$'\n'/ }) — not installing"
        return 1
    fi

    local field want
    while IFS='|' read -r field want; do
        if [ "$(dpkg-deb -f "$workdir/keyring.deb" "$field")" != "$want" ]; then
            print_status "error" "Keyring control field $field differs from the published '$want' — not installing"
            return 1
        fi
    done <<<"$KEYRING_CONTROL_FIELDS"

    if [ "$(<"$workdir/ctl/prerm")" != "$KEYRING_PRERM" ]; then
        print_status "error" "Keyring prerm differs from the published one — not installing"
        return 1
    fi
    # The sources entry is what apt will trust the key for: only https lines
    # signed-by this key, so no trusted=yes and no other keyring.
    if grep -Ev '^[[:space:]]*(#.*)?$' "$workdir/pkg/$KEYRING_SOURCES_PATH" 2>/dev/null |
        grep -Evq "$KEYRING_SOURCES_RE"; then
        print_status "error" "Keyring sources entry is not https + signed-by the pinned key — not installing"
        return 1
    fi

    # Primary-key fingerprints only (a primary's subkeys follow it), and the
    # keyring must hold exactly the pinned one: apt trusts every key in the file.
    local fingerprints
    mkdir -m 700 "$workdir/gnupg"
    fingerprints="$(gpg --homedir "$workdir/gnupg" --show-keys --with-colons "$workdir/pkg/$KEYRING_KEY_PATH" 2>/dev/null |
        awk -F: '/^pub/ {want=1; next} /^sub/ {want=0} want && /^fpr/ {print $10; want=0}')"
    if [ "$fingerprints" != "$KEYRING_FINGERPRINT" ]; then
        print_status "error" "Keyring fingerprint mismatch (got '${fingerprints:-none}', expected only $KEYRING_FINGERPRINT) — not installing (if Synaptics rotated its key, update KEYRING_FINGERPRINT)"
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
    FRESH_INSTALL=1
}

verify_installation() {
    print_status "info" "Verifying installation..."
    local ok=true level=error
    # Right after a fresh install a not-yet-loaded module is expected, so it
    # is not shown as an error (see verify_or_report_pending).
    [ "${FRESH_INSTALL:-0}" = "1" ] && level=warning

    if lsmod | grep -q '^evdi'; then
        print_status "success" "evdi kernel module is loaded"
    else
        print_status "$level" "evdi kernel module is not loaded (check 'dkms status'; with Secure Boot it must be signed)"
        ok=false
    fi

    if systemctl is-active --quiet "$DRIVER_PACKAGE"; then
        print_status "success" "$DRIVER_PACKAGE service is active"
    else
        print_status "$level" "$DRIVER_PACKAGE service is not active (journalctl -u $DRIVER_PACKAGE)"
        ok=false
    fi

    if $ok; then
        return 0
    fi
    return 1
}

# Nothing was installed under DRY_RUN, so there is nothing to verify. Right
# after a fresh install evdi may not be loaded until the dock is replugged or
# the machine reboots: that is reported as pending (exit 0), while the same
# failure on a re-run of an installed driver is a real failure (exit 1).
verify_or_report_pending() {
    if [ "${DRY_RUN:-0}" = "1" ]; then
        print_status "info" "Dry run — skipping verification"
        return 0
    fi
    verify_installation && return 0

    if [ "${FRESH_INSTALL:-0}" = "1" ]; then
        print_status "warning" "Fresh install: replug the dock or reboot, then re-run 'make setup_displaylink' to verify"
        return 0
    fi
    print_status "info" "If the DKMS build is missing for this kernel, try: sudo dkms autoinstall; then replug the dock or reboot"
    return 1
}

# --- Main Execution ---
main() {
    print_status "info" "Starting DisplayLink setup"

    detect_displaylink
    warn_secure_boot
    install_driver || exit 1
    verify_or_report_pending || exit 1

    print_status "success" "DisplayLink setup completed"
}

main "$@"
