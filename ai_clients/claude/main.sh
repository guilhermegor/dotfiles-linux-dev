#!/bin/bash
# Claude Code setup orchestrator.
# Run with no args for an interactive menu, or pass step names directly:
#   ./main.sh all
#   ./main.sh settings slash_commands claude_md rules
#   ./main.sh marketplaces plugins

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

source "$SCRIPT_DIR/../lib/utils.sh"
source "$SCRIPT_DIR/../lib/upstream_guard.sh"
CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
source "$SCRIPT_DIR/lib/prerequisites.sh"
source "$SCRIPT_DIR/lib/settings.sh"
source "$SCRIPT_DIR/lib/hooks.sh"
source "$SCRIPT_DIR/lib/state_sync.sh"
source "$SCRIPT_DIR/lib/marketplaces.sh"
source "$SCRIPT_DIR/lib/plugins.sh"
source "$SCRIPT_DIR/lib/install_lsp_servers.sh"
source "$SCRIPT_DIR/lib/slash_commands.sh"
source "$SCRIPT_DIR/lib/skills.sh"
source "$SCRIPT_DIR/lib/agents.sh"
source "$SCRIPT_DIR/lib/claude_md.sh"
source "$SCRIPT_DIR/../lib/shared_agents_md.sh"
source "$SCRIPT_DIR/lib/rules.sh"
source "$SCRIPT_DIR/lib/mcp_servers.sh"
source "$SCRIPT_DIR/lib/profiles.sh"
source "$SCRIPT_DIR/lib/claude_mem.sh"
source "$SCRIPT_DIR/lib/prune.sh"
source "$SCRIPT_DIR/lib/ladder_identity.sh"

# ── Step registry ─────────────────────────────────────────────────────────────
# Each entry: "key|label|function_or_block"
# Steps that are pure function calls map directly; compound steps use helpers.

run_marketplaces() {
    register_marketplace "claude-plugins-official" "anthropics/claude-plugins-official"
    register_marketplace "claude-skills"           "anthropics/skills"
    register_marketplace "claude-hud"              "jarrodwatts/claude-hud"
    register_marketplace "context-mode"            "mksglu/context-mode"
    register_marketplace "claude-mem"              "thedotmack/claude-mem"
    register_marketplace "ponytail"                "DietrichGebert/ponytail"
}

run_plugins() {
    # Explicit removals — demote before promoting to enforce desired state.
    # Owner removed these three on 2026-11-20: enabled but never installed (no cache).
    demote_plugin_from_user_scope "supabase-postgres-best-practices@claude-plugins-official"
    demote_plugin_from_user_scope "senior-prompt-engineer@claude-plugins-official"
    demote_plugin_from_user_scope "clean-code@claude-plugins-official"

    promote_plugin_to_user_scope "superpowers@claude-plugins-official"        "superpowers"        "claude-plugins-official"
    promote_plugin_to_user_scope "claude-hud@claude-hud"                      "claude-hud"         "claude-hud"
    # codex-plugin-cc / copilot-plugin-cc removed (dotfiles-linux-dev#147): no plugin by
    # that name exists in claude-plugins-official (verified against all 291
    # published plugins) or any other registered marketplace. Codex CLI is
    # installed as a real binary via ai_clients/codex/ instead (dotfiles-linux-dev#145);
    # no equivalent Copilot or Kimi runtime exists to wire up.
    # LSPs — typescript-lsp covers JS, TS, JSX (.jsx), and TSX (.tsx). Only plugins that
    # the marketplace lists and that declare a server stay enabled (check_lsp_servers.sh);
    # html/css/json/yaml/toml/SQL/mongodb-lsp exist nowhere upstream (#1026).
    promote_plugin_to_user_scope "pyright-lsp@claude-plugins-official"        "pyright-lsp"        "claude-plugins-official"
    promote_plugin_to_user_scope "typescript-lsp@claude-plugins-official"     "typescript-lsp"     "claude-plugins-official"
    # Skills
    promote_plugin_to_user_scope "security-guidance@claude-plugins-official"  "security-guidance"  "claude-plugins-official"
    promote_plugin_to_user_scope "code-review@claude-plugins-official"         "code-review"        "claude-plugins-official"
    promote_plugin_to_user_scope "code-simplifier@claude-plugins-official"     "code-simplifier"    "claude-plugins-official"
    promote_plugin_to_user_scope "feature-dev@claude-plugins-official"         "feature-dev"        "claude-plugins-official"
    promote_plugin_to_user_scope "learning-output-style@claude-plugins-official" "learning-output-style" "claude-plugins-official"
    promote_plugin_to_user_scope "pr-review-toolkit@claude-plugins-official"   "pr-review-toolkit"  "claude-plugins-official"
    promote_plugin_to_user_scope "frontend-design@claude-plugins-official"     "frontend-design"    "claude-plugins-official"
    # Context mode — standalone GitHub repo, bootstrapped automatically
    bootstrap_plugin "context-mode@context-mode" "context-mode" "context-mode" "mksglu/context-mode"
    # claude-mem — standalone GitHub repo, bootstrapped automatically
    bootstrap_plugin "claude-mem@claude-mem" "claude-mem" "claude-mem" "thedotmack/claude-mem"
    # ponytail — lazy senior dev mode; standalone GitHub repo, bootstrapped automatically
    bootstrap_plugin "ponytail@ponytail" "ponytail" "ponytail" "DietrichGebert/ponytail"
}

