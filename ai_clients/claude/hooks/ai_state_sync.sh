#!/bin/bash
# AI-state sync (dotfiles-linux-dev#655): keep authored ~/.claude state (memories,
# corrections log, specs/plans, issue-trackers.conf) in a PRIVATE git repo so two
# machines never fork it. One script, three subcommands, two callers:
#
#   pull   `git pull --rebase --autostash`; a conflict is reported, never resolved.
#   push   secret-guard, commit whitelisted changes, push; "nothing to push" is a
#          clean no-op.
#   setup  Step `state_sync` (lib/state_sync.sh): clone + materialise on a fresh
#          machine; REFUSES to overwrite a divergent live file.
#
# Callers: the SessionStart/SessionEnd hooks pass `--hook` (always exit 0, near
# silent, fail-open). The standalone `~/.local/bin/ai-state-sync` (this same
# file, installed by the step) is for a keyboard shortcut or a terminal: it
# prints the outcome, uses notify-send when there is no TTY, and exits non-zero on
# failure.
#
# Design: a git WORK-TREE over the live dir (git dir kept outside it, work tree =
# ~/.claude), not symlinks. Membership is a whitelist in the git dir's
# info/exclude. A work-tree needs no per-path link, so a project memory dir
# created tomorrow is picked up with no re-run, and nothing in ~/.claude is ever
# replaced by a link.
#
# Conflicts are NEVER auto-resolved: they are reported forward through a handoff
# file ($CLAUDE_DIR/session-audit/ai-state-sync.md) that the next `pull` prints,
# the same report-forward contract as session_capture_audit.sh --handoff.
#
# Extension point (#656): everything below is keyed on AI_STATE_GIT_DIR +
# AI_STATE_WORK_TREE + WHITELIST (+ BRANCH, AI_STATE_SQLITE); a second client is a
# second invocation with those set, no change to the modes. AI_STATE_CLIENT=codex
# is that invocation for ~/.codex: its own git dir and branch (`codex`) in the same
# private repo, and the WAL-mode SQLite DBs exported as text dumps (never the
# binary files) under <work tree>/state-dump/. push exports them from a sqlite
# online-backup snapshot; setup restores them ONLY into an absent or empty DB.
# ~/.qwen, ~/.copilot and ~/.kimi-code hold no authored state beyond the AGENTS.md
# `make ai_clients` already deploys, so they have no invocation.
#
# Private include list (#1126): <claude dir>/ai-state-sync.include, one path per line
# (e.g. /skills/private-example/), is parsed by hooks/lib/ai_state_include.sh and spliced
# into info/exclude after the fixed whitelist and BEFORE the final denies. It is itself
# synced, so the public repo never names what it lists.
#
# Env: AI_STATE_REPO (default guilhermegor/ai-clients-state), AI_STATE_REMOTE
# (full URL override, used by tests), AI_STATE_GIT_DIR, AI_STATE_WORK_TREE,
# AI_STATE_TIMEOUT (seconds per network call; default 20 for the hooks, 300 for `setup`,
# whose first download is a full fetch; when set it overrides both).
set -uo pipefail

# A caller that is itself inside a git hook or wrapper can export these. --git-dir and
# --work-tree override GIT_DIR/GIT_WORK_TREE but NOT GIT_INDEX_FILE or
# GIT_OBJECT_DIRECTORY, so a leaked index would stage into the wrong repo.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
    GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR GIT_PREFIX

CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
AI_STATE_CLIENT="${AI_STATE_CLIENT:-claude}"
AI_STATE_REPO="${AI_STATE_REPO:-guilhermegor/ai-clients-state}"
# Default remote follows gh's configured protocol (gh's credential helper
# authenticates https); https when gh is absent or the call fails.
default_remote() {
    local proto
    proto="$(gh config get git_protocol 2>/dev/null)" || proto=""
    if [ "$proto" = "ssh" ]; then
        printf 'git@github.com:%s.git' "$AI_STATE_REPO"
    else
        printf 'https://github.com/%s.git' "$AI_STATE_REPO"
    fi
}
AI_STATE_REMOTE="${AI_STATE_REMOTE:-$(default_remote)}"
AI_STATE_TIMEOUT_USER="${AI_STATE_TIMEOUT:-}"
AI_STATE_TIMEOUT="${AI_STATE_TIMEOUT:-20}"
SETUP_TIMEOUT_DEFAULT=300
REMOTE_HEADS=""
AI_STATE_SQLITE="${AI_STATE_SQLITE:-}" # DB file names (relative to the work tree) to export/restore as text
HOOK=0 # 1 under --hook: always exit 0, speak only on a pull conflict
MODE=""
SECRET_HELD=""
DENIES=""
INCLUDE_FILE=""
REFUSAL=""

