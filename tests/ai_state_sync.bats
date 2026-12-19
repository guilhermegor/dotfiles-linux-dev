#!/usr/bin/env bats
#
# Tests for ai_clients/claude/hooks/ai_state_sync.sh (dotfiles-linux-dev#655): the private
# AI-state repo sync behind the SessionStart/SessionEnd hooks, the `state_sync` step, and the
# standalone `ai-state-sync` command. Every test uses a throwaway HOME and a LOCAL bare repo as
# the remote -- never the real ~/.claude, never a real remote.
#
# Run locally:  bats tests/            (install with: sudo apt-get install -y bats)

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    SYNC="$REPO_ROOT/ai_clients/claude/hooks/ai_state_sync.sh"
    T="$BATS_TEST_TMPDIR"
    export HOME="$T/home"
    export CLAUDE_CONFIG_DIR="$HOME/.claude"
    export AI_STATE_REMOTE="$T/remote.git"
    export AI_STATE_GIT_DIR="$HOME/.ai-clients-state/claude.git"
    export AI_STATE_TIMEOUT=10
    mkdir -p "$CLAUDE_CONFIG_DIR" "$T/bin"
    export GIT_CONFIG_GLOBAL="$T/gitconfig"
    git config --global user.name tester
    git config --global user.email tester@example.invalid
    git config --global init.defaultBranch main

    # notify-send stub: record instead of popping a real desktop notification.
    printf '#!/bin/bash\nprintf "%%s | %%s\\n" "$1" "$2" >> "%s/notify.log"\n' "$T" >"$T/bin/notify-send"
    chmod +x "$T/bin/notify-send"
    export PATH="$T/bin:$PATH"

    git init -q --bare -b main "$AI_STATE_REMOTE"
}

# Put one file into the remote's main branch via a scratch clone.
seed_remote() {
    local path="$1" content="$2"
    git clone -q "$AI_STATE_REMOTE" "$T/seed" 2>/dev/null
    mkdir -p "$T/seed/$(dirname "$path")"
    printf '%s\n' "$content" >"$T/seed/$path"
    git -C "$T/seed" add -A
    git -C "$T/seed" commit -q -m seed
    git -C "$T/seed" push -q origin HEAD:main
    rm -rf "$T/seed"
}

remote_files() {
    git --git-dir="$AI_STATE_REMOTE" ls-tree -r --name-only main 2>/dev/null
}

# A 36-char token body built at runtime so no scannable literal sits in this file.
fake_token() { printf 'ghp_%s' "$(printf 'A%.0s' $(seq 1 36))"; }

# --- setup step ---------------------------------------------------------------------

@test "setup on a fresh machine clones the repo and materialises its files" {
    seed_remote "memory/lessons.md" "remote lesson"
    run bash "$SYNC" setup
    [ "$status" -eq 0 ]
    [ "$(cat "$CLAUDE_CONFIG_DIR/memory/lessons.md")" = "remote lesson" ]
    [ -d "$AI_STATE_GIT_DIR" ]
}

@test "setup refuses to overwrite a live file that differs from the repo copy" {
    seed_remote "tasks/lessons.md" "from the repo"
    mkdir -p "$CLAUDE_CONFIG_DIR/tasks"
    printf 'my local edits\n' >"$CLAUDE_CONFIG_DIR/tasks/lessons.md"
    run bash "$SYNC" setup
    [ "$status" -ne 0 ]
    [[ "$output" == *"REFUSING"* ]]
    [[ "$output" == *"tasks/lessons.md"* ]]
    [ "$(cat "$CLAUDE_CONFIG_DIR/tasks/lessons.md")" = "my local edits" ]
    [ ! -d "$AI_STATE_GIT_DIR" ]
}

