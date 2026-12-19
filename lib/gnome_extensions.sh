#!/bin/bash
#
# lib/gnome_extensions.sh
#
# Enable GNOME Shell extensions in a way that also works on Wayland (#1225).
#
# On Wayland the running shell scans the extension dirs only at login, so an
# extension installed in the same session is unknown to it and
# `gnome-extensions enable <uuid>` fails. Writing the uuid into
# org.gnome.shell enabled-extensions through gsettings works either way: the
# shell loads it at the next login.
#
# Public API:
#   gnome_extension_installed <uuid>   0 when the extension dir exists
#   gnome_extension_known_to_shell <uuid>
#   gnome_extension_add_to_enabled <uuid>
#   gnome_extension_enable <uuid> [label]
#
# Extension dirs (overridable for tests):
#   GNOME_EXTENSIONS_USER_DIR    default ${XDG_DATA_HOME:-$HOME/.local/share}/gnome-shell/extensions
#   GNOME_EXTENSIONS_SYSTEM_DIR  default /usr/share/gnome-shell/extensions
#
# Depends on print_status and run_or_echo (lib/common.sh).

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    echo "lib/gnome_extensions.sh is meant to be sourced, not executed." >&2
    exit 1
fi

if [ -n "${_DOTFILES_GNOME_EXTENSIONS_LOADED:-}" ]; then
    return 0
fi
_DOTFILES_GNOME_EXTENSIONS_LOADED=1

_gnome_ext_user_dir() {
    printf '%s\n' "${GNOME_EXTENSIONS_USER_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/gnome-shell/extensions}"
}

_gnome_ext_system_dir() {
    printf '%s\n' "${GNOME_EXTENSIONS_SYSTEM_DIR:-/usr/share/gnome-shell/extensions}"
}

gnome_extension_installed() {
    local uuid="$1"
    [ -n "$uuid" ] || return 1
    [ -d "$(_gnome_ext_user_dir)/$uuid" ] || [ -d "$(_gnome_ext_system_dir)/$uuid" ]
}

gnome_extension_known_to_shell() {
    command -v gnome-extensions >/dev/null 2>&1 || return 1
    gnome-extensions list 2>/dev/null | grep -qxF -- "$1"
}

# Prints the uuids of an org.gnome.shell string-array key, one per line.
# Accepts both "['a', 'b']" and the empty form "@as []".
_gnome_ext_list_get() {
    local raw item
    local -a items=()
    raw="$(gsettings get org.gnome.shell "$1" 2>/dev/null)" || return 1
    raw="${raw#@as }"
    raw="${raw#[}"
    raw="${raw%]}"
    IFS=',' read -ra items <<< "$raw"
    for item in "${items[@]}"; do
        item="${item//[\' ]/}"
        [ -n "$item" ] && printf '%s\n' "$item"
    done
    return 0
}

# Formats its arguments as a GVariant string array: ['a', 'b'].
_gnome_ext_list_format() {
    local out="" item
    for item in "$@"; do
        out+="${out:+, }'$item'"
    done
    printf '[%s]\n' "$out"
}

# Removes the uuid from org.gnome.shell disabled-extensions, where an entry
# would keep the shell from loading it even when it is listed as enabled.
_gnome_ext_drop_from_disabled() {
    local uuid="$1" current item
    local -a kept=()
    current="$(_gnome_ext_list_get disabled-extensions)" || return 0
    grep -qxF -- "$uuid" <<< "$current" || return 0
    while IFS= read -r item; do
        [ -n "$item" ] && [ "$item" != "$uuid" ] && kept+=("$item")
    done <<< "$current"
    gsettings set org.gnome.shell disabled-extensions "$(_gnome_ext_list_format "${kept[@]}")"
}

# Appends the uuid to org.gnome.shell enabled-extensions, keeping every
# existing entry. Idempotent: an uuid already listed is not added again.
gnome_extension_add_to_enabled() {
    local uuid="$1" current item
    local -a enabled=()
    [ -n "$uuid" ] || return 1
    command -v gsettings >/dev/null 2>&1 || return 1
    current="$(_gnome_ext_list_get enabled-extensions)" || return 1
    _gnome_ext_drop_from_disabled "$uuid" || return 1
    grep -qxF -- "$uuid" <<< "$current" && return 0
    while IFS= read -r item; do
        [ -n "$item" ] && enabled+=("$item")
    done <<< "$current"
    enabled+=("$uuid")
    gsettings set org.gnome.shell enabled-extensions "$(_gnome_ext_list_format "${enabled[@]}")"
}

# Enables an installed extension. Returns 0 when it is enabled, live or
# waiting for the next login (then prints one "log out and back in" note).
# Returns 1 only when the extension is not installed or the setting cannot
# be written.
gnome_extension_enable() {
    local uuid="$1" label="${2:-$1}"

    if [ "${DRY_RUN:-0}" = "1" ]; then
        run_or_echo gnome-extensions enable "$uuid"
        return 0
    fi

    if ! gnome_extension_installed "$uuid"; then
        print_status "error" "$label is not installed (no $uuid in $(_gnome_ext_user_dir) or $(_gnome_ext_system_dir))"
        return 1
    fi

    if gnome_extension_known_to_shell "$uuid" && gnome-extensions enable "$uuid" >/dev/null 2>&1; then
        print_status "success" "$label enabled"
        return 0
    fi

    if ! gnome_extension_add_to_enabled "$uuid"; then
        print_status "error" "Could not add $uuid to org.gnome.shell enabled-extensions"
        return 1
    fi
    print_status "success" "$label enabled (org.gnome.shell enabled-extensions)"
    print_status "config" "Log out and back in to load $label: GNOME Shell only picks up new extensions at login on Wayland"
    return 0
}