# Whitelist, never a blacklist: ignore everything at the top level, re-include
# named paths. Last match wins, so the trailing deny lines are a belt over the
# braces for the "never credentials / transcripts" rule.
CLAUDE_WHITELIST='/*
!/memory/
!/tasks/
!/specs/
!/plans/
!/issue-trackers.conf
!/ai-state-sync.include
!/projects/
/projects/*
!/projects/*/
/projects/*/*
!/projects/*/memory/'

# Re-denied AFTER the owner's include list (ai_state_include.sh), so an include line can
# never re-admit transcripts or credentials.
CLAUDE_DENIES='*.jsonl
.env
.env.*
.credentials.json'

# Codex: only the text dumps. auth.json (credential), logs, queues, caches and the
# binary DBs themselves are never listed, and re-denied last.
CODEX_WHITELIST='/*
!/state-dump/
*.sqlite
*.sqlite-wal
*.sqlite-shm
auth.json
*.jsonl'

select_client() {
    case "$AI_STATE_CLIENT" in
        claude)
            BRANCH="main"
            HANDOFF="$CLAUDE_DIR/session-audit/ai-state-sync.md"
            WHITELIST="$CLAUDE_WHITELIST"
            DENIES="$CLAUDE_DENIES"
            INCLUDE_FILE="$CLAUDE_DIR/ai-state-sync.include"
            AI_STATE_GIT_DIR="${AI_STATE_GIT_DIR:-$HOME/.ai-clients-state/claude.git}"
            AI_STATE_WORK_TREE="${AI_STATE_WORK_TREE:-$CLAUDE_DIR}"
            ;;
        codex)
            BRANCH="codex"
            HANDOFF="$CLAUDE_DIR/session-audit/ai-state-sync-codex.md"
            WHITELIST="$CODEX_WHITELIST"
            AI_STATE_GIT_DIR="${AI_STATE_GIT_DIR:-$HOME/.ai-clients-state/codex.git}"
            AI_STATE_WORK_TREE="${AI_STATE_WORK_TREE:-${CODEX_HOME:-$HOME/.codex}}"
            AI_STATE_SQLITE="${AI_STATE_SQLITE:-memories_1.sqlite goals_1.sqlite}"
            ;;
        *) printf '[ai-state-sync] unknown AI_STATE_CLIENT: %s\n' "$AI_STATE_CLIENT"; exit 0 ;;
    esac
}

# Same patterns as commit_secret_guard.sh (kept in sync by hand: that hook reads a
# PreToolUse payload, so it cannot be reused here). Only unambiguous token shapes
# and PEM keys: a password-style assignment heuristic would false-positive on
# memory prose and wedge the sync forever. The PEM marker is built from
# fragments so this file does not trip the scanner itself.
TOKEN_RE='(AKIA[0-9A-Z]{16}|gh[oprsu]_[0-9A-Za-z]{36}|github_pat_[0-9A-Za-z_]{22,}|xox[baprs]-[0-9A-Za-z-]{10,}|AIza[0-9A-Za-z_-]{35}|(sk|rk)_live_[0-9A-Za-z]{20,})'
PK_BEGIN="-----BEGIN "
PK_END="PRIVATE KEY-----"
# A header is a key when it ends the line, is followed by base64 (glued or space-joined),
# or by an escaped newline (JSON-stored, any number of backslashes). Prose that merely
# quotes the header mid-sentence matches none of these.
PK_TAIL='([[:space:]]*$|[[:space:]]*[A-Za-z0-9+/=]{16}|\\+[nr])'
# Documented AWS example credentials, exact strings only. The secret has no TOKEN_RE
# shape here; it is stripped for parity with commit_secret_guard.sh, where ASSIGN_RE sees it.
AWS_EXAMPLE_ID="AKIAIOSFODNN7EXAMPLE"
AWS_EXAMPLE_SECRET="wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"