@test "setup accepts a live file that is identical to the repo copy" {
    seed_remote "tasks/lessons.md" "same"
    mkdir -p "$CLAUDE_CONFIG_DIR/tasks"
    printf 'same\n' >"$CLAUDE_CONFIG_DIR/tasks/lessons.md"
    run bash "$SYNC" setup
    [ "$status" -eq 0 ]
    [ -d "$AI_STATE_GIT_DIR" ]
}

@test "setup with no remote prints the gh repo create hint and does nothing" {
    export AI_STATE_REMOTE="$T/does-not-exist.git"
    run bash "$SYNC" setup
    [ "$status" -eq 0 ]
    [[ "$output" == *"gh repo create"*"--private"* ]]
    [ ! -d "$AI_STATE_GIT_DIR" ]
}

# git stub that fails every `fetch` (a timeout or dropped link) and passes the rest through.
stub_failing_fetch() {
    local real
    real="$(command -v git)"
    printf '#!/bin/bash\nfor a in "$@"; do [ "$a" = fetch ] && exit 1; done\nexec %s "$@"\n' "$real" >"$T/bin/git"
    chmod +x "$T/bin/git"
}

@test "setup: a failed fetch of an existing branch is not reported as an empty remote" {
    seed_remote "memory/lessons.md" "remote lesson"
    stub_failing_fetch
    run bash "$SYNC" setup
    [ "$status" -ne 0 ]
    [[ "$output" == *"download"*"failed"* ]]
    [[ "$output" != *"remote is empty"* ]]
    [ ! -d "$AI_STATE_GIT_DIR" ]
}

@test "setup: a really empty remote still sets up and says so" {
    run bash "$SYNC" setup
    [ "$status" -eq 0 ]
    [[ "$output" == *"remote is empty"* ]]
    [ -d "$AI_STATE_GIT_DIR" ]
}

@test "setup: a half-initialised git dir is repaired, not called already set up" {
    seed_remote "memory/lessons.md" "remote lesson"
    git init -q -b main --bare "$AI_STATE_GIT_DIR"
    git --git-dir="$AI_STATE_GIT_DIR" remote add origin "$AI_STATE_REMOTE"
    run bash "$SYNC" setup
    [ "$status" -eq 0 ]
    [[ "$output" != *"already set up"* ]]
    [ "$(cat "$CLAUDE_CONFIG_DIR/memory/lessons.md")" = "remote lesson" ]
}

@test "setup: a set-up dir on an empty remote stays 'already set up'" {
    run bash "$SYNC" setup
    run bash "$SYNC" setup
    [ "$status" -eq 0 ]
    [[ "$output" == *"already set up"* ]]
}

@test "push refuses when the remote branch exists but was never fetched" {
    seed_remote "memory/lessons.md" "remote lesson"
    git init -q -b main --bare "$AI_STATE_GIT_DIR"
    git --git-dir="$AI_STATE_GIT_DIR" remote add origin "$AI_STATE_REMOTE"
    mkdir -p "$CLAUDE_CONFIG_DIR/memory"
    printf 'local\n' >"$CLAUDE_CONFIG_DIR/memory/other.md"
    run bash "$SYNC" push
    [ "$status" -ne 0 ]
    [[ "$output" == *"never fetched"* ]]
    [ "$(git --git-dir="$AI_STATE_REMOTE" ls-tree -r --name-only main)" = "memory/lessons.md" ]
    [ -z "$(git --git-dir="$AI_STATE_GIT_DIR" rev-list --all)" ]
}

@test "setup uses a 300s limit by default and AI_STATE_TIMEOUT overrides it" {
    printf '#!/bin/bash\nprintf "%%s\\n" "$1" >>"%s/timeout.log"\nshift\nexec "$@"\n' "$T" >"$T/bin/timeout"
    chmod +x "$T/bin/timeout"
    unset AI_STATE_TIMEOUT
    run bash "$SYNC" setup
    [ "$(sort -u "$T/timeout.log")" = "300" ]
    rm -rf "$AI_STATE_GIT_DIR" "$T/timeout.log"
    AI_STATE_TIMEOUT=77 run bash "$SYNC" setup
    [ "$(sort -u "$T/timeout.log")" = "77" ]
}

