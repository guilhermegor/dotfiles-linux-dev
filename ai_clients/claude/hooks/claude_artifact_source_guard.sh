#!/bin/bash
# PreToolUse (Write|Edit matcher) hook: block authoring a durable AI-client artifact directly into a
# live config dir (~/.claude, and the adopted clients' own live dirs), steering the edit to the
# version-controlled source under dotfiles-dev.
#
# Why this exists: these dirs are machine-local and non-symlinked — a command / skill / agent / rule /
# hook / global CLAUDE.md / shared AGENTS.md written there is lost on the next OS install and never
# reproduced by the installer. The "author in dotfiles-dev" rule is only advisory in CLAUDE.md; this
# hook makes it deterministic by refusing the Write/Edit and naming the correct source path.
#
# Hook I/O contract (same as commit_title_length_guard.sh): silent on stdout, speaks only through
# exit code + stderr — no lib/common.sh / print_status. It fails OPEN: no jq, no file_path, or a path
# that is not one of the guarded durable-artifact locations exits 0 and lets the write proceed.
#
# Deliberately NOT guarded in ~/.claude/ (meant to be written live, per the rule's exemptions):
#   * ~/.claude/projects/**  (project memory)   * ~/.claude/tasks/**  (lessons.md)
#   * ~/.claude/plans/**                          * settings*.json     * a project's own .claude/
# Only Write/Edit *tool* calls are caught; the correct deploy step (`cp` via Bash) is not, so
# "edit source, then cp into place" keeps working.
#
# Private include list (dotfiles-linux-dev#1183): a path covered by an entry in
# <claude dir>/ai-state-sync.include (#1126) lives only in the private AI-state repo and has no
# public source, so the guard lets it be written live: skills/, commands/ and agents/ only, never a
# path with a public source, and never the include file itself. A missing include file or lib = blocked.
#
# Other clients (dotfiles-linux-dev#346): Qwen, Copilot and Kimi Code each get exactly one guarded file —
# the shared AGENTS.md delivered by ai_clients/lib/shared_agents_md.sh, at whatever filename that CLI
# actually reads (copilot-instructions.md for Copilot; AGENTS.md for the rest). Everything else in
# those clients' live dirs (credentials, caches, session history, IDE locks) is unversioned machine
# state on purpose and stays unguarded. Kimi Code is not installed on this machine — its dir and
# override env var are unverified against a real install (see ai_clients/kimi/main.sh).

set -u

command -v jq >/dev/null 2>&1 || { echo "BLOCKED: jq not found in PATH - guard fails closed (#1162). Install jq from a terminal outside this session (e.g. sudo apt install jq)." >&2; exit 2; }

CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
QWEN_DIR="$HOME/.qwen"
COPILOT_DIR="${COPILOT_HOME:-$HOME/.copilot}"
KIMI_DIR="${KIMI_CODE_HOME:-$HOME/.kimi-code}"

