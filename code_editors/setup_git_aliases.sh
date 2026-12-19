#!/usr/bin/env bash
# Sets the owner's global git aliases in ~/.gitconfig (idempotent).
#
# `git config --global` persists the alias once, so it belongs in a setup
# target and not in ~/.bashrc, which would rewrite ~/.gitconfig on every shell.

set -euo pipefail

LOG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LOG_FILE="${LOG_FILE:-$LOG_DIR/git_aliases_$(date +%Y%m%d_%H%M%S).log}"

LOG_HISTORY_NAME="log-history"
LOG_HISTORY_VALUE="log --graph --stat --date=format:'%d/%m/%Y %H:%M' --format=format:'%C(bold blue)%h%C(reset)%C(auto)%d%C(reset)%n  %C(white)%s%C(reset)%n  %C(dim)%an <%ae> · %ad (%ar)%C(reset)'"

log_line() {
    printf '%s %s\n' "$(date +%H:%M:%S)" "$1" >> "$LOG_FILE"
}

# Sets alias.<name> only when its current global value differs.
ensure_alias() {
    local name="$1" value="$2" current=""
    current="$(git config --global --get "alias.$name" || true)"
    if [ "$current" = "$value" ]; then
        echo "ℹ️  git alias '$name' already set"
        log_line "unchanged alias.$name"
        return 0
    fi
    git config --global "alias.$name" "$value"
    echo "✅ git alias '$name' set (try: git $name)"
    log_line "set alias.$name"
}

main() {
    if ! command -v git >/dev/null 2>&1; then
        echo "❌ git is not installed" >&2
        return 1
    fi
    ensure_alias "$LOG_HISTORY_NAME" "$LOG_HISTORY_VALUE"
}

main "$@"