@test "the state_sync step installs the standalone ai-state-sync command" {
    export AI_STATE_BIN_DIR="$T/localbin"
    run bash -c "
        print_status() { :; }
        CLAUDE_DIR='$CLAUDE_CONFIG_DIR'
        source '$REPO_ROOT/ai_clients/claude/lib/hooks.sh'
        source '$REPO_ROOT/ai_clients/claude/lib/state_sync.sh'
        setup_state_sync
    "
    [ "$status" -eq 0 ]
    [ -x "$T/localbin/ai-state-sync" ]
}

# --- whitelist ----------------------------------------------------------------------

@test "push commits whitelisted state and never a credential, env file, plugin, or transcript" {
    run bash "$SYNC" setup
    [ "$status" -eq 0 ]
    mkdir -p "$CLAUDE_CONFIG_DIR"/{memory,tasks,specs,plans,plugins,cache}
    mkdir -p "$CLAUDE_CONFIG_DIR/projects/-home-u-repo/memory"
    printf 'm\n' >"$CLAUDE_CONFIG_DIR/memory/a.md"
    printf 't\n' >"$CLAUDE_CONFIG_DIR/tasks/lessons.md"
    printf 's\n' >"$CLAUDE_CONFIG_DIR/specs/s.md"
    printf 'p\n' >"$CLAUDE_CONFIG_DIR/plans/p.md"
    printf 'c\n' >"$CLAUDE_CONFIG_DIR/issue-trackers.conf"
    printf 'pm\n' >"$CLAUDE_CONFIG_DIR/projects/-home-u-repo/memory/MEMORY.md"
    printf 'cred\n' >"$CLAUDE_CONFIG_DIR/.credentials.json"
    printf 'e\n' >"$CLAUDE_CONFIG_DIR/.env"
    printf 'plug\n' >"$CLAUDE_CONFIG_DIR/plugins/x.json"
    printf 'cache\n' >"$CLAUDE_CONFIG_DIR/cache/y"
    printf 'transcript\n' >"$CLAUDE_CONFIG_DIR/projects/-home-u-repo/abc.jsonl"
    printf 'transcript\n' >"$CLAUDE_CONFIG_DIR/projects/-home-u-repo/memory/leak.jsonl"

    run bash "$SYNC" push
    [ "$status" -eq 0 ]
    run remote_files
    [[ "$output" == *"memory/a.md"* ]]
    [[ "$output" == *"tasks/lessons.md"* ]]
    [[ "$output" == *"specs/s.md"* ]]
    [[ "$output" == *"plans/p.md"* ]]
    [[ "$output" == *"issue-trackers.conf"* ]]
    [[ "$output" == *"projects/-home-u-repo/memory/MEMORY.md"* ]]
    [[ "$output" != *".credentials.json"* ]]
    [[ "$output" != *".env"* ]]
    [[ "$output" != *"plugins/"* ]]
    [[ "$output" != *"cache/"* ]]
    [[ "$output" != *".jsonl"* ]]
}

# --- push subcommand ----------------------------------------------------------------

@test "push with nothing changed is a no-op that says so" {
    run bash "$SYNC" setup
    mkdir -p "$CLAUDE_CONFIG_DIR/memory"
    printf 'm\n' >"$CLAUDE_CONFIG_DIR/memory/a.md"
    run bash "$SYNC" push
    [ "$status" -eq 0 ]
    run bash "$SYNC" push
    [ "$status" -eq 0 ]
    [[ "$output" == *"nothing to push"* ]]
}

@test "push without a TTY reports through notify-send" {
    run bash "$SYNC" setup
    mkdir -p "$CLAUDE_CONFIG_DIR/memory"
    printf 'm\n' >"$CLAUDE_CONFIG_DIR/memory/a.md"
    run bash "$SYNC" push
    [ "$status" -eq 0 ]
    grep -q "pushed" "$T/notify.log"
}

