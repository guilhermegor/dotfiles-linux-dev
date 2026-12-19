#!/bin/bash
# Registers external plugin marketplaces. With the claude CLI the clone is
# fetched too; without it only known_marketplaces.json is written.

# True when the registered entry's installLocation is an existing directory.
_marketplace_clone_present() {
    local location
    location=$(jq -r --arg id "$1" '.[$id].installLocation // empty' "$2" 2>/dev/null)
    [ -n "$location" ] && [ -d "$location" ]
}

# Fetch through the CLI. No timeout: the claude-mem clone is large and takes
# more than two minutes.
_marketplace_fetch_via_cli() {
    local marketplace_id="$1"
    local github_repo="$2"
    local registered="$3"

    if [ "$registered" -eq 1 ]; then
        print_status "info" "Marketplace clone missing, fetching: $marketplace_id"
        claude plugin marketplace update "$marketplace_id" < /dev/null \
            >> "${LOG_FILE:-/dev/null}" 2>&1
    else
        print_status "info" "Adding marketplace: $marketplace_id ..."
        claude plugin marketplace add "$github_repo" < /dev/null \
            >> "${LOG_FILE:-/dev/null}" 2>&1
    fi
}

register_marketplace() {
    local marketplace_id="$1"
    local github_repo="$2"

    local marketplaces_file="$CLAUDE_DIR/plugins/known_marketplaces.json"
    mkdir -p "$CLAUDE_DIR/plugins"

    [ -f "$marketplaces_file" ] || echo '{}' > "$marketplaces_file"

    local registered=0
    if jq -e --arg id "$marketplace_id" '.[$id]' "$marketplaces_file" &>/dev/null; then
        registered=1
    fi

    if command -v claude > /dev/null 2>&1; then
        if [ "$registered" -eq 1 ] && _marketplace_clone_present "$marketplace_id" "$marketplaces_file"; then
            print_status "warning" "Marketplace already registered: $marketplace_id"
            return 0
        fi
        if _marketplace_fetch_via_cli "$marketplace_id" "$github_repo" "$registered"; then
            print_status "success" "Marketplace fetched: $marketplace_id → $github_repo"
            return 0
        fi
        print_status "error" "claude plugin marketplace failed for $marketplace_id"
        return 0
    fi

    if [ "$registered" -eq 1 ]; then
        print_status "warning" "Marketplace already registered: $marketplace_id"
        return 0
    fi

    local entry
    entry=$(jq -n \
        --arg repo "$github_repo" \
        --arg location "$CLAUDE_DIR/plugins/marketplaces/$marketplace_id" \
        --arg updated "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" \
        '{
            source: {source: "github", repo: $repo},
            installLocation: $location,
            lastUpdated: $updated
        }')

    jq --arg id "$marketplace_id" --argjson entry "$entry" \
        '. + {($id): $entry}' \
        "$marketplaces_file" > "${marketplaces_file}.tmp" \
        && mv "${marketplaces_file}.tmp" "$marketplaces_file"

    print_status "success" "Registered marketplace: $marketplace_id → $github_repo"
}