g() { git --git-dir="$AI_STATE_GIT_DIR" --work-tree="$AI_STATE_WORK_TREE" "$@"; }
net() { GIT_TERMINAL_PROMPT=0 timeout "$AI_STATE_TIMEOUT" "$@"; }
say() { printf '%s\n' "[ai-state-sync] $*"; }

# The helper sits in hooks/lib next to this script, or under ~/.claude/hooks/lib when this
# file runs as the standalone ~/.local/bin/ai-state-sync copy. Neither found = no extra paths.
load_include_lib() {
    local d lib
    [ -n "$INCLUDE_FILE" ] || return 1
    for d in "$(dirname "${BASH_SOURCE[0]}")/lib" "$CLAUDE_DIR/hooks/lib"; do
        lib="$d/ai_state_include.sh"
        # shellcheck source=lib/ai_state_include.sh
        [ -r "$lib" ] && { . "$lib"; return 0; }
    done
    return 1
}

write_excludes() {
    mkdir -p "$AI_STATE_GIT_DIR/info"
    {
        printf '%s\n' "$WHITELIST"
        load_include_lib && ai_state_include_excludes "$INCLUDE_FILE" "$WHITELIST" 2>/dev/null
        [ -z "$DENIES" ] || printf '%s\n' "$DENIES"
    } >"$AI_STATE_GIT_DIR/info/exclude"
}

configure_repo() {
    g config core.bare false
    g config core.excludesFile /dev/null
    g config user.name >/dev/null 2>&1 || g config user.name "ai-state-sync"
    g config user.email >/dev/null 2>&1 || g config user.email "ai-state-sync@localhost"
    write_excludes
}

unmerged_files() { g diff --name-only --diff-filter=U 2>/dev/null; }

# Scan exactly what `git commit` will record: the STAGED BLOB of every added /
# modified / copied / renamed path, whole file, bytes as stored. Not the diff text:
# a diff scan is blind to binary-classified files (no "+" lines), and a path it
# parses out of `+++ b/<name>` is quoted/tab-suffixed for names with spaces or
# non-ASCII, which then fails to match the real path when it is unstaged -- a
# planted token was committed anyway (security review, #655). Paths are NUL-
# delimited end to end. Prints NUL-delimited file names only, never the matched
# text (the report must not echo the secret it found).
#
# Never decide on a pipeline status: `cat-file | grep -q` under pipefail reads a
# MATCH as 141 (grep exits early, the writer takes SIGPIPE) once the file passes the
# pipe buffer, i.e. fail-open. The blob goes to a temp file first and ONLY grep's
# own status counts: 1 = clean, anything else (match, read error, grep error) =
# flagged, so an unknown outcome blocks the commit.
#
# Contract (fail closed): every guard_* function returns 0 ONLY on a positive,
# completed "clean" verdict. 1 = flagged (FLAGGED holds the paths), 2 = the scan could
# not complete (listing failed, no temp file, ...). Callers treat anything but 0 as
# "do not commit / do not push". No status is ever swallowed, and no list is built
# through a process substitution whose own failure would read as "empty = clean".
FLAGGED=()
SCAN_ERR=0 # 1 once any blob could not be scanned (unknown, as opposed to a content match)

# scan_blobs <NUL-delimited path listing file> <blob prefix>
scan_blobs() {
    local listing="$1" prefix="$2" path scan rc rcs
    FLAGGED=()
    scan="$(mktemp)" || return 2
    while IFS= read -r -d '' path; do
        if ! g cat-file blob "$prefix$path" >"$scan" 2>/dev/null; then
            FLAGGED+=("$path") # unreadable blob: unknown, so refuse
            SCAN_ERR=1
            continue
        fi
        LC_ALL=C sed -e "s/$AWS_EXAMPLE_ID//g" -e "s#$AWS_EXAMPLE_SECRET##g" "$scan" |
            grep -aE -e "$TOKEN_RE" -e "${PK_BEGIN}[A-Z ]*${PK_END}${PK_TAIL}" >/dev/null
        rcs=("${PIPESTATUS[@]}")
        rc=${rcs[1]}
        # No -q: grep drains sed, so a healthy sed never dies of SIGPIPE. A sed failure
        # makes the scan incomplete whatever grep concluded, even when grep matched.
        [ "${rcs[0]}" -eq 0 ] || rc=2
        [ "$rc" -eq 1 ] || FLAGGED+=("$path") # 0 = match; >=2 = grep error
        [ "$rc" -le 1 ] || SCAN_ERR=1
    done <"$listing"
    rm -f "$scan"
    [ "${#FLAGGED[@]}" -eq 0 ]
}