@test "secret guard holds back a planted token, never commits it, and reports it" {
    run bash "$SYNC" setup
    mkdir -p "$CLAUDE_CONFIG_DIR/memory"
    printf 'fine\n' >"$CLAUDE_CONFIG_DIR/memory/ok.md"
    printf 'token=%s\n' "$(fake_token)" >"$CLAUDE_CONFIG_DIR/memory/leaky.md"
    run bash "$SYNC" push
    [ "$status" -eq 0 ]
    [[ "$output" == *"leaky.md"* ]]
    [[ "$output" != *"$(fake_token)"* ]]
    run remote_files
    [[ "$output" == *"memory/ok.md"* ]]
    [[ "$output" != *"leaky.md"* ]]
    run git --git-dir="$AI_STATE_GIT_DIR" log --all -p
    [[ "$output" != *"$(fake_token)"* ]]
}

# Each shape below slipped past a guard that parsed `git diff` text: the staged blob is what
# gets committed, so the guard must scan that, with NUL-safe paths.
assert_planted_not_committed() {
    local planted="$1"
    run bash "$SYNC" push
    [ "$status" -eq 0 ]
    [[ "$output" == *"held back"* ]]
    run remote_files
    [[ "$output" == *"memory/ok.md"* ]]
    [[ "$output" != *"$planted"* ]]
    run git --git-dir="$AI_STATE_GIT_DIR" log --all --name-only
    [[ "$output" != *"$planted"* ]]
    # exit 0 must not make the leak invisible: the handoff is what the next session shows
    grep -q "$planted" "$CLAUDE_CONFIG_DIR/session-audit/ai-state-sync.md"
}

plant_ok_file() {
    run bash "$SYNC" setup
    mkdir -p "$CLAUDE_CONFIG_DIR/memory"
    printf 'fine\n' >"$CLAUDE_CONFIG_DIR/memory/ok.md"
}

@test "secret guard catches a token in a file whose name has spaces" {
    plant_ok_file
    printf 'k=%s\n' "$(fake_token)" >"$CLAUDE_CONFIG_DIR/memory/my notes.md"
    assert_planted_not_committed "my notes"
}

@test "secret guard catches a token in a file with a non-ASCII name" {
    plant_ok_file
    printf 'k=%s\n' "$(fake_token)" >"$CLAUDE_CONFIG_DIR/memory/anotação.md"
    assert_planted_not_committed "anota"
}

@test "secret guard catches a token in a file with glob characters in its name" {
    plant_ok_file
    printf 'k=%s\n' "$(fake_token)" >"$CLAUDE_CONFIG_DIR/memory/[a]*.md"
    assert_planted_not_committed "[a]"
}

@test "secret guard catches a token inside a binary file" {
    plant_ok_file
    { printf '\000\001\002'; printf 'k=%s' "$(fake_token)"; printf '\000\377'; } \
        >"$CLAUDE_CONFIG_DIR/memory/blob.md"
    assert_planted_not_committed "blob.md"
}

@test "secret guard catches a CRLF file and a PEM private key" {
    plant_ok_file
    printf 'k=%s\r\nmore\r\n' "$(fake_token)" >"$CLAUDE_CONFIG_DIR/memory/crlf.md"
    printf -- '-----BEGIN RSA %s-----\r\nabc\r\n' "PRIVATE KEY" >"$CLAUDE_CONFIG_DIR/memory/pem.md"
    assert_planted_not_committed "crlf.md"
    run remote_files
    [[ "$output" != *"pem.md"* ]]
}

@test "secret guard refuses a token near the start of a large file (SIGPIPE case)" {
    plant_ok_file
    { printf 'k=%s\n' "$(fake_token)"; head -c 300000 /dev/zero | tr '\0' 'x'; printf '\n'; } \
        >"$CLAUDE_CONFIG_DIR/memory/big.md"
    assert_planted_not_committed "big.md"
}

