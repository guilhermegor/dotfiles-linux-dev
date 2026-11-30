#!/bin/bash
# PreToolUse (Bash matcher) hook: block a `git commit` whose staged changes look like they
# contain a secret — a known API-token format, a private-key header, an assignment of a quoted
# literal to a secret-named variable, or a real `.env` file being committed.
#
# Why this exists: a committed secret persists in git history even after it is deleted, and a
# push is effectively irreversible. The CLAUDE.md rule "never commit secrets" is only advisory;
# this hook makes it a harness-run pre-commit block.
#
# Hook I/O contract (same as commit_title_length_guard.sh): silent stdout, speaks only via exit
# code + stderr — no lib/common.sh / print_status. It fails OPEN: no jq, not a git repo, an
# empty/unreadable diff, or anything it cannot cleanly scan exits 0 and lets the commit proceed.
# Patterns are HIGH-SIGNAL on purpose — better to miss an exotic secret than to false-block a
# valid commit and train the user to disable the guard.
#
# ponytail: regex heuristics over the staged diff, not a real entropy/secret scanner — it will
# miss novel token formats and high-entropy blobs. Upgrade path: shell out to gitleaks or
# trufflehog if leaks slip through. The secret VALUE is never echoed (only file + category), so
# the block message can't itself leak it.

set -u

command -v jq >/dev/null 2>&1 || { echo "BLOCKED: jq not found in PATH - guard fails closed (#1162). Install jq from a terminal outside this session (e.g. sudo apt install jq)." >&2; exit 2; }

# Shared with commit_title_length_guard.sh and commit_body_wrap.sh (dotfiles-linux-dev#324) — one
# `git commit` detection regex, not three that can drift apart.
# shellcheck source=lib/commit_command_matcher.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/commit_command_matcher.sh" || { echo "BLOCKED: cannot source lib/commit_command_matcher.sh (missing or unreadable) - guard fails closed (#1160)" >&2; exit 2; }

# Quote character classes built via printf so the patterns need no shell-quote gymnastics.
QUOTE="$(printf '[\x22\x27]')"      # a single or double quote
NOTQUOTE="$(printf '[^\x22\x27]')"  # any non-quote char

TOKEN_RE='(AKIA[0-9A-Z]{16}|gh[oprsu]_[0-9A-Za-z]{36}|github_pat_[0-9A-Za-z_]{22,}|xox[baprs]-[0-9A-Za-z-]{10,}|AIza[0-9A-Za-z_-]{35}|(sk|rk)_live_[0-9A-Za-z]{20,})'

# The PEM private-key marker is assembled from fragments so the full literal never appears
# contiguously in this file — otherwise this guard blocks its own commit (a secret scanner
# whose pattern file trips the scanner). Same reason the token regexes above are character
# classes, not sample tokens: never put a scannable literal in the scanner.
DASHES='-----'
PK_BEGIN="${DASHES}BEGIN "
PK_END="PRIVATE KEY${DASHES}"
# A header is a key when it ends the line, is followed by base64 (glued or space-joined),
# or by an escaped newline (JSON-stored, any number of backslashes). Prose that merely
# quotes the header mid-sentence matches none of these.
PK_TAIL='([[:space:]]*$|[[:space:]]*[A-Za-z0-9+/=]{16}|\\+[nr])'
AWS_EXAMPLE_ID="AKIAIOSFODNN7EXAMPLE"
AWS_EXAMPLE_SECRET="wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
SECRET_NAME='(password|passwd|secret|api[_-]?key|access[_-]?token|auth[_-]?token|client[_-]?secret|private[_-]?key)'
# A secret-named var assigned a quoted literal of >= 8 chars.
ASSIGN_RE="${SECRET_NAME}${QUOTE}?[[:space:]]*[:=][[:space:]]*${QUOTE}${NOTQUOTE}{8,}${QUOTE}"
# References/placeholders that are NOT real secrets — exclude to cut false positives.
PLACEHOLDER_RE='(process\.env|os\.environ|getenv|env\[|\$\{|\{\{|your[_-]|changeme|example|placeholder|redacted|dummy|xxxx|\.\.\.)'