# guard_staged: what the next `git commit` would record.
guard_staged() {
    local listing rc
    listing="$(mktemp)" || return 2
    if ! g diff --cached --name-only -z --no-renames --diff-filter=ACMRT >"$listing" 2>/dev/null; then
        rm -f "$listing"
        return 2
    fi
    scan_blobs "$listing" ":0:"
    rc=$?
    rm -f "$listing"
    return "$rc"
}

# guard_unpushed: what a push would publish, including commits this run did not make
# (a manual commit, a leftover from an earlier run) that never passed guard_staged.
# Every unpushed commit is scanned, not only the net tree: a token added in one
# commit and removed in a later one is absent from the net diff yet still lands in
# the remote's history (CodeRabbit, #658). `-m` diffs a merge against each parent,
# so content a merge itself introduces is scanned too.
guard_unpushed() {
    local commits listing commit range rc=0
    if g rev-parse -q --verify "refs/remotes/origin/$BRANCH" >/dev/null 2>&1; then
        range="origin/$BRANCH..HEAD"
    else
        range="HEAD"
    fi
    commits="$(mktemp)" || return 2
    listing="$(mktemp)" || { rm -f "$commits"; return 2; }
    if ! g rev-list "$range" >"$commits" 2>/dev/null; then
        rm -f "$commits" "$listing"
        return 2
    fi
    while IFS= read -r commit; do
        if ! g diff-tree -r -m -z --no-commit-id --name-only --no-renames \
            --diff-filter=ACMRT --root "$commit" >"$listing" 2>/dev/null; then
            rc=2
            break
        fi
        scan_blobs "$listing" "$commit:"
        case $? in
            0) ;;
            1) rc=1; break ;;
            *) rc=2; break ;;
        esac
    done <"$commits"
    rm -f "$commits" "$listing"
    return "$rc"
}

rebase_in_progress() {
    [ -d "$AI_STATE_GIT_DIR/rebase-merge" ] || [ -d "$AI_STATE_GIT_DIR/rebase-apply" ]
}

report_forward() {
    mkdir -p "$(dirname "$HANDOFF")" 2>/dev/null || return 0
    printf '%s\n' "$*" >"$HANDOFF" 2>/dev/null || true
}

# End the run. CLI use (shortcut / terminal): print the outcome, mirror it to
# notify-send when there is no TTY (a GNOME shortcut has none), exit with rc.
# Hook use (--hook): always exit 0 so a session never stalls or fails to close;
# a pull CONFLICT is the one thing printed, because SessionStart stdout reaches
# Claude. Offline and "not set up" stay silent (fail open).
finish() {
    local rc="$1" msg="$2"
    if [ "$HOOK" = 1 ]; then
        [ "$rc" -eq 2 ] && say "$msg"
        exit 0
    fi
    say "$msg"
    if [ ! -t 1 ] && command -v notify-send >/dev/null 2>&1; then
        notify-send "AI state sync ($MODE)" "$msg" >/dev/null 2>&1 || true
    fi
    [ "$rc" -eq 0 ] && exit 0
    exit 1
}

not_set_up() {
    finish 1 "not set up: run ./ai_clients/claude/main.sh state_sync (missing $AI_STATE_GIT_DIR)"
}

# rc 2 = a problem worth surfacing even from a hook.
mode_pull() {
    [ -d "$AI_STATE_GIT_DIR" ] || not_set_up
    write_excludes
    if [ "$HOOK" = 1 ] && [ -f "$HANDOFF" ]; then
        say "Unresolved state-sync problem from your last session:"
        cat "$HANDOFF"
    fi
    if net git --git-dir="$AI_STATE_GIT_DIR" --work-tree="$AI_STATE_WORK_TREE" \
        pull --rebase --autostash -q origin "$BRANCH" >/dev/null 2>&1; then
        rm -f "$HANDOFF" 2>/dev/null || true
        finish 0 "pulled: AI state is up to date"
    fi
    local conflicts msg
    conflicts="$(unmerged_files)"
    if [ -n "$conflicts" ]; then
        msg="CONFLICT pulling AI state. NOT auto-resolved. Fix these files in $AI_STATE_WORK_TREE, then run: git --git-dir=$AI_STATE_GIT_DIR --work-tree=$AI_STATE_WORK_TREE add -A
$conflicts"
        report_forward "$msg"
        finish 2 "$msg"
    fi
    finish 1 "pull failed (offline, timeout, or the remote has no $BRANCH yet); nothing changed"
}