@test "secret guard refuses a token near the start of a large file via the hook entry point" {
    plant_ok_file
    { printf 'k=%s\n' "$(fake_token)"; head -c 300000 /dev/zero | tr '\0' 'x'; printf '\n'; } \
        >"$CLAUDE_CONFIG_DIR/memory/big.md"
    run bash "$SYNC" push --hook </dev/null
    [ "$status" -eq 0 ]
    run remote_files
    [[ "$output" != *"big.md"* ]]
}

# --- fail closed: an unknown outcome refuses the commit/push --------------------------
#
# The guard returns 0 only on a positive, completed "clean" verdict. Each test stubs ONE
# command the guard decides on to fail and proves nothing is published.

# stub_git <substring of the git args to fail on> [exit code]: wrapper on a private PATH dir.
stub_git() {
    mkdir -p "$T/stubs"
    printf '#!/bin/bash\nif [[ "$*" == *"%s"* ]]; then exit %s; fi\nexec %s "$@"\n' \
        "$1" "${2:-128}" "$(command -v git)" >"$T/stubs/git"
    chmod +x "$T/stubs/git"
}

stub_cmd() { # stub_cmd <name> <exit code>
    mkdir -p "$T/stubs"
    printf '#!/bin/bash\nexit %s\n' "$2" >"$T/stubs/$1"
    chmod +x "$T/stubs/$1"
}

push_with_stubs() {
    PATH="$T/stubs:$PATH" run bash "$SYNC" push
    [ "$status" -ne 0 ]
    run remote_files
    [[ "$output" != *"memory/ok.md"* ]]
}

@test "fail closed: a failed staged-file listing is not read as 'nothing to scan'" {
    plant_ok_file
    stub_git "diff --cached --name-only"
    push_with_stubs
}

@test "fail closed: an unreadable staged blob is flagged, not treated as clean" {
    plant_ok_file
    stub_git "cat-file blob"
    push_with_stubs
}

@test "fail closed: a grep error (exit 2) is not read as 'no match'" {
    plant_ok_file
    stub_cmd grep 2
    push_with_stubs
}

@test "fail closed: no temp file means no verdict, so no commit" {
    plant_ok_file
    stub_cmd mktemp 1
    push_with_stubs
}

@test "fail closed: failing to tell what is staged does not fall through to commit" {
    plant_ok_file
    stub_git "diff --cached --quiet" 2
    push_with_stubs
}

# The publish scan now lists each unpushed commit's files with diff-tree (#658 review);
# it used ls-tree on the net tree before, so the stub follows the command, not the intent.
@test "fail closed: a failed scan of what would be pushed refuses the push" {
    plant_ok_file
    stub_git "diff-tree -r -m"
    push_with_stubs
}

@test "fail closed: failing to list the unpushed commits refuses the push" {
    plant_ok_file
    stub_git "rev-list HEAD"
    push_with_stubs
}

@test "a token added then removed in unpushed commits is refused, not published in history" {
    plant_ok_file
    local gd=(--git-dir="$AI_STATE_GIT_DIR" --work-tree="$CLAUDE_CONFIG_DIR")
    printf 'k=%s\n' "$(fake_token)" >"$CLAUDE_CONFIG_DIR/memory/leak.md"
    git "${gd[@]}" add memory/leak.md
    git "${gd[@]}" commit -q -m add-token
    rm "$CLAUDE_CONFIG_DIR/memory/leak.md"
    git "${gd[@]}" add -A
    git "${gd[@]}" commit -q -m remove-token
    run bash "$SYNC" push
    [ "$status" -ne 0 ]
    [[ "$output" == *"push refused"* ]]
    run git --git-dir="$AI_STATE_REMOTE" log --all -p
    [[ "$output" != *"$(fake_token)"* ]]
}