# Run git against the repository the commit TARGETS, not this hook's cwd. `git -C ../other
# commit` stages into ../other, so an unqualified scan here would both miss that repo's secrets
# and block on unrelated staged content of our own. COMMIT_COMMAND_GIT_DIR is set by the matcher
# on a successful match, and is empty for the ordinary same-directory commit.
#
# "The cwd" is the one the hook payload reports (`.cwd`, HOOK_CWD): the harness resets the shell's
# directory between calls, so the hook process's own cwd is not the directory the command runs from.
# A relative directory (`cd sub && git commit`) resolves against it; with no payload cwd it cannot be
# placed, and main blocks it instead (#1179).
HOOK_CWD=""
HOOK_CWD_BAD=0
scan_git() {
    local dir="$COMMIT_COMMAND_GIT_DIR"
    if [[ -n "$dir" && "$dir" != /* && -n "$HOOK_CWD" ]]; then dir="${HOOK_CWD%/}/$dir"; fi
    if [[ -n "$dir" ]]; then
        git -C "$dir" "$@"
    elif [[ -n "$HOOK_CWD" ]]; then
        git -C "$HOOK_CWD" "$@"
    else
        git "$@"
    fi
}

main() {
    local payload tool command scan_target diff names env_hit hit

    payload="$(cat)"
    tool="$(printf '%s' "$payload" | jq -r '.tool_name // empty' 2>/dev/null)"
    [[ "$tool" == "Bash" ]] || exit 0

    command="$(printf '%s' "$payload" | jq -r '.tool_input.command // empty' 2>/dev/null)"
    [[ -n "$command" ]] || exit 0
    HOOK_CWD="$(printf '%s' "$payload" | jq -r '.cwd // empty' 2>/dev/null)"
    # A payload cwd that is relative, missing or no directory cannot place the commit (#1186): block
    # rather than fall back to the hook process's own cwd. An absent cwd stays as it was.
    HOOK_CWD_BAD=0
    if [[ -n "$HOOK_CWD" && ( "$HOOK_CWD" != /* || ! -d "$HOOK_CWD" ) ]]; then HOOK_CWD_BAD=1 HOOK_CWD=""; fi

    # Only act on an actual `git commit`. Every accepted spelling — and the per-segment anchor
    # that keeps a mere *mention* of "git commit" from tripping this — lives in the shared
    # matcher; see its header for the four shapes the old inline regex missed.
    command_has_git_commit "$command" || exit 0
    # an absolute directory the matcher resolved (`git -C /abs`) needs no cwd, so only an empty or relative one blocks
    if ((HOOK_CWD_BAD)) && [[ -z "$COMMIT_COMMAND_GIT_DIR" || "$COMMIT_COMMAND_GIT_DIR" != /* ]]; then
        COMMIT_COMMAND_GIT_DIR_UNRESOLVED=1 COMMIT_COMMAND_GIT_DIR_REASON=badcwd
        block_unresolved "$command"
    fi

    # The matcher could not name the repository this commit targets (an expansion in `-C`, an
    # absolute GIT_DIR, a sudo chroot). Scanning the cwd would check some OTHER repository, or
    # nothing when the cwd is no repo: fail closed instead (#1175).
    if [[ "${COMMIT_COMMAND_GIT_DIR_UNRESOLVED:-0}" == 1 ]]; then
        block_unresolved "$command"
    fi

    # A directory the matcher NAMED that is no repository (a cd or -C into a missing path) cannot be
    # scanned, and skipping the scan would let a commit that runs elsewhere through: fail closed (#1179).
    # Only the cwd itself may be a non-repository without blocking, as before.
    if [[ -n "$COMMIT_COMMAND_GIT_DIR" && "$COMMIT_COMMAND_GIT_DIR" != /* && -z "$HOOK_CWD" ]]; then
        COMMIT_COMMAND_GIT_DIR_UNRESOLVED=1 COMMIT_COMMAND_GIT_DIR_REASON=nocwd
        block_unresolved "$command"
    fi
    if ! scan_git rev-parse --show-toplevel >/dev/null 2>&1; then
        [[ -n "$COMMIT_COMMAND_GIT_DIR" ]] || exit 0
        # the path stays set: the message names it. `mkdir x && cd x && git init && git commit` blocks
        # too, on purpose: mkdir -p and git init also succeed on a directory that already holds staged
        # work, so the commit cannot be assumed to have nothing to scan.
        COMMIT_COMMAND_GIT_DIR_UNRESOLVED=1 COMMIT_COMMAND_GIT_DIR_REASON=missing
        block_unresolved "$command"
    fi

    # `git commit -a`/`--all` also commits tracked-but-unstaged changes, which are not in
    # `git diff --cached`. Detect the flag and widen the scan to `git diff HEAD` in that case.
    # Missing the flag only ever scans a subset (--cached) — a safe, fail-open miss.
    scan_target="cached"
    if printf '%s' "$command" | grep -Eq '(^|[[:space:]])(--all|-[A-Za-z]*a[A-Za-z]*)([[:space:]]|$)'; then
        scan_target="all"
    fi

    if [[ "$scan_target" == "all" ]]; then
        diff="$(scan_git diff HEAD --no-color 2>/dev/null)" || exit 0
        names="$(scan_git diff HEAD --name-only 2>/dev/null)"
    else
        diff="$(scan_git diff --cached --no-color 2>/dev/null)" || exit 0
        names="$(scan_git diff --cached --name-only 2>/dev/null)"
    fi

    # A real .env file being committed (.env.example / .sample / .template are fine).
    env_hit="$(printf '%s\n' "$names" \
        | grep -E '(^|/)\.env(\.[[:alnum:]_]+)?$' \
        | grep -Eiv '\.(example|sample|template|dist|md|txt)$' \
        | head -1)"
    if [[ -n "$env_hit" ]]; then
        block "$env_hit" "an environment file (.env) — these hold secrets and belong in .gitignore"
    fi

    hit="$(scan_added_lines "$diff")"
    [[ -n "$hit" ]] || exit 0
    block "${hit%%$'\t'*}" "${hit#*$'\t'}"
}

# Echo "<file>\t<category>" for the first secret-looking added line, or nothing.
scan_added_lines() {
    local file="" line content low
    while IFS= read -r line; do
        case "$line" in
            '+++ '*) file="${line#+++ b/}" ;;
            '+'*)
                content="${line#+}"
                content="${content//"$AWS_EXAMPLE_ID"/}"
                content="${content//"$AWS_EXAMPLE_SECRET"/}"
                if [[ "$content" =~ ${PK_BEGIN}.*${PK_END}${PK_TAIL} ]]; then
                    printf '%s\t%s\n' "$file" "a private key"; return
                fi
                if [[ "$content" =~ $TOKEN_RE ]]; then
                    printf '%s\t%s\n' "$file" "an API token / access key"; return
                fi
                low="${content,,}"
                if [[ "$low" =~ $ASSIGN_RE ]] && ! [[ "$low" =~ $PLACEHOLDER_RE ]]; then
                    printf '%s\t%s\n' "$file" "a hardcoded secret assignment"; return
                fi
                ;;
        esac
    done <<< "$1"
}

block_unresolved() {
    local bypass="If the staged content is already checked, run the commit yourself outside this guard: type it in the prompt with a leading '! '."
    {
        echo "BLOCKED: cannot tell which repository this git commit targets, so its staged changes"
        echo "cannot be scanned for secrets: ${1:0:200}"   # capped: a long -m body is not worth echoing
        echo
        case "${COMMIT_COMMAND_GIT_DIR_REASON:-}" in
            gitdir)
                echo "Cause: GIT_DIR / --git-dir names the repository, and git resolves it before any -C,"
                echo "so the scan cannot follow it from here (a relative value depends on git's own cwd)."
                echo "A literal -C does not replace it. $bypass"
                ;;
            chroot)
                echo "Cause: sudo -R / --chroot runs git inside a jail whose paths are not the host's,"
                echo "so the repository cannot be located from here. $bypass"
                ;;
            prefix)
                echo "Cause: an unquoted expansion (\$VAR, \$(...)) among the options of git or of a wrapper"
                echo "(sudo -u \$USER, env FOO=\$X, git \$OPTS ...) word-splits and may inject options such as"
                echo "--git-dir, so no -C can be trusted. Quote it (\"\$X\") or write it out literally, then"
                echo "re-run the SAME commit. $bypass"
                ;;
            split)
                echo "Cause: the env -S value holds a backslash, \${VAR}, < or >, which env reads differently"
                echo "from this guard. Write the options without them (env -C /path ...), then re-run the"
                echo "SAME commit. $bypass"
                ;;
            wrapper)
                echo "Cause: the commit runs inside the -c string of su / runuser / flock / script, so an outer"
                echo "env -C, GIT_DIR= or cd may change its repository, and this guard cannot tell which one."
                echo "A git -C inside the -c string does not help. Run the commit outside the wrapper's -c string,"
                echo "keeping what the wrapper was for: sudo -u USER git -C /path commit ... for su / runuser,"
                echo "flock /lock git -C /path commit ... for flock, the bare commit for script. Then re-run the"
                echo "SAME commit. $bypass"
                ;;
            substitution)
                echo "Cause: the commit runs inside a \$(...) or \`...\` substitution, so a cd or env -C before"
                echo "it may change its repository, and this guard cannot tell which one. Run"
                echo "git -C /path commit ... as a command of its own, then re-run the SAME commit. $bypass"
                ;;
            worktree)
                echo "Cause: GIT_WORK_TREE / --work-tree / core.worktree makes git read the commit's files from"
                echo "another tree than the repository's own, so a scan of the repository would miss them."
                echo "Run the commit without it, then re-run the SAME commit. $bypass"
                ;;
            index)
                echo "Cause: GIT_INDEX_FILE makes the commit take its content from another index than the"
                echo "default one, which is the only one this guard can scan. Run the commit without it,"
                echo "then re-run the SAME commit. $bypass"
                ;;
            cd)
                echo "Cause: a cd (or pushd / popd) before the commit, or one next to a pipe, ||, & or inside"
                echo "if / case / a function, so the directory the commit runs in cannot be read statically."
                echo "Use git -C /absolute/path commit ... and drop the cd, then re-run the SAME commit. $bypass"
                ;;
            env)
                echo "Cause: GIT_DIR, GIT_WORK_TREE or GIT_INDEX_FILE is exported before the commit, so it may"
                echo "target another repository, tree or index. Run the commit without them, then re-run the"
                echo "SAME commit. $bypass"
                ;;
            missing)
                echo "Cause: the directory this commit was read to run in is not a git repository (or does"
                echo "not exist): ${COMMIT_COMMAND_GIT_DIR}"
                echo "Nothing can be scanned there, and a skipped scan would let the commit through wherever"
                echo "it really runs. Check the path (a repository created in the same command, as in"
                echo "mkdir x && cd x && git init && git commit, is not scanned either), then re-run the"
                echo "SAME commit. $bypass"
                ;;
            nocwd)
                echo "Cause: the commit's directory is relative (${COMMIT_COMMAND_GIT_DIR}) and the hook payload"
                echo "carries no cwd to resolve it against. Use an absolute path (git -C /absolute/path commit"
                echo "...), then re-run the SAME commit. $bypass"
                ;;
            badcwd)
                echo "Cause: the hook payload's cwd is relative or is not a directory, so the repository the"
                echo "commit runs in cannot be placed. Either correct the payload cwd (the shell's working"
                echo "directory must be an absolute, existing directory), or name the repository with an absolute"
                echo "git -C /absolute/path commit ..., then re-run the SAME commit. $bypass"
                ;;
            stray)
                echo "Cause: a word commit sits in a command this guard does not read as a commit (git help"
                echo "commit, echo commit, a spelling it cannot place), so it cannot rule out a second commit"
                echo "that runs somewhere else. Run that command on its own, then re-run the SAME commit. $bypass"
                ;;
            sourced)
                echo "Cause: a sourced file or eval string can change the directory or the environment before"
                echo "the commit, and this guard cannot read it. Run the source / eval as its own command, then"
                echo "the commit with git -C /absolute/path commit ... . $bypass"
                ;;
            multiple)
                echo "Cause: the command holds several commits that target different repositories, and only one"
                echo "answer can be scanned. Run each commit as its own command, then re-run. $bypass"
                ;;
            *)
                echo "Cause: an expansion (\$VAR, \$(...), a glob) in the target path cannot be resolved"
                echo "without running the command. Write the repository path literally"
                echo "(git -C /absolute/path commit ...) and re-run the SAME commit. $bypass"
                ;;
        esac
    } >&2
    exit 2
}

block() {
    local file="$1" kind="$2"
    {
        echo "BLOCKED: the staged changes appear to contain a secret."
        echo
        echo "  File:     ${file:-<unknown>}"
        echo "  Detected: ${kind}"
        echo
        echo "A committed secret persists in git history even after it is removed, and a push is"
        echo "effectively irreversible. Move the value to an environment variable or a git-ignored"
        echo ".env file, unstage it from the commit, then re-run the commit."
        echo
        echo "If this is a genuine false positive (a test fixture or placeholder), run the commit"
        echo "yourself outside this guard — type it in the prompt with a leading '! ' — or refine"
        echo "the patterns in commit_secret_guard.sh."
    } >&2
    exit 2
}

main "$@"
