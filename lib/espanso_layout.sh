#!/bin/bash
#
# lib/espanso_layout.sh
#
# Keep Espanso's Wayland keyboard layout in step with the GNOME input source
# (dotfiles-linux-dev#1278).
#
# GNOME stores a layout and its variant as one string, `us+alt-intl`. Espanso's
# Wayland detection reads that string as a layout NAME, xkbcommon cannot find
# `symbols/alt-intl`, the detect thread panics and the service restarts every
# few seconds. The documented override is `keyboard_layout` in
# config/default.yml with `layout` and `variant` as separate fields.
#
# Public API:
#   espanso_split_layout <source>      prints "<layout>" and, if any, "<variant>"
#   espanso_first_input_source         first xkb source of org.gnome.desktop.input-sources
#   espanso_write_keyboard_layout <source>
#   espanso_sync_layout                Wayland only: write from the GNOME source
#   espanso_service_stays_up [action]  start/restart, then require it to stay up
#   espanso_apply_and_verify           restart when running, else start; then verify
#
# Our block is the marker comment plus the `keyboard_layout:` mapping under it.
# Only that block is ever replaced; a `keyboard_layout:` key without the marker
# is the user's and is left alone.
#
# Overridable for tests:
#   ESPANSO_CONFIG_FILE      default ${XDG_CONFIG_HOME:-$HOME/.config}/espanso/config/default.yml
#   ESPANSO_STABLE_SECS      seconds the service must stay up (default 5)
#   ESPANSO_LAYOUT_CHANGED   set to 1 when the file was rewritten
#
# Depends on print_status and command_exists (lib/common.sh).

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    echo "lib/espanso_layout.sh is meant to be sourced, not executed." >&2
    exit 1
fi

if [ -n "${_DOTFILES_ESPANSO_LAYOUT_LOADED:-}" ]; then
    return 0
fi
_DOTFILES_ESPANSO_LAYOUT_LOADED=1

readonly ESPANSO_LAYOUT_MARKER="dotfiles-linux-dev espanso layout fix"

_espanso_config_file() {
    printf '%s\n' "${ESPANSO_CONFIG_FILE:-${XDG_CONFIG_HOME:-$HOME/.config}/espanso/config/default.yml}"
}

espanso_split_layout() {
    local source="$1"

    printf '%s\n' "${source%%+*}"
    if [[ "$source" == *+* ]]; then
        printf '%s\n' "${source#*+}"
    fi
}

espanso_first_input_source() {
    local raw

    raw="$(gsettings get org.gnome.desktop.input-sources sources 2>/dev/null)" || return 1
    grep -oE "\('xkb', '[^']*'\)" <<< "$raw" | head -n 1 | sed -E "s/^\('xkb', '([^']*)'\)$/\1/"
}

# Read the config into _ESPANSO_KEPT (lines outside our block). Returns 1 when
# a keyboard_layout key that is not ours is present.
_espanso_read_without_our_block() {
    local file="$1"
    local line
    local in_block=0
    local pending=""
    local has_pending=0

    _ESPANSO_KEPT=()
    [ -f "$file" ] || return 0

    while IFS= read -r line || [ -n "$line" ]; do
        if [ "$in_block" -eq 1 ]; then
            if [[ "$line" =~ ^[[:space:]]+[^[:space:]#] ]]; then
                continue
            fi
            in_block=0
        fi
        if [ "$has_pending" -eq 1 ]; then
            has_pending=0
            if [[ "$line" =~ ^keyboard_layout: ]]; then
                in_block=1
                continue
            fi
            _ESPANSO_KEPT+=("$pending")
        fi
        if [[ "$line" == "#"*"$ESPANSO_LAYOUT_MARKER"* ]]; then
            pending="$line"
            has_pending=1
            continue
        fi
        if [[ "$line" =~ ^keyboard_layout: ]]; then
            return 1
        fi
        _ESPANSO_KEPT+=("$line")
    done < "$file"
    [ "$has_pending" -eq 1 ] && _ESPANSO_KEPT+=("$pending")
    return 0
}

# Print the file we want: kept lines, one blank line, then our block.
_espanso_render() {
    local source="$1"
    local layout="$2"
    local variant="$3"
    local -i last=${#_ESPANSO_KEPT[@]}
    local i

    while [ "$last" -gt 0 ] && [ -z "${_ESPANSO_KEPT[last - 1]//[[:space:]]/}" ]; do
        last=$((last - 1))
    done
    for ((i = 0; i < last; i++)); do
        printf '%s\n' "${_ESPANSO_KEPT[i]}"
    done
    [ "$last" -eq 0 ] || printf '\n'
    printf '# %s, split for Espanso on Wayland (%s)\n' "$source" "$ESPANSO_LAYOUT_MARKER"
    printf 'keyboard_layout:\n  layout: %s\n' "$layout"
    [ -z "$variant" ] || printf '  variant: %s\n' "$variant"
}

espanso_write_keyboard_layout() {
    local source="$1"
    local file
    local layout
    local variant=""
    local new

    file="$(_espanso_config_file)"
    { read -r layout; read -r variant; } < <(espanso_split_layout "$source") || true
    if [ -z "$layout" ]; then
        print_status "warning" "No layout in input source '$source'; leaving $file unchanged"
        return 0
    fi

    if ! _espanso_read_without_our_block "$file"; then
        print_status "info" "keyboard_layout already set by hand in $file; leaving it alone"
        return 0
    fi

    new="$(_espanso_render "$source" "$layout" "$variant")"
    if [ -f "$file" ] && [ "$new" = "$(cat "$file")" ]; then
        print_status "success" "espanso keyboard_layout already $layout${variant:+/$variant}"
        return 0
    fi

    mkdir -p "$(dirname "$file")" || return 1
    printf '%s\n' "$new" > "$file" || return 1
    ESPANSO_LAYOUT_CHANGED=1
    print_status "success" "espanso keyboard_layout set to $layout${variant:+/$variant} in $file"
}

# Wayland only: X11 detection reads the layout through other means and needs no
# override. A non-xkb first source (ibus) has no layout/variant to split.
espanso_sync_layout() {
    export ESPANSO_LAYOUT_CHANGED=0
    [ "${XDG_SESSION_TYPE:-}" = "wayland" ] || return 0
    command_exists gsettings || return 0

    local source
    source="$(espanso_first_input_source)" || return 0
    [ -n "$source" ] || return 0
    espanso_write_keyboard_layout "$source"
}

_espanso_running() {
    [ "$(espanso status 2>&1)" = "espanso is running" ]
}

# Run `espanso <action>` (start by default), then require the service to be up
# now and still up after ESPANSO_STABLE_SECS. systemd restarts a crashing
# service every few seconds, so one early check proves nothing.
espanso_service_stays_up() {
    local action="${1:-start}"
    local secs="${ESPANSO_STABLE_SECS:-5}"
    local out
    local last

    out="$(espanso "$action" 2>&1)" || true
    sleep "$secs"
    if _espanso_running; then
        sleep "$secs"
    fi
    if _espanso_running; then
        print_status "success" "espanso service is running"
        return 0
    fi

    last="$(espanso log 2>&1 | tail -n 1)"
    [ -n "$last" ] || last="$(printf '%s\n' "$out" | tail -n 1)"
    print_status "error" "espanso service is not staying up. Last log line: ${last:-none}"
    return 1
}

# Restart a running service so it rereads the config, otherwise start it; then
# require it to stay up.
espanso_apply_and_verify() {
    local action="start"

    if _espanso_running; then
        action="restart"
    fi
    espanso_service_stays_up "$action"
}