@test "push refuses while a rebase is stopped, even with no unmerged files" {
    plant_ok_file
    mkdir -p "$AI_STATE_GIT_DIR/rebase-merge"
    run bash "$SYNC" push
    [ "$status" -ne 0 ]
    [[ "$output" == *"rebase is in progress"* ]]
    run remote_files
    [ -z "$output" ]
}

@test "an inherited GIT_INDEX_FILE does not redirect what push stages" {
    plant_ok_file
    GIT_INDEX_FILE="$T/foreign.index" run bash "$SYNC" push
    [ "$status" -eq 0 ]
    [ ! -e "$T/foreign.index" ]
    run remote_files
    [[ "$output" == *"memory/ok.md"* ]]
}

@test "a leftover local commit holding a token is refused at push, not published" {
    plant_ok_file
    printf 'k=%s\n' "$(fake_token)" >"$CLAUDE_CONFIG_DIR/memory/manual.md"
    git --git-dir="$AI_STATE_GIT_DIR" --work-tree="$CLAUDE_CONFIG_DIR" add memory/manual.md
    git --git-dir="$AI_STATE_GIT_DIR" --work-tree="$CLAUDE_CONFIG_DIR" commit -q -m manual
    run bash "$SYNC" push
    [ "$status" -ne 0 ]
    [[ "$output" == *"push refused"* ]]
    run remote_files
    [ -z "$output" ]
}

@test "secret guard catches a secret edit to an already-tracked file" {
    plant_ok_file
    run bash "$SYNC" push
    [ "$status" -eq 0 ]
    printf 'k=%s\n' "$(fake_token)" >>"$CLAUDE_CONFIG_DIR/memory/ok.md"
    run bash "$SYNC" push
    [ "$status" -eq 0 ]
    run git --git-dir="$AI_STATE_GIT_DIR" log --all -p
    [[ "$output" != *"$(fake_token)"* ]]
}

# --- hooks never block--------------------------------------------------------------

