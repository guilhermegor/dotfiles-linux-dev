#!/bin/bash
# Promotes installed plugins from project scope to user scope.
# Ensures plugins load globally across all projects.

# True when `claude plugin list` shows the plugin with no load error.
_plugin_loads_cleanly() {
    local plugin_key="$1"
    local listing
    listing=$(claude plugin list < /dev/null 2>&1) || return 1
    awk -v key="$plugin_key" '
        index($0, key) { seen = 1; inblock = 1; next }
        inblock && /^[[:space:]]*$/ { inblock = 0 }
        inblock && /failed to load/ { bad = 1 }
        END { exit (seen && !bad) ? 0 : 1 }
    ' <<< "$listing"
}

# Installs a plugin through the claude CLI; success is reported only once
# `claude plugin list` shows it without a load error.
_bootstrap_plugin_via_cli() {
    local plugin_key="$1"
    local marketplace_id="$2"
    local github_repo="$3"

    register_marketplace "$marketplace_id" "$github_repo" || return 1

    print_status "info" "Installing $plugin_key via claude CLI ..."
    if ! claude plugin install "$plugin_key" --scope user < /dev/null \
            >> "${LOG_FILE:-/dev/null}" 2>&1; then
        print_status "error" "claude plugin install failed for $plugin_key"
        return 1
    fi
    if ! _plugin_loads_cleanly "$plugin_key"; then
        print_status "error" "$plugin_key installed but fails to load (see: claude plugin list)"
        return 1
    fi
    print_status "success" "Installed: $plugin_key"
}

# Installs a plugin from a standalone GitHub repo (marketplace = single repo)
# and promotes it to user scope. Safe to re-run: a healthy plugin is left
# alone, a broken one is repaired. Without the claude CLI it falls back to
# cloning into the plugin cache by hand.
bootstrap_plugin() {
    local plugin_key="$1"      # e.g. context-mode@context-mode
    local plugin_name="$2"     # e.g. context-mode
    local marketplace_id="$3"  # e.g. context-mode
    local github_repo="$4"     # e.g. mksglu/context-mode

    if command -v claude > /dev/null 2>&1; then
        if _plugin_loads_cleanly "$plugin_key"; then
            promote_plugin_to_user_scope "$plugin_key" "$plugin_name" "$marketplace_id"
            return 0
        fi
        _bootstrap_plugin_via_cli "$plugin_key" "$marketplace_id" "$github_repo"
        return $?
    fi

    local cache_dir="$CLAUDE_DIR/plugins/cache/$marketplace_id/$plugin_name"
    local installed_file="$CLAUDE_DIR/plugins/installed_plugins.json"

    if compgen -G "$cache_dir/*/" > /dev/null 2>&1; then
        promote_plugin_to_user_scope "$plugin_key" "$plugin_name" "$marketplace_id"
        return 0
    fi

    print_status "info" "Bootstrapping $plugin_key from github.com/$github_repo ..."

    local tmp_dir
    tmp_dir=$(mktemp -d)

    if ! git clone --depth=1 --quiet \
            "https://github.com/$github_repo.git" "$tmp_dir" 2>/dev/null; then
        print_status "error" "Clone failed for github.com/$github_repo — skipping $plugin_key"
        rm -rf "$tmp_dir"
        return 1
    fi

    local version git_sha
    git_sha=$(git -C "$tmp_dir" rev-parse HEAD 2>/dev/null || true)
    version=$(jq -r '.version // empty' "$tmp_dir/package.json" 2>/dev/null || true)
    if [ -z "$version" ]; then
        version=$(git -C "$tmp_dir" describe --tags --abbrev=0 2>/dev/null || echo "1.0.0")
    fi

    mkdir -p "$cache_dir/$version"
    cp -r "$tmp_dir/." "$cache_dir/$version/"
    rm -rf "$tmp_dir"

    [ -f "$installed_file" ] || echo '{"plugins":{}}' > "$installed_file"

    local now entry
    now=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)
    entry=$(jq -n \
        --arg path "$cache_dir/$version" \
        --arg ver  "$version" \
        --arg sha  "$git_sha" \
        --arg now  "$now" \
        '{scope:"user",installPath:$path,version:$ver,installedAt:$now,lastUpdated:$now,gitCommitSha:$sha}')

    jq --arg key "$plugin_key" --argjson entry "$entry" \
        '.plugins[$key] = ((.plugins[$key] // []) + [$entry])' \
        "$installed_file" > "${installed_file}.tmp" \
        && mv "${installed_file}.tmp" "$installed_file"

    print_status "success" "Installed: $plugin_key (v$version)"
}