# Lexically normalize a path: collapse repeated separators, drop "." components, and fold ".."
# against what precedes it. No filesystem access and no symlink resolution — the hook must decide
# identically whether or not the target exists yet, which is the usual case for a Write.
# Without this the routing below reads `~/.qwen/./AGENTS.md` as rel `./AGENTS.md`, misses the
# allowlist and exits 0 — the write then lands on the real file (measured, every client branch).
normalize_path() {
	local path="$1" lead="" comp out=() parts=()
	[[ "$path" == /* ]] && lead=/
	IFS=/ read -r -a parts <<<"$path"
	for comp in "${parts[@]}"; do
		case "$comp" in
		'' | .) ;;
		..) [[ "${#out[@]}" -gt 0 ]] && unset 'out[-1]' ;;
		*) out+=("$comp") ;;
		esac
	done
	local IFS=/
	printf '%s%s' "$lead" "${out[*]}"
}

# The dotfiles checkout, rendered at install; the override exists for the bats suite.
DOTFILES_SRC="${CLAUDE_GUARD_DOTFILES_DIR:-@DOTFILES_DIR@}"

# Succeeds when <rel> (skills/<name>/..., commands/<name>.md, agents/<name>.md) has a public source,
# or when the checkout cannot be read (placeholder left unrendered, checkout moved): fail closed.
public_counterpart() {
    [[ -d "$DOTFILES_SRC" ]] || return 0
    local type="${1%%/*}" name="${1#*/}"
    name="${name%%/*}"
    name="${name%.md}"
    [[ -e "$DOTFILES_SRC/ai_clients/claude/$type/$name.md" || -e "$DOTFILES_SRC/ai_clients/claude/$type/$name" ]]
}

# Succeeds when <rel> equals or sits under an entry of the private include list. Only private
# artifact kinds qualify (never hooks/, rules/, CLAUDE.md), and never one with a public source.
# The parser is the sync's own (hooks/lib/ai_state_include.sh), sourced in a subshell so its names
# cannot replace this guard's. No include file, or no readable lib, means not covered.
private_include_covers() {
    local rel="/$1" inc="$CLAUDE_DIR/ai-state-sync.include" d lib p
    case "$rel" in
        /skills/?* | /commands/?* | /agents/?*) ;;
        *) return 1 ;;
    esac
    [[ -r "$inc" ]] || return 1
    public_counterpart "$1" && return 1
    for d in "$(dirname "${BASH_SOURCE[0]}")/lib" "$CLAUDE_DIR/hooks/lib"; do
        lib="$d/ai_state_include.sh"
        [[ -r "$lib" ]] || continue
        while IFS= read -r p; do
            p="${p%/}"
            [[ "$rel" == "$p" || "$rel" == "$p"/* ]] && return 0
        done < <(
            # shellcheck source=lib/ai_state_include.sh
            . "$lib" && ai_state_include_paths "$inc" 2>/dev/null
        )
        return 1
    done
    return 1
}

# The include list decides what this guard exempts, so it is not written through Write/Edit; the
# owner appends to it from a terminal. (Bash can still write it, as it can write skills/ itself.)
block_include_file() {
    {
        echo "BLOCKED: $1 widens what claude_artifact_source_guard lets be written live, so an agent"
        echo "does not edit it. The owner writes it from a terminal, e.g. type in the prompt:"
        echo
        echo "  ! printf '%s\\n' /skills/<name>/ >> '$1'"
    } >&2
    exit 2
}

main() {
    local payload tool path

    payload="$(cat)"
    tool="$(printf '%s' "$payload" | jq -r '.tool_name // empty' 2>/dev/null)"
    case "$tool" in
        Write | Edit) ;;
        *) exit 0 ;;
    esac

    path="$(printf '%s' "$payload" | jq -r '.tool_input.file_path // empty' 2>/dev/null)"
    [[ -n "$path" ]] || exit 0
    path="$(normalize_path "$path")"

    # Only paths inside a guarded live client dir are candidates. Each branch strips its own dir's
    # prefix and maps the remaining relative path to its source, or exits 0 (fail open) if the
    # relative path is not one of that client's guarded files.
    local live_dir rel src
    case "$path" in
        "$CLAUDE_DIR"/*)
            live_dir="$CLAUDE_DIR"; rel="${path#"$CLAUDE_DIR"/}"
            # ponytail: prefix match on the durable-artifact subdirs + the global CLAUDE.md/AGENTS.md.
            # Anything else under ~/.claude/ (projects/, tasks/, plans/, settings*.json) is allowed.
            case "$rel" in
                commands/* | skills/* | agents/* | rules/* | hooks/*) src="ai_clients/claude/$rel" ;;
                CLAUDE.md) src="ai_clients/claude/config/CLAUDE.md" ;;
                AGENTS.md) src="ai_clients/shared/AGENTS.md" ;;
                ai-state-sync.include) block_include_file "$path" ;;
                *) exit 0 ;;
            esac
            private_include_covers "$rel" && exit 0
            ;;
        "$QWEN_DIR"/*)
            live_dir="$QWEN_DIR"; rel="${path#"$QWEN_DIR"/}"
            case "$rel" in
                AGENTS.md) src="ai_clients/shared/AGENTS.md" ;;
                *) exit 0 ;;
            esac
            ;;
        "$COPILOT_DIR"/*)
            live_dir="$COPILOT_DIR"; rel="${path#"$COPILOT_DIR"/}"
            case "$rel" in
                copilot-instructions.md) src="ai_clients/shared/AGENTS.md" ;;
                *) exit 0 ;;
            esac
            ;;
        "$KIMI_DIR"/*)
            live_dir="$KIMI_DIR"; rel="${path#"$KIMI_DIR"/}"
            case "$rel" in
                AGENTS.md) src="ai_clients/shared/AGENTS.md" ;;
                *) exit 0 ;;
            esac
            ;;
        *) exit 0 ;;
    esac

    {
        echo "BLOCKED: refusing to author a durable AI-client artifact directly in ${live_dir}/."
        echo
        echo "  Target: ${path}"
        echo
        echo "${live_dir}/ is machine-local and non-symlinked — this file is lost on the next OS"
        echo "install and never recreated by the installer. Edit the version-controlled source instead:"
        echo
        echo "  @DOTFILES_DIR@/${src}"
        echo
        echo "then run 'make ai_clients' (or cp it into place) to deploy. See the \"Author Claude"
        echo "artifacts in dotfiles-dev\" rule in CLAUDE.md."
    } >&2
    exit 2
}

main "$@"