@test "hook push exits 0 and stays silent when the remote is unreachable" {
    run bash "$SYNC" setup
    mkdir -p "$CLAUDE_CONFIG_DIR/memory"
    printf 'm\n' >"$CLAUDE_CONFIG_DIR/memory/a.md"
    git --git-dir="$AI_STATE_GIT_DIR" remote set-url origin "$T/gone.git"
    run bash "$SYNC" push --hook </dev/null
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "hook push exits 0 when the secret guard trips" {
    run bash "$SYNC" setup
    mkdir -p "$CLAUDE_CONFIG_DIR/memory"
    printf 'token=%s\n' "$(fake_token)" >"$CLAUDE_CONFIG_DIR/memory/leaky.md"
    run bash "$SYNC" push --hook </dev/null
    [ "$status" -eq 0 ]
    [ -f "$CLAUDE_CONFIG_DIR/session-audit/ai-state-sync.md" ]
}

@test "hook push exits 0 when the repo was never set up" {
    run bash "$SYNC" push --hook </dev/null
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

# --- pull subcommand ----------------------------------------------------------------

@test "pull brings in a change another machine pushed" {
    run bash "$SYNC" setup
    seed_remote "memory/from-other.md" "hello"
    run bash "$SYNC" pull
    [ "$status" -eq 0 ]
    [ "$(cat "$CLAUDE_CONFIG_DIR/memory/from-other.md")" = "hello" ]
}

@test "hook pull fails open and silent when offline" {
    run bash "$SYNC" setup
    git --git-dir="$AI_STATE_GIT_DIR" remote set-url origin "$T/gone.git"
    run bash "$SYNC" pull --hook </dev/null
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "pull on a conflict refuses, reports, and never resolves it" {
    seed_remote "memory/MEMORY.md" "base"
    run bash "$SYNC" setup
    printf 'mine\n' >"$CLAUDE_CONFIG_DIR/memory/MEMORY.md"
    run bash "$SYNC" push
    [ "$status" -eq 0 ]
    # a second machine rewrites the same line, then this machine edits and commits locally
    git --git-dir="$AI_STATE_GIT_DIR" reset -q --soft HEAD~1
    git --git-dir="$AI_STATE_GIT_DIR" --work-tree="$CLAUDE_CONFIG_DIR" checkout -q -- memory/MEMORY.md
    git clone -q "$AI_STATE_REMOTE" "$T/other"
    printf 'theirs\n' >"$T/other/memory/MEMORY.md"
    git -C "$T/other" commit -q -am theirs
    git -C "$T/other" push -q origin HEAD:main --force
    printf 'ours\n' >"$CLAUDE_CONFIG_DIR/memory/MEMORY.md"
    git --git-dir="$AI_STATE_GIT_DIR" --work-tree="$CLAUDE_CONFIG_DIR" commit -q -am ours
    run bash "$SYNC" pull
    [ "$status" -ne 0 ]
    [[ "$output" == *"CONFLICT"* ]]
    [[ "$output" == *"memory/MEMORY.md"* ]]
    [ -f "$CLAUDE_CONFIG_DIR/session-audit/ai-state-sync.md" ]
    grep -q '<<<<<<<' "$CLAUDE_CONFIG_DIR/memory/MEMORY.md"
}

# --- default remote follows gh's git protocol ---------------------------------------------

# Source the script's definitions (minus the final `main` call) under a stubbed gh and
# print the resolved AI_STATE_REMOTE.
resolved_remote() { # <gh stub body>
    mkdir -p "$T/ghstub"
    printf '#!/bin/bash\n%s\n' "$1" >"$T/ghstub/gh"
    chmod +x "$T/ghstub/gh"
    sed '/^main "\$@"/d' "$SYNC" >"$T/defs.sh"
    PATH="$T/ghstub:$PATH" bash -c "source '$T/defs.sh'; printf %s \"\$AI_STATE_REMOTE\""
}

@test "default remote is https when gh git_protocol is https" {
    unset AI_STATE_REMOTE
    run resolved_remote 'echo https'
    [ "$output" = "https://github.com/guilhermegor/ai-clients-state.git" ]
}

@test "default remote is ssh when gh git_protocol is ssh" {
    unset AI_STATE_REMOTE
    run resolved_remote 'echo ssh'
    [ "$output" = "git@github.com:guilhermegor/ai-clients-state.git" ]
}

@test "default remote falls back to https when gh fails" {
    unset AI_STATE_REMOTE
    run resolved_remote 'exit 1'
    [ "$output" = "https://github.com/guilhermegor/ai-clients-state.git" ]
}

@test "an explicit AI_STATE_REMOTE wins over gh's protocol" {
    export AI_STATE_REMOTE="$T/explicit.git"
    run resolved_remote 'echo ssh'
    [ "$output" = "$T/explicit.git" ]
}

@test "pull without the repo set up says how to set it up" {
    run bash "$SYNC" pull
    [ "$status" -ne 0 ]
    [[ "$output" == *"state_sync"* ]]
}

# Built at runtime so no scannable literal sits in this file.
aws_example_id() { printf 'AKIA%s' "IOSFODNN7EXAMPLE"; }
aws_example_secret() { printf 'wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLE%s' "KEY"; }

@test "AWS documented example credentials are not held back" {
    plant_ok_file
    printf 'id=%s\nsecret=%s\n' "$(aws_example_id)" "$(aws_example_secret)" \
        >"$CLAUDE_CONFIG_DIR/memory/example.md"
    run bash "$SYNC" push
    [ "$status" -eq 0 ]
    [[ "$output" != *"held back"* ]]
    run remote_files
    [[ "$output" == *"memory/example.md"* ]]
}

@test "a real-shaped AKIA key is still held back" {
    plant_ok_file
    printf 'id=AKIA%s\n' "ABCDEFGHIJKLMNOP" >"$CLAUDE_CONFIG_DIR/memory/real.md"
    assert_planted_not_committed "real.md"
}

@test "an example key does not shield a real key in the same file" {
    plant_ok_file
    printf '%s\nAKIA%s\n' "$(aws_example_id)" "ABCDEFGHIJKLMNOP" >"$CLAUDE_CONFIG_DIR/memory/mixed.md"
    assert_planted_not_committed "mixed.md"
}

@test "prose quoting a PEM header mid-line is not a private key" {
    plant_ok_file
    printf 'fixture: -----BEGIN RSA %s----- with a short fake body\n' "PRIVATE KEY" \
        >"$CLAUDE_CONFIG_DIR/memory/prose.md"
    run bash "$SYNC" push
    [ "$status" -eq 0 ]
    run remote_files
    [[ "$output" == *"memory/prose.md"* ]]
}

@test "held files alone exit 0 and are reported as a warning" {
    plant_ok_file
    printf 'k=%s\n' "$(fake_token)" >"$CLAUDE_CONFIG_DIR/memory/leaky.md"
    run bash "$SYNC" push
    [ "$status" -eq 0 ]
    [[ "$output" == *"WARNING"*"leaky.md"* ]]
    run bash "$SYNC" push
    [ "$status" -eq 0 ]
    [[ "$output" == *"leaky.md"* ]]
}

@test "the sync commit message carries no hostname" {
    plant_ok_file
    run bash "$SYNC" push
    run git --git-dir="$AI_STATE_REMOTE" log -1 --format=%s main
    [[ "$output" =~ ^chore\(state\):\ sync\ [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]
}

@test "secret guard catches a PEM key stored with escaped newlines" {
    plant_ok_file
    printf '{"pem":"-----BEGIN RSA %s-----\\nabc\\n"}\n' "PRIVATE KEY" >"$CLAUDE_CONFIG_DIR/memory/esc.json"
    assert_planted_not_committed "esc.json"
}

@test "fail closed: a failing sed filter is not read as 'no match'" {
    plant_ok_file
    stub_cmd sed 1
    push_with_stubs
}

# sed prints the token, then fails: grep still matches, so the verdict alone would be
# "flagged, scan fine". The failed filter must make the whole scan incomplete instead.
@test "fail closed: a sed that fails after emitting a match refuses the whole commit" {
    plant_ok_file
    printf 'k=%s\n' "$(fake_token)" >"$CLAUDE_CONFIG_DIR/memory/leaky.md"
    mkdir -p "$T/stubs"
    printf '#!/bin/bash\nout="$(%s "$@")"\nprintf "%%s\\n" "$out"\n[[ "$out" == *ghp_* ]] && exit 1\nexit 0\n' \
        "$(command -v sed)" >"$T/stubs/sed"
    chmod +x "$T/stubs/sed"
    push_with_stubs
}

# Each layout below once passed as "prose"; every one is a real key shape.
@test "secret guard catches a PEM key with base64 glued to the header" {
    plant_ok_file
    printf 'k=-----BEGIN %s-----MIIEvQIBADANBgkqhkiG9w0BAQEFAASC\n' "PRIVATE KEY" >"$CLAUDE_CONFIG_DIR/memory/glued.md"
    assert_planted_not_committed "glued.md"
}

@test "secret guard catches a space-joined PEM key" {
    plant_ok_file
    printf 'KEY="-----BEGIN %s----- MIIEvQIBADANBgkqhkiG9w0BAQEFAASC"\n' "PRIVATE KEY" >"$CLAUDE_CONFIG_DIR/memory/spaced.md"
    assert_planted_not_committed "spaced.md"
}

@test "secret guard catches a PEM key with double-escaped newlines" {
    plant_ok_file
    printf '{"pem":"-----BEGIN RSA %s-----\\\\nabc"}\n' "PRIVATE KEY" >"$CLAUDE_CONFIG_DIR/memory/dbl.json"
    assert_planted_not_committed "dbl.json"
}
