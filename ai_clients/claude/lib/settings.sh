#!/bin/bash
# Writes ~/.claude/settings.json, merging base settings and optional statusLine.

# shellcheck source=../hooks/lib/dotfiles_dir.sh
source "$(dirname "${BASH_SOURCE[0]}")/../hooks/lib/dotfiles_dir.sh"

configure_settings() {
    print_status "section" "CONFIGURING CLAUDE SETTINGS"

    local settings_file="$CLAUDE_DIR/settings.json"
    local base_settings_file="$SCRIPT_DIR/settings.json"
    mkdir -p "$CLAUDE_DIR"

    if [ ! -f "$base_settings_file" ]; then
        print_status "error" "Base settings file not found: $base_settings_file"
        return 1
    fi

    if [ -f "$settings_file" ]; then
        cp "$settings_file" "${settings_file}.backup_$(date +%Y%m%d_%H%M%S)"
        print_status "success" "Backed up existing settings.json"
    fi

    local current='{}'
    if [ -f "$settings_file" ] && jq empty "$settings_file" 2>/dev/null; then
        current=$(cat "$settings_file")
    else
        echo '{}' > "$settings_file"
        print_status "info" "Created new settings.json"
    fi

    local base_settings
    base_settings=$(substitute_dotfiles_dir < "$base_settings_file") || {
        print_status "error" "Could not resolve the dotfiles checkout dir"
        return 1
    }

    # Merge: base_settings take priority over current (preserves any extra user keys).
    # This is additive-only — it can update a key source defines but can never
    # remove a key that exists only live (jq '*' never deletes). That is exactly
    # right for machine-local keys, and exactly wrong for a key deleted from
    # source: it silently stays behind forever. The "prune" step's
    # prune_settings_keys() (lib/prune.sh) is the delete path for the specific,
    # fully source-owned subtrees where that matters (e.g. enabledPlugins) —
    # see dotfiles-linux-dev#272.
    echo "$current" | jq --argjson base "$base_settings" '. * $base' > "${settings_file}.tmp"

    mv "${settings_file}.tmp" "$settings_file"
    print_status "config" "Settings written to: $settings_file"

    # claude-hud is installed later, by the plugins step; on a fresh machine
    # the statusline step after it writes the key (dotfiles-linux-dev#1234).
    if claude_hud_cache_present; then
        configure_statusline
    else
        print_status "info" "claude-hud not installed yet — the statusline step sets statusLine after plugins"
    fi
}

# True when at least one claude-hud version directory exists in the plugin cache.
claude_hud_cache_present() {
    compgen -G "$CLAUDE_DIR/plugins/cache/claude-hud/claude-hud/*/" > /dev/null 2>&1
}

# Writes the portable claude-hud statusLine into ~/.claude/settings.json.
# Runs on its own as the statusline step (after plugins), and from
# configure_settings when the cache already exists.
configure_statusline() {
    local settings_file="$CLAUDE_DIR/settings.json"

    if ! claude_hud_cache_present; then
        print_status "warning" "claude-hud cache not found — statusLine not set (did the claude-hud install in the plugins step fail?)"
        return 0
    fi

    mkdir -p "$CLAUDE_DIR"
    if [ ! -f "$settings_file" ] || ! jq empty "$settings_file" 2>/dev/null; then
        echo '{}' > "$settings_file"
    fi

    # Python avoids bash quoting corruption of the '"'"' awk trick when passed via jq --arg.
    python3 - "$settings_file" "${settings_file}.tmp" << 'PYEOF'
import json, sys

src, dst = sys.argv[1], sys.argv[2]
with open(src) as f:
    settings = json.load(f)

sq = "'"
cmd = (
    "bash -c " + sq +
    "plugin_dir=$(ls -d \"${CLAUDE_CONFIG_DIR:-$HOME/.claude}\"/plugins/cache/claude-hud/claude-hud/*/ 2>/dev/null"
    " | awk -F/ " + sq + '"' + sq + '"' + sq + "{ print $(NF-1) \"\\t\" $(0) }" + sq + '"' + sq + '"' + sq +
    " | sort -t. -k1,1n -k2,2n -k3,3n -k4,4n | tail -1 | cut -f2-);"
    "node_bin=$(command -v node 2>/dev/null"
    " || ls ~/.nvm/versions/node/*/bin/node 2>/dev/null | sort -V | tail -1"
    " || echo node);"
    " exec \"$node_bin\" \"${plugin_dir}dist/index.js\"" + sq
)

settings['statusLine'] = {'type': 'command', 'command': cmd}

with open(dst, 'w') as f:
    json.dump(settings, f, indent=2)
PYEOF
    mv "${settings_file}.tmp" "$settings_file"
    print_status "success" "statusLine configured (portable node resolution)"
    configure_hud_options
}

# Deep-merges config/claude-hud.json into the plugin's config.json (source keys
# win, live-only keys survive); an unparsable live file is left untouched
# (dotfiles-linux-dev#1335).
configure_hud_options() {
    local src="$SCRIPT_DIR/config/claude-hud.json"
    local dest="$CLAUDE_DIR/plugins/claude-hud/config.json"

    if ! jq -e 'type == "object"' "$src" > /dev/null 2>&1; then
        print_status "error" "claude-hud source options missing or not a JSON object: $src"
        return 1
    fi

    mkdir -p "$(dirname "$dest")"
    # A zero-byte file counts as missing; anything else must be one JSON object.
    if [ -s "$dest" ] && ! jq -e 'type == "object"' "$dest" > /dev/null 2>&1; then
        print_status "warning" "claude-hud config.json is not a JSON object, left untouched: $dest"
        return 0
    fi
    [ -s "$dest" ] || echo '{}' > "$dest"

    if ! jq --slurpfile base "$src" '. * $base[0]' "$dest" > "${dest}.tmp"; then
        rm -f "${dest}.tmp"
        print_status "error" "claude-hud options merge failed: $dest"
        return 1
    fi
    mv "${dest}.tmp" "$dest"
    print_status "success" "claude-hud options merged (weekly bar always shown)"
}