# Commit whitelisted changes minus any file the secret guard flags.
commit_changes() {
    g add -A >/dev/null 2>&1 || { REFUSAL="git add failed"; return 1; }
    local f rc blocked
    SCAN_ERR=0
    guard_staged
    rc=$?
    if [ "$rc" -eq 1 ] && [ "$SCAN_ERR" -eq 1 ]; then
        g reset -q >/dev/null 2>&1
        REFUSAL="secret scan could not read every staged file; nothing committed"
        report_forward "$REFUSAL"
        return 1
    fi
    if [ "$rc" -eq 1 ]; then
        blocked=("${FLAGGED[@]}")
        for f in "${blocked[@]}"; do
            GIT_LITERAL_PATHSPECS=1 g reset -q -- "$f" >/dev/null 2>&1
        done
        SECRET_HELD="$(printf '%s ' "${blocked[@]}")"
        report_forward "SECRET GUARD held back these files (not committed, not pushed); remove the secret, they sync on the next run:
$(printf '%s\n' "${blocked[@]}")"
        guard_staged # re-verify: anything still flagged means the unstage failed
        rc=$?
    fi
    if [ "$rc" -ne 0 ]; then
        g reset -q >/dev/null 2>&1 # unknown or still flagged: commit nothing at all
        REFUSAL="secret scan did not return a clean verdict (status $rc); nothing committed"
        report_forward "$REFUSAL"
        return 1
    fi
    g diff --cached --quiet
    case $? in
        0) return 0 ;;                        # nothing staged
        1) ;;                                 # changes: fall through to commit
        *) REFUSAL="could not tell what is staged"; return 1 ;;
    esac
    g commit -q -m "chore(state): sync $(date -u +%FT%TZ)" >/dev/null 2>&1 ||
        { REFUSAL="git commit failed"; return 1; }
}

commits_ahead() {
    g rev-list --count "origin/$BRANCH..HEAD" 2>/dev/null ||
        g rev-list --count HEAD 2>/dev/null || echo 0
}

push_head() {
    net git --git-dir="$AI_STATE_GIT_DIR" --work-tree="$AI_STATE_WORK_TREE" \
        push -q origin "HEAD:$BRANCH" >/dev/null 2>&1
}

DUMP_DIR_NAME="state-dump"

# Export every configured DB as a text dump taken from a consistent snapshot: the
# sqlite online backup copies a WAL-mode DB (even while Codex has it open) into a
# temp file, and THAT file is dumped. Copying the .sqlite/.wal files directly could
# capture a torn state. An absent DB or a failed export is skipped, never fatal,
# and the previous dump is kept rather than truncated. Contract: backup plus a
# seed-only restore, one writer machine at a time; dumps are never merged
# (ai_clients/CLAUDE.md, "AI-state sync").
export_sqlite_dumps() {
    local name db snap snapdir dump
    [ -n "$AI_STATE_SQLITE" ] || return 0
    command -v sqlite3 >/dev/null 2>&1 || return 0
    mkdir -p "$AI_STATE_WORK_TREE/$DUMP_DIR_NAME" || return 0
    for name in $AI_STATE_SQLITE; do
        db="$AI_STATE_WORK_TREE/$name"
        [ -s "$db" ] || continue
        # Private dir: a predictable /tmp path could be pre-planted as a symlink.
        snapdir="$(mktemp -d)" || continue
        snap="$snapdir/snapshot.db"
        dump="$AI_STATE_WORK_TREE/$DUMP_DIR_NAME/${name%.sqlite}.sql"
        if sqlite3 "$db" ".backup '$snap'" >/dev/null 2>&1 &&
            sqlite3 "$snap" .dump >"$dump.tmp" 2>/dev/null; then
            mv -f "$dump.tmp" "$dump"
        else
            rm -f "$dump.tmp"
            say "could not export $name; keeping the previous dump"
        fi
        rm -rf "$snapdir"
    done
}

# True when the DB file is absent, zero bytes, or has no user table.
db_is_empty() {
    local db="$1" tables
    [ -s "$db" ] || return 0
    tables="$(sqlite3 "$db" "select count(*) from sqlite_master where type='table' and name not like 'sqlite_%'" 2>/dev/null)" || return 1
    [ "$tables" = "0" ]
}