STEPS=(
    "settings|Configure settings.json"
    "hooks|Install hook scripts (SessionStart context, ...)"
    "slash_commands|Install custom slash commands"
    "skills|Install user skills"
    "agents|Install pipeline agents"
    "claude_md|Install global CLAUDE.md"
    "shared_agents_md|Install shared agent-agnostic AGENTS.md"
    "rules|Install language rules (python.md, ...)"
    "marketplaces|Register plugin marketplaces"
    "plugins|Promote plugins to user scope"
    "statusline|Configure the claude-hud statusLine (after plugins)"
    "mcp_servers|Install MCP servers"
    "profiles|Install the claude-profile session launcher"
    "claude_mem|Configure claude-mem mode"
    "prune|Prune orphaned artifacts (asks before removing)"
    "state_sync|Link private AI-state repo (memories, tasks, specs) + ai-state-sync command"
    "ladder_identity|Prepare the review-ladder App identity (~/.config/ladder)"
    "lsp_servers|Install language servers for enabled *-lsp plugins"
)

dispatch_step() {
    local key="$1"
    case "$key" in
        settings)       configure_settings ;;
        hooks)          install_hooks ;;
        slash_commands) install_slash_commands ;;
        skills)         install_skills ;;
        agents)         install_agents ;;
        claude_md)      install_claude_md ;;
        shared_agents_md) install_shared_agents_md "$CLAUDE_DIR/AGENTS.md" ;;
        rules)          install_rules ;;
        marketplaces)   print_status "section" "REGISTERING MARKETPLACES"    && run_marketplaces ;;
        plugins)        print_status "section" "PROMOTING PLUGINS TO USER SCOPE" && run_plugins ;;
        statusline)     print_status "section" "CONFIGURING CLAUDE-HUD STATUSLINE" && configure_statusline ;;
        lsp_servers)    print_status "section" "INSTALLING LSP SERVERS" && install_lsp_servers ;;
        mcp_servers)    install_mcp_servers ;;
        profiles)       install_profiles ;;
        claude_mem)     configure_claude_mem ;;
        prune)          prune_orphans ;;
        state_sync)     setup_state_sync ;;
        ladder_identity) setup_ladder_identity ;;
        *) print_status "error" "Unknown step: $key"; return 1 ;;
    esac
}

STEP_FAILURES=()

# Runs one step in a subshell so a failure cannot abort the steps after it.
# The subshell keeps `set -e`; it must not be an `if`/`||` condition, where
# bash silently turns errexit off inside it. Failures land in STEP_FAILURES.
run_step_isolated() {
    local key="$1" rc=0
    set +e
    ( set -e; dispatch_step "$key" )
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        STEP_FAILURES+=("$key")
        print_status "warning" "Step failed: $key (exit code $rc) — continuing"
    fi
    return 0
}

# Runs the given step keys in order, isolating each one.
run_steps() {
    local key
    for key in "$@"; do
        run_step_isolated "$key"
    done
}

report_step_failures() {
    [ ${#STEP_FAILURES[@]} -eq 0 ] && return 0
    print_status "section" "STEP FAILURES"
    print_status "warning" "${#STEP_FAILURES[@]} step(s) failed:"
    local f
    for f in "${STEP_FAILURES[@]}"; do
        print_status "error" "  - $f"
    done
    print_status "info" "See log file for details: $LOG_FILE"
    return 1
}

# Runs every STEPS entry in registry order (menu "a" and "./main.sh all").
run_all_steps() {
    local entry keys=()
    for entry in "${STEPS[@]}"; do
        keys+=("${entry%%|*}")
    done
    run_steps "${keys[@]}"
}

# ── Interactive menu ───────────────────────────────────────────────────────────

show_menu() {
    echo ""
    echo -e "${MAGENTA}========================================${NC}"
    echo -e "${MAGENTA} CLAUDE CODE SETUP — Select steps${NC}"
    echo -e "${MAGENTA}========================================${NC}"
    echo ""
    local i=1
    for entry in "${STEPS[@]}"; do
        local label="${entry#*|}"
        echo "  $i) $label"
        (( i++ ))
    done
    echo ""
    echo "  a) All of the above"
    echo "  q) Quit"
    echo ""
}

interactive_menu() {
    local selected=()

    while true; do
        show_menu
        read -rp "Enter numbers separated by spaces (e.g. 1 3), or a/q: " input || [[ -n "$input" ]] || { print_status "info" "No input (stdin closed); exiting."; exit 0; }

        case "$input" in
            q|Q) print_status "info" "Aborted."; exit 0 ;;
            a|A) echo ""; run_all_steps; return 0 ;;
            *)
                selected=()
                local valid=true
                for token in $input; do
                    if [[ "$token" =~ ^[0-9]+$ ]] && (( token >= 1 && token <= ${#STEPS[@]} )); then
                        selected+=("${STEPS[$((token-1))]%%|*}")
                    else
                        print_status "error" "Invalid choice: $token"
                        valid=false
                        break
                    fi
                done
                $valid && [ ${#selected[@]} -gt 0 ] && break
                ;;
        esac
    done

    echo ""
    run_steps "${selected[@]}"
}

# ── Entry point ───────────────────────────────────────────────────────────────

main() {
    ai_clients_upstream_guard || exit 1
    print_status "section" "CLAUDE CODE CONFIGURATION SCRIPT"
    print_status "info" "Log: $LOG_FILE"
    print_status "info" "Claude dir: $CLAUDE_DIR"

    check_prerequisites

    if [ $# -eq 0 ]; then
        interactive_menu
    elif [ "$1" = "all" ]; then
        run_all_steps
    else
        run_steps "$@"
    fi

    if ! report_step_failures; then
        print_status "error" "Claude Code configuration finished with failures"
        exit 1
    fi

    print_status "section" "DONE"
    print_status "success" "Claude Code configuration applied to: $CLAUDE_DIR"
    print_status "info"    "Restart Claude Code for all changes to take effect"
}

# Sourcing (tests) loads the registry without running it.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