demote_plugin_from_user_scope() {
    local plugin_key="$1"
    local installed_file="$CLAUDE_DIR/plugins/installed_plugins.json"

    if [ ! -f "$installed_file" ]; then
        return 0
    fi

    local user_count
    user_count=$(jq -r --arg key "$plugin_key" \
        '.plugins[$key] // [] | map(select(.scope == "user")) | length' \
        "$installed_file" 2>/dev/null || echo "0")

    if [ "$user_count" -eq 0 ]; then
        return 0
    fi

    jq --arg key "$plugin_key" \
        'if (.plugins[$key] | map(select(.scope != "user")) | length) == 0
         then del(.plugins[$key])
         else .plugins[$key] = (.plugins[$key] | map(select(.scope != "user")))
         end' \
        "$installed_file" > "${installed_file}.tmp" \
        && mv "${installed_file}.tmp" "$installed_file"

    print_status "success" "Removed from user scope: $plugin_key"
}

# Count user-scope entries for a plugin key in installed_plugins.json.
_user_scope_count() {
    jq -r --arg key "$1" \
        '.plugins[$key] // [] | map(select(.scope == "user")) | length' \
        "$2" 2>/dev/null || echo "0"
}

# Best-effort `claude plugin install`; never fails the caller.
_install_plugin_via_cli() {
    local plugin_key="$1"

    command -v claude > /dev/null 2>&1 || return 0

    print_status "info" "Installing $plugin_key via claude CLI ..."
    if claude plugin install "$plugin_key" --scope user < /dev/null >> "${LOG_FILE:-/dev/null}" 2>&1; then
        print_status "success" "Installed: $plugin_key"
    else
        print_status "warning" "claude plugin install failed for $plugin_key"
    fi
    return 0
}

promote_plugin_to_user_scope() {
    local plugin_key="$1"      # e.g. superpowers@claude-plugins-official
    local plugin_name="$2"     # e.g. superpowers
    local marketplace_id="$3"  # e.g. claude-plugins-official

    local installed_file="$CLAUDE_DIR/plugins/installed_plugins.json"
    local attempted=0

    if [ ! -f "$installed_file" ]; then
        if ! command -v claude > /dev/null 2>&1; then
            print_status "warning" "installed_plugins.json not found and claude CLI absent — run: /plugin install $plugin_name"
            return 0
        fi
        # The CLI creates the file itself; no skeleton, so a failed install
        # leaves nothing behind.
        attempted=1
        _install_plugin_via_cli "$plugin_key"
        if [ ! -f "$installed_file" ]; then
            print_status "warning" "installed_plugins.json not found after install — run: /plugin install $plugin_name"
            return 0
        fi
        # Fresh install already reported success; stay quiet if it took.
        if [ "$(_user_scope_count "$plugin_key" "$installed_file")" -gt 0 ]; then
            return 0
        fi
    fi

    local user_count
    user_count=$(_user_scope_count "$plugin_key" "$installed_file")

    if [ "$user_count" -gt 0 ]; then
        print_status "warning" "Already at user scope: $plugin_key"
        return 0
    fi

    local cache_dir="$CLAUDE_DIR/plugins/cache/$marketplace_id/$plugin_name"
    if [ ! -d "$cache_dir" ]; then
        [ "$attempted" -eq 1 ] || _install_plugin_via_cli "$plugin_key"
        user_count=$(_user_scope_count "$plugin_key" "$installed_file")
        if [ "$user_count" -gt 0 ]; then
            return 0
        fi
        if [ ! -d "$cache_dir" ]; then
            print_status "warning" "Cache missing for $plugin_key — install it first in Claude Code"
            return 0
        fi
    fi

    local versioned_dir
    versioned_dir=$(ls -d "$cache_dir"/*/ 2>/dev/null | sort -V | tail -1)
    versioned_dir="${versioned_dir%/}"

    if [ -z "$versioned_dir" ]; then
        print_status "warning" "No cached version for $plugin_key"
        return 0
    fi

    local version
    version=$(basename "$versioned_dir")

    local git_sha
    git_sha=$(jq -r --arg key "$plugin_key" \
        '.plugins[$key] // [] | first | .gitCommitSha // ""' \
        "$installed_file")

    local entry
    entry=$(jq -n \
        --arg install_path "$versioned_dir" \
        --arg version "$version" \
        --arg sha "$git_sha" \
        --arg now "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" \
        '{
            scope: "user",
            installPath: $install_path,
            version: $version,
            installedAt: $now,
            lastUpdated: $now,
            gitCommitSha: $sha
        }')

    jq --arg key "$plugin_key" --argjson entry "$entry" \
        '.plugins[$key] = ((.plugins[$key] // []) + [$entry])' \
        "$installed_file" > "${installed_file}.tmp" \
        && mv "${installed_file}.tmp" "$installed_file"

    print_status "success" "Promoted to user scope: $plugin_key (v$version)"
}
