#!/usr/bin/env bats
#
# Unit tests for the keyed installers (_install_tavily, _install_context7) in
# ai_clients/claude/lib/mcp_servers.sh. `claude` is a stub that logs every call
# to $CLAUDE_LOG, answers `mcp list` from $CLAUDE_MCP_LIST and `mcp get` from
# $CLAUDE_MCP_GET. All keys are fake.

setup() {
    print_status() { echo "[$1] $2"; }

    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    TEST_TMP="$(mktemp -d)"
    CLAUDE_LOG="$TEST_TMP/claude.log"
    CLAUDE_MCP_LIST=""
    CLAUDE_MCP_GET=""
    ENV_FILE="$TEST_TMP/.env"
    : > "$CLAUDE_LOG"

    claude() {
        echo "claude $*" >> "$CLAUDE_LOG"
        if [ "$1" = "mcp" ] && [ "$2" = "list" ]; then
            printf '%s' "$CLAUDE_MCP_LIST"
        elif [ "$1" = "mcp" ] && [ "$2" = "get" ]; then
            printf '%s' "$CLAUDE_MCP_GET"
        elif [ "$1" = "mcp" ] && [ "$2" = "add" ]; then
            echo "Added server with $*"
        fi
    }
    export -f claude

    source "$REPO_ROOT/ai_clients/claude/lib/mcp_servers.sh"
}

teardown() {
    rm -rf "$TEST_TMP"
}

no_claude_call() {
    run grep -q -- "mcp $1" "$CLAUDE_LOG"
    [ "$status" -ne 0 ]
}

@test "tavily placeholder is skipped and never registered" {
    echo "TAVILY_API_KEY=KEY-GOES-HERE" > "$ENV_FILE"
    run _install_tavily "$ENV_FILE"
    [ "$status" -eq 0 ]
    [[ "$output" == *"skipping tavily"* ]]
    no_claude_call add
}

@test "tavily empty value is skipped" {
    echo "TAVILY_API_KEY=" > "$ENV_FILE"
    run _install_tavily "$ENV_FILE"
    [ "$status" -eq 0 ]
    [[ "$output" == *"skipping tavily"* ]]
    no_claude_call add
}

@test "tavily fresh key registers without printing the key" {
    echo "TAVILY_API_KEY=fake-tavily-new" > "$ENV_FILE"
    run _install_tavily "$ENV_FILE"
    [ "$status" -eq 0 ]
    grep -q -- "mcp add" "$CLAUDE_LOG"
    [[ "$output" != *"fake-tavily-new"* ]]
}

@test "tavily changed key is removed and re-registered, key not printed" {
    echo "TAVILY_API_KEY=fake-tavily-new" > "$ENV_FILE"
    CLAUDE_MCP_LIST="tavily: https://mcp.tavily.com/mcp/?tavilyApiKey=KEY-GOES-HERE"
    CLAUDE_MCP_GET="URL: https://mcp.tavily.com/mcp/?tavilyApiKey=KEY-GOES-HERE"
    run _install_tavily "$ENV_FILE"
    [ "$status" -eq 0 ]
    [[ "$output" == *"re-registered"* ]]
    grep -q -- "mcp remove --scope user tavily" "$CLAUDE_LOG"
    grep -q -- "tavilyApiKey=fake-tavily-new" "$CLAUDE_LOG"
    [[ "$output" != *"fake-tavily-new"* ]]
    [[ "$output" != *"KEY-GOES-HERE"* ]]
}

@test "tavily same key is left alone" {
    echo "TAVILY_API_KEY=fake-tavily-same" > "$ENV_FILE"
    CLAUDE_MCP_LIST="tavily: https://mcp.tavily.com/mcp/?tavilyApiKey=fake-tavily-same"
    CLAUDE_MCP_GET="URL: https://mcp.tavily.com/mcp/?tavilyApiKey=fake-tavily-same"
    run _install_tavily "$ENV_FILE"
    [ "$status" -eq 0 ]
    [[ "$output" == *"already registered"* ]]
    [[ "$output" != *"fake-tavily-same"* ]]
    no_claude_call add
    no_claude_call remove
}

@test "context7 placeholder is skipped and never registered" {
    echo "CONTEXT7_API_KEY=KEY-GOES-HERE" > "$ENV_FILE"
    run _install_context7 "$ENV_FILE"
    [ "$status" -eq 0 ]
    [[ "$output" == *"skipping context7"* ]]
    no_claude_call add
}

@test "context7 changed key is removed and re-registered, key not printed" {
    echo "CONTEXT7_API_KEY=fake-c7-new" > "$ENV_FILE"
    CLAUDE_MCP_LIST="context7: https://mcp.context7.com/mcp"
    CLAUDE_MCP_GET="Headers: CONTEXT7_API_KEY: fake-c7-old"
    run _install_context7 "$ENV_FILE"
    [ "$status" -eq 0 ]
    [[ "$output" == *"re-registered"* ]]
    grep -q -- "mcp remove --scope user context7" "$CLAUDE_LOG"
    grep -q -- "CONTEXT7_API_KEY: fake-c7-new" "$CLAUDE_LOG"
    [[ "$output" != *"fake-c7-new"* ]]
}

@test "context7 same key is left alone" {
    echo "CONTEXT7_API_KEY=fake-c7-same" > "$ENV_FILE"
    CLAUDE_MCP_LIST="context7: https://mcp.context7.com/mcp"
    CLAUDE_MCP_GET="Headers: CONTEXT7_API_KEY: fake-c7-same"
    run _install_context7 "$ENV_FILE"
    [ "$status" -eq 0 ]
    [[ "$output" == *"already registered"* ]]
    no_claude_call add
    no_claude_call remove
}
