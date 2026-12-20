#!/bin/bash
#
# drivers/lid_switch.sh
#
# Pins what closing the laptop lid does, so it does not depend on defaults a
# GNOME, systemd or Ubuntu update can change:
#   laptop alone (battery or charger) -> lock the session, never suspend
#   docked / external monitor         -> ignore: keeps running, monitors stay on
#
# logind decides per lid close, in this order: docked (a dock, or more than one
# display connected) -> HandleLidSwitchDocked; else on mains power ->
# HandleLidSwitchExternalPower; else HandleLidSwitch. ExternalPower falls back
# to HandleLidSwitch when unset; all three keys are written explicitly anyway. While an external monitor is attached gnome-settings-daemon
# also holds a "handle-lid-switch" inhibitor, which keeps logind out of it.
#
# Only a drop-in under /etc/systemd/logind.conf.d/ is written; /etc/systemd/
# logind.conf itself is never edited. Re-running with the drop-in already in
# place changes nothing. logind re-reads its config on SIGHUP, so no reboot or
# logout is needed, and a desktop without a lid switch is skipped.
#
# "Docked" is only detected once the external display is recognised, so
# DisplayLink monitors need their driver working (#1324) to count.
#
# Usage:
#   bash drivers/lid_switch.sh
# Overridable for tests: LOGIND_DROPIN_DIR, LID_DIR.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "$REPO_ROOT/lib/common.sh"

DROPIN_DIR="${LOGIND_DROPIN_DIR:-/etc/systemd/logind.conf.d}"
DROPIN_FILE="$DROPIN_DIR/50-lid-switch.conf"
LID_DIR="${LID_DIR:-/proc/acpi/button/lid}"

DROPIN_CONTENT='# Managed by dotfiles-dev drivers/lid_switch.sh — re-run it to restore.
[Login]
HandleLidSwitch=lock
HandleLidSwitchExternalPower=lock
HandleLidSwitchDocked=ignore'

run_root() {
    if [ "$(id -u)" -eq 0 ]; then "$@"; else sudo "$@"; fi
}

# logind has no ExecReload; SIGHUP is its documented way to re-read the config.
reload_logind() {
    if run_root systemctl kill -s HUP --kill-whom=main systemd-logind; then
        print_status "success" "logind reloaded — lid behavior is active now"
    else
        print_status "warning" "Could not signal systemd-logind — takes effect on next boot"
    fi
}

write_dropin() {
    local backup
    run_root mkdir -p "$DROPIN_DIR"
    if [ -f "$DROPIN_FILE" ]; then
        # A .bak-* name does not end in .conf, so logind never reads it.
        backup="${DROPIN_FILE}.bak-$(date +%Y%m%d%H%M%S)"
        run_root cp -p "$DROPIN_FILE" "$backup"
        print_status "success" "Backed up ${DROPIN_FILE} to ${backup}"
    fi
    printf '%s\n' "$DROPIN_CONTENT" | run_root tee "$DROPIN_FILE" > /dev/null
    run_root chmod 0644 "$DROPIN_FILE"
}

# gnome-settings-daemon can take its own handle-lid-switch inhibitor and then
# suspends per these keys regardless of logind (default: suspend), so pin them.
pin_gnome_lid_actions() {
    local key
    command -v gsettings > /dev/null || return 0
    for key in lid-close-ac-action lid-close-battery-action; do
        # Read back: without a session bus gsettings "succeeds" on a throwaway backend.
        gsettings set org.gnome.settings-daemon.plugins.power "$key" nothing 2> /dev/null || true
        if [ "$(gsettings get org.gnome.settings-daemon.plugins.power "$key" 2> /dev/null)" = "'nothing'" ]; then
            print_status "success" "GNOME $key = nothing"
        else
            print_status "warning" "Could not set GNOME $key (no session bus?)"
        fi
    done
}

main() {
    print_status "section" "LAPTOP LID BEHAVIOR"

    if [ ! -d "$LID_DIR" ]; then
        print_status "info" "No lid switch found (desktop?) — nothing to pin"
        return 0
    fi

    if [ "$(cat "$DROPIN_FILE" 2>/dev/null)" = "$DROPIN_CONTENT" ]; then
        print_status "success" "Lid behavior already pinned in $DROPIN_FILE"
    else
        write_dropin
        if [ "$(cat "$DROPIN_FILE" 2>/dev/null)" != "$DROPIN_CONTENT" ]; then
            print_status "error" "$DROPIN_FILE does not hold the expected content after writing"
            return 1
        fi
        reload_logind
    fi

    pin_gnome_lid_actions

    print_status "config" "alone, on battery: lock (never suspend)"
    print_status "config" "alone, on charger: lock (never suspend)"
    print_status "config" "docked / external monitor: ignore (keeps running)"
}

main "$@"