# Rebuild each DB from its dump, ONLY when the target is absent or empty. A
# populated target is refused (rc 1) and left untouched: restoring over live
# memory would silently lose rows.
restore_sqlite_dumps() {
    local name db dump tmp rc=0
    [ -n "$AI_STATE_SQLITE" ] || return 0
    for name in $AI_STATE_SQLITE; do
        db="$AI_STATE_WORK_TREE/$name"
        dump="$AI_STATE_WORK_TREE/$DUMP_DIR_NAME/${name%.sqlite}.sql"
        [ -s "$dump" ] || continue
        if ! command -v sqlite3 >/dev/null 2>&1; then
            say "REFUSING to restore $name: sqlite3 is not installed"
            rc=1
            continue
        fi
        if ! db_is_empty "$db"; then
            say "REFUSING to restore $name: $db already holds data. Move it aside, then re-run this step."
            rc=1
            continue
        fi
        tmp="$(mktemp "$db.restore.XXXXXX")" || { rc=1; continue; }
        if sqlite3 "$tmp" <"$dump" >/dev/null 2>&1; then
            rm -f "$db-wal" "$db-shm"
            mv -f "$tmp" "$db"
            say "restored $name from $DUMP_DIR_NAME/"
        else
            rm -f "$tmp"
            say "could not restore $name from its dump"
            rc=1
        fi
    done
    return "$rc"
}

mode_push() {
    [ -d "$AI_STATE_GIT_DIR" ] || not_set_up
    configure_repo
    local unmerged held="" rc=0 msg
    # Staged conflict resolutions clear "unmerged" while the rebase is still stopped,
    # so the unmerged check alone would let a half-finished rebase be committed.
    if rebase_in_progress; then
        msg="a rebase is in progress in $AI_STATE_GIT_DIR; finish it with: git --git-dir=$AI_STATE_GIT_DIR --work-tree=$AI_STATE_WORK_TREE rebase --continue (or --abort), then sync again"
        report_forward "$msg"
        finish 1 "$msg"
    fi
    unmerged="$(unmerged_files)"
    if [ -n "$unmerged" ]; then
        report_forward "Unmerged AI-state files block syncing; resolve them in $AI_STATE_WORK_TREE:
$unmerged"
        finish 1 "unmerged files block syncing: $unmerged"
    fi
    if never_fetched; then
        msg="push refused: $AI_STATE_REMOTE has a $BRANCH branch this machine never fetched (a failed setup). Re-run: ./ai_clients/claude/main.sh state_sync"
        report_forward "$msg"
        finish 1 "$msg"
    fi
    rm -f "$HANDOFF" 2>/dev/null || true # re-evaluated from scratch every run
    export_sqlite_dumps
    commit_changes || finish 1 "commit refused: $REFUSAL"
    [ -n "$SECRET_HELD" ] && held=" WARNING: secret guard held back: $SECRET_HELD"

    if [ "$(commits_ahead)" -eq 0 ]; then
        finish "$rc" "nothing to push.$held"
    fi
    guard_unpushed || finish 1 "push refused: the secret scan of what would be published did not come back clean (see $HANDOFF)"
    if ! push_head; then
        # Remote moved ahead: rebase once; a conflict is reported, never resolved.
        if net git --git-dir="$AI_STATE_GIT_DIR" --work-tree="$AI_STATE_WORK_TREE" \
            pull --rebase -q origin "$BRANCH" >/dev/null 2>&1; then
            push_head || finish 1 "push failed after rebase (offline?).$held"
        elif [ -n "$(unmerged_files)" ]; then
            g rebase --abort >/dev/null 2>&1
            msg="CONFLICT pushing AI state: the remote changed the same files. Nothing was overwritten; local commits are kept. Resolve with: git --git-dir=$AI_STATE_GIT_DIR --work-tree=$AI_STATE_WORK_TREE pull --rebase"
            report_forward "$msg"
            finish 1 "$msg"
        else
            finish 1 "push failed (offline or timeout); commits kept locally.$held"
        fi
    fi
    finish "$rc" "pushed.$held"
}

# Echo live files that exist AND differ from origin/$BRANCH's copy.
divergent_files() {
    local path
    while IFS= read -r path; do
        [ -e "$AI_STATE_WORK_TREE/$path" ] || continue
        g cat-file blob "origin/$BRANCH:$path" 2>/dev/null |
            cmp -s - "$AI_STATE_WORK_TREE/$path" || printf '%s\n' "$path"
    done < <(g ls-tree -r --name-only "origin/$BRANCH" 2>/dev/null)
}

# ls-remote of just this client's branch. rc 0 = the remote answered (REMOTE_HEADS is
# empty only when the branch is truly absent); non-zero = unreachable or timed out, which
# says nothing about whether the branch exists.
query_remote_branch() {
    local remote
    remote="$(g remote get-url origin 2>/dev/null)" || remote="$AI_STATE_REMOTE"
    REMOTE_HEADS="$(net git ls-remote --heads "$remote" "refs/heads/$BRANCH" 2>/dev/null)"
}

# True when this git dir has neither a local commit nor an origin/<branch> ref, yet the
# remote (reachable) lists the branch: a setup whose download failed.
never_fetched() {
    [ -d "$AI_STATE_GIT_DIR" ] || return 1
    g rev-parse -q --verify HEAD >/dev/null 2>&1 && return 1
    g rev-parse -q --verify "refs/remotes/origin/$BRANCH" >/dev/null 2>&1 && return 1
    query_remote_branch && [ -n "$REMOTE_HEADS" ]
}

mode_setup() {
    AI_STATE_TIMEOUT="${AI_STATE_TIMEOUT_USER:-$SETUP_TIMEOUT_DEFAULT}"
    if [ -d "$AI_STATE_GIT_DIR" ]; then
        if ! never_fetched; then
            say "already set up: $AI_STATE_GIT_DIR"
            return 0
        fi
        say "a previous setup never downloaded $BRANCH; redoing it"
        rm -rf "$AI_STATE_GIT_DIR"
    fi
    if ! query_remote_branch; then
        say "remote $AI_STATE_REMOTE not reachable or does not exist; nothing done."
        say "Create it once (private), then re-run this step:"
        say "  gh repo create $AI_STATE_REPO --private"
        return 0
    fi

    mkdir -p "$AI_STATE_GIT_DIR" "$AI_STATE_WORK_TREE" || return 1
    g init -q -b "$BRANCH" >/dev/null 2>&1 || g init -q >/dev/null 2>&1
    g symbolic-ref HEAD "refs/heads/$BRANCH"
    configure_repo
    g remote add origin "$AI_STATE_REMOTE"

    if [ -z "$REMOTE_HEADS" ]; then
        say "remote is empty: the first SessionEnd (or a manual push) seeds it."
        return 0
    fi
    if ! net git --git-dir="$AI_STATE_GIT_DIR" --work-tree="$AI_STATE_WORK_TREE" \
        fetch -q origin "$BRANCH" >/dev/null 2>&1; then
        rm -rf "$AI_STATE_GIT_DIR"
        say "download of $BRANCH from $AI_STATE_REMOTE failed (timeout ${AI_STATE_TIMEOUT}s or network); nothing restored."
        say "Re-run this step, or raise the limit: AI_STATE_TIMEOUT=900"
        return 1
    fi
    local diverged
    diverged="$(divergent_files)"
    if [ -n "$diverged" ]; then
        rm -rf "$AI_STATE_GIT_DIR"
        say "REFUSING to overwrite live files that differ from the state repo:"
        printf '%s\n' "$diverged" | sed 's/^/  /'
        say "Move or merge them by hand, then re-run this step."
        return 1
    fi
    g checkout -q -f -B "$BRANCH" "origin/$BRANCH" >/dev/null 2>&1 || return 1
    g branch -q --set-upstream-to="origin/$BRANCH" "$BRANCH" >/dev/null 2>&1
    say "state restored from $AI_STATE_REMOTE into $AI_STATE_WORK_TREE"
    restore_sqlite_dumps || return 1
}

main() {
    MODE="${1:-}"
    select_client
    [ "${2:-}" = "--hook" ] && HOOK=1
    [ "$HOOK" = 1 ] && cat >/dev/null 2>&1 # drain the hook's JSON payload
    case "$MODE" in
        pull) mode_pull ;;
        push) mode_push ;;
        setup) mode_setup ;;
        *) say "usage: ai_state_sync.sh pull|push|setup"; exit 0 ;;
    esac
}

main "$@"
