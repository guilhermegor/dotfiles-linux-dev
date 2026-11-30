#!/usr/bin/env bats
#
# Unit tests for ai_clients/claude/hooks/commit_secret_guard.sh
#
# Focus: the shared matcher integration (dotfiles-linux-dev#324) — does the hook actually scan the
# staged diff for all four `git commit` invocation shapes, and does it correctly leave a mere
# mention of "git commit" alone? A staged secret makes the signal unambiguous: BLOCKED (exit 2)
# means the matcher let the hook past its early exit and it found the secret; ALLOWED (exit 0)
# with the secret still staged means the matcher's early exit fired (a MISS).
#
# Run locally:  bats tests/            (install with: sudo apt-get install -y bats)

setup() {
    GUARD="$(cd "$BATS_TEST_DIRNAME/.." && pwd)/ai_clients/claude/hooks/commit_secret_guard.sh"
    TEST_TMP="$(mktemp -d)"
    cd "$TEST_TMP"
    git init -q -b main .
    git config user.email t@t && git config user.name t
    git commit -q --allow-empty -m init

    printf 'aws_key = "AKIAABCDEFGHIJKLMNOP"\n' > secret.txt
    git add secret.txt
}

teardown() {
    cd /
    rm -rf "$TEST_TMP"
}

payload() {
    jq -nc --arg cmd "$1" '{tool_name: "Bash", tool_input: {command: $cmd}}'
}

run_guard() {
    payload "$1" | "$GUARD"
}

# --- issue #324 table: all four invocation shapes -----------------------------------------------

@test "#324 row 1/4: BLOCKS bare git commit over a staged secret" {
    run run_guard 'git commit -m wip'
    [ "$status" -eq 2 ]
}

@test "#324 row 2/4: BLOCKS rtk git commit over a staged secret" {
    run run_guard 'rtk git commit -m wip'
    [ "$status" -eq 2 ]
}

@test "#324 row 3/4: BLOCKS rtk proxy git commit over a staged secret (was a MISS pre-#324)" {
    run run_guard 'rtk proxy git commit -m wip'
    [ "$status" -eq 2 ]
}

@test "#324 row 4/4: BLOCKS git add -A && rtk proxy git commit over a staged secret (was a MISS pre-#324)" {
    run run_guard 'git add -A && rtk proxy git commit -m wip'
    [ "$status" -eq 2 ]
}

@test "#324 false positive: a mere mention of 'git commit' in an argument does not trip the guard" {
    run run_guard 'gh pr create --body "run git commit first"'
    [ "$status" -eq 0 ]
}

# --- cross-repository commits (CodeRabbit, PR #325) ---------------------------------------------
#
# `git -C <other> commit` stages into <other>. Scanning the caller's repo instead is wrong in both
# directions: it misses a secret staged in <other>, and it blocks a clean commit to <other> because
# the CALLER happens to have a secret staged. setup() stages a secret in TEST_TMP, so both
# directions are observable from here.

@test "scans the repo named by -C, not the caller's: blocks a secret staged THERE" {
    other="$TEST_TMP/other"
    git init -q -b main "$other"
    git -C "$other" config user.email t@t
    git -C "$other" config user.name t
    git -C "$other" commit -q --allow-empty -m init
    printf 'aws_key = "AKIAABCDEFGHIJKLMNOP"\n' > "$other/leak.txt"
    git -C "$other" add leak.txt

    # Unstage the caller's own secret so only the other repo can be the source of a block.
    git rm -q --cached secret.txt

    run run_guard "git -C $other commit -m wip"
    [ "$status" -eq 2 ]
    [[ "$output" == *"leak.txt"* ]]
}

@test "does not block a clean cross-repo commit because the CALLER has a secret staged" {
    other="$TEST_TMP/clean"
    git init -q -b main "$other"
    git -C "$other" config user.email t@t
    git -C "$other" config user.name t
    git -C "$other" commit -q --allow-empty -m init
    printf 'nothing sensitive\n' > "$other/ok.txt"
    git -C "$other" add ok.txt

    # secret.txt is still staged HERE (setup), and must not be attributed to the other repo.
    run run_guard "git -C $other commit -m wip"
    [ "$status" -eq 0 ]
}

@test "AWS documented example key is not blocked" {
    git reset -q
    printf 'aws_key = "AKIA%s"\n' "IOSFODNN7EXAMPLE" > secret.txt
    git add secret.txt
    run run_guard 'git commit -m wip'
    [ "$status" -eq 0 ]
}

@test "an example key does not shield a real key on the same line" {
    git reset -q
    printf 'a=AKIA%s b=AKIA%s\n' "IOSFODNN7EXAMPLE" "ABCDEFGHIJKLMNOP" > secret.txt
    git add secret.txt
    run run_guard 'git commit -m wip'
    [ "$status" -eq 2 ]
}

@test "blocks a PEM key stored with escaped newlines" {
    git reset -q
    printf '{"pem":"-----BEGIN RSA %s-----\\nabc\\n"}\n' "PRIVATE KEY" > secret.txt
    git add secret.txt
    run run_guard 'git commit -m wip'
    [ "$status" -eq 2 ]
}

@test "blocks a PEM key with base64 glued to the header" {
    git reset -q
    printf 'k=-----BEGIN %s-----MIIEvQIBADANBgkqhkiG9w0BAQEFAASC\n' "PRIVATE KEY" > secret.txt
    git add secret.txt
    run run_guard 'git commit -m wip'
    [ "$status" -eq 2 ]
}

@test "blocks a space-joined PEM key" {
    git reset -q
    printf 'KEY="-----BEGIN %s----- MIIEvQIBADANBgkqhkiG9w0BAQEFAASC"\n' "PRIVATE KEY" > secret.txt
    git add secret.txt
    run run_guard 'git commit -m wip'
    [ "$status" -eq 2 ]
}

@test "blocks a PEM key with double-escaped newlines" {
    git reset -q
    printf '{"pem":"-----BEGIN RSA %s-----\\\\nabc"}\n' "PRIVATE KEY" > secret.txt
    git add secret.txt
    run run_guard 'git commit -m wip'
    [ "$status" -eq 2 ]
}

@test "blocks a PEM header with trailing whitespace" {
    git reset -q
    printf -- '-----BEGIN RSA %s----- \n' "PRIVATE KEY" > secret.txt
    git add secret.txt
    run run_guard 'git commit -m wip'
    [ "$status" -eq 2 ]
}

@test "prose quoting a PEM header mid-sentence is not blocked" {
    git reset -q
    printf 'fixture: -----BEGIN RSA %s----- with a short fake body\n' "PRIVATE KEY" > secret.txt
    git add secret.txt
    run run_guard 'git commit -m wip'
    [ "$status" -eq 0 ]
}

# --- #1175: a target the matcher cannot name fails closed, it is never scanned as the cwd -------

@test "#1175: blocks, naming the problem, when the target dir is an expansion (cwd is no repo)" {
    local elsewhere
    elsewhere="$(mktemp -d)"
    cd "$elsewhere"
    run run_guard 'git -C "$TARGET" commit -m wip'
    rm -rf "$elsewhere"
    [ "$status" -eq 2 ]
    [[ "$output" == *"cannot tell which repository"* ]]
    [[ "$output" == *'git -C "$TARGET" commit -m wip'* ]]
}

@test "#1175: blocks an absolute --git-dir (with -C) instead of scanning the cwd" {
    local elsewhere
    elsewhere="$(mktemp -d)"
    cd "$elsewhere"
    run run_guard "git --git-dir=$TEST_TMP/.git -C $TEST_TMP commit -m wip"
    rm -rf "$elsewhere"
    [ "$status" -eq 2 ]
    [[ "$output" == *"cannot tell which repository"* ]]
}

@test "#1175: a sudo chroot target blocks as unresolved" {
    run run_guard 'sudo -R /tmp/jail git -C /repo commit -m wip'
    [ "$status" -eq 2 ]
    [[ "$output" == *"cannot tell which repository"* ]]
}

@test "#1175: a literal -C still scans that repo, not the cwd" {
    local elsewhere
    elsewhere="$(mktemp -d)"
    cd "$elsewhere"
    run run_guard "git -C $TEST_TMP commit -m wip"
    rm -rf "$elsewhere"
    [ "$status" -eq 2 ]
    [[ "$output" == *"appear to contain a secret"* ]]
}

@test "#1175: the block message names the cause and a remedy that works for it" {
    run run_guard 'git -C "$TARGET" commit -m wip'
    [[ "$output" == *"expansion"* && "$output" == *"git -C /absolute/path"* ]]
    run run_guard 'GIT_DIR=rel/.git git commit -m wip'
    [[ "$output" == *"GIT_DIR"* && "$output" == *"leading '! '"* ]]
    [[ "$output" != *"git -C /absolute/path"* ]]
    run run_guard 'sudo -R /tmp/jail git -C /repo commit -m wip'
    [[ "$output" == *"chroot"* && "$output" == *"leading '! '"* ]]
}

@test "#1175: the message for a prefix expansion or an env -S value does not offer a useless -C" {
    run run_guard 'sudo -u $USER git commit -m wip'
    [ "$status" -eq 2 ]
    [[ "$output" == *"option"* && "$output" != *"git -C /absolute/path"* ]]
    run run_guard "env -S '-C a\\_b' git commit -m wip"
    [ "$status" -eq 2 ]
    [[ "$output" == *"env -S"* && "$output" != *"git -C /absolute/path"* ]]
}

@test "#1175: a relative GIT_DIR is blocked, not scanned as the cwd" {
    run run_guard 'GIT_DIR=rel/.git git commit -m wip'
    [ "$status" -eq 2 ]
    [[ "$output" == *"cannot tell which repository"* ]]
}

@test "#1177: a commit inside a -c string blocks with the wrapper cause and a remedy outside the wrapper" {
    local c
    for c in "su -c 'git commit -m x'" "flock /tmp/l -c 'git commit -m x'" "runuser -c 'git commit -m x' root" \
             "script -qc 'git commit -m x' /dev/null"; do
        echo "case: $c"
        run run_guard "$c"
        [ "$status" -eq 2 ]
        [[ "$output" == *"cannot tell which repository"* ]]
        [[ "$output" == *"-c string"* && "$output" == *"outside the wrapper"* && "$output" == *"leading '! '"* ]]
        [[ "$output" != *"an expansion"* ]]
    done
}

@test "#1179: a cd before the commit scans the directory it moves into, not the cwd" {
    local elsewhere
    elsewhere="$(mktemp -d)"
    cd "$elsewhere"
    run run_guard "cd '$TEST_TMP' && git commit -m wip"
    cd "$TEST_TMP"
    rm -rf "$elsewhere"
    [ "$status" -eq 2 ]
    [[ "$output" == *"appear to contain a secret"* ]]
}

@test "#1179 review: each unresolved reason prints its own Cause sentence" {
    local c cause
    while IFS='|' read -r cause c; do
        run run_guard "$c"
        [ "$status" -eq 2 ] || { echo "$c -> $status"; return 1; }
        [[ "$output" == *"Cause: $cause"* ]] || { echo "$c -> $output"; return 1; }
    done <<'CASES'
GIT_WORK_TREE / --work-tree / core.worktree|GIT_WORK_TREE=/w git commit -m wip
GIT_INDEX_FILE makes the commit|GIT_INDEX_FILE=/i git commit -m wip
GIT_DIR, GIT_WORK_TREE or GIT_INDEX_FILE is exported|export GIT_INDEX_FILE=/i && git commit -m wip
a cd (or pushd / popd) before the commit|cd /missing; git commit -m wip
the command holds several commits|git commit -m a && git -C /o commit -m b
CASES
}

@test "#1179 review: a published directory that is no repository blocks, it does not skip the scan" {
    run run_guard "git -C /nonexistent-1179-dir commit -m wip"
    [ "$status" -eq 2 ]
    [[ "$output" == *"cannot tell which repository"* ]]
}

run_guard_in() {
    jq -nc --arg cmd "$2" --arg cwd "$1" '{tool_name: "Bash", cwd: $cwd, tool_input: {command: $cmd}}' | "$GUARD"
}

@test "#1179 round 2: the missing-directory block names the path and its Cause" {
    run run_guard "git -C /nonexistent-1179-dir commit -m wip"
    [ "$status" -eq 2 ]
    [[ "$output" == *"Cause: the directory this commit was read to run in is not a git repository"* ]]
    [[ "$output" == *"/nonexistent-1179-dir"* ]]
}

@test "#1179 round 2: bootstrap one-liners into a directory that does not exist yet stay blocked" {
    # mkdir -p and git init both succeed on a directory that already holds staged work, so a
    # commit after them cannot be assumed to have nothing to scan
    # sent WITH a payload cwd: without one a relative directory blocks as `nocwd` and never reaches `missing`
    run run_guard_in "$TEST_TMP" "git init -q x1179 && git -C x1179 commit -m wip"
    [ "$status" -eq 2 ]
    [[ "$output" == *"Cause: the directory this commit was read to run in"* ]]
    [[ "$output" == *"x1179"* ]]
    # the mkdir && cd form blocks too, but as an unreadable cd: a cd after another command of its list
    # may have been skipped, so it never gets as far as `missing`
    run run_guard_in "$TEST_TMP" "mkdir x1179 && cd x1179 && git init -q && git commit -m wip"
    [ "$status" -eq 2 ]
    [[ "$output" == *"Cause: a cd (or pushd / popd) before the commit"* ]]
}

@test "#1179 round 2: chroot and pushd have their own rows in the Cause table" {
    run run_guard "chroot /jail git commit -m wip"
    [ "$status" -eq 2 ]
    [[ "$output" == *"Cause: sudo -R / --chroot runs git inside a jail"* ]]
    run run_guard "pushd /a && git commit -m wip"
    [ "$status" -eq 2 ]
    [[ "$output" == *"Cause: a cd (or pushd / popd) before the commit"* ]]
}

@test "#1179 round 2: the scan runs in the payload cwd, not the hook process cwd" {
    local elsewhere
    elsewhere="$(mktemp -d)"
    cd "$elsewhere"
    run run_guard_in "$TEST_TMP" "git commit -m wip"
    cd "$TEST_TMP"
    rm -rf "$elsewhere"
    [ "$status" -eq 2 ]
    [[ "$output" == *"appear to contain a secret"* ]]
}

@test "#1179 round 2: a relative directory from a cd resolves against the payload cwd" {
    local elsewhere
    mkdir "$TEST_TMP/sub"
    git -C "$TEST_TMP/sub" init -q -b main
    # the fixture key is assembled so this test file carries no token literal of its own
    printf 'aws_key = "%s%s"\n' AKIA ABCDEFGHIJKLMNOP > "$TEST_TMP/sub/s.txt"
    git -C "$TEST_TMP/sub" add s.txt
    git -C "$TEST_TMP" reset -q secret.txt
    elsewhere="$(mktemp -d)"
    cd "$elsewhere"
    run run_guard_in "$TEST_TMP" "cd sub && git commit -m wip"
    cd "$TEST_TMP"
    rm -rf "$elsewhere"
    [ "$status" -eq 2 ]
    [[ "$output" == *"appear to contain a secret"* ]]
}

@test "#1179 round 2: a relative directory with no payload cwd is unresolved" {
    run run_guard "cd sub && git commit -m wip"
    [ "$status" -eq 2 ]
    [[ "$output" == *"Cause: the commit's directory is relative"* ]]
}

@test "#1186: a payload cwd that is relative or no directory blocks instead of using the hook cwd" {
    local p
    for p in relative/dir "$TEST_TMP/secret.txt" "$TEST_TMP/missing"; do
        run bash -c 'jq -nc --arg c "git commit -m wip" --arg d "$2" "{tool_name:\"Bash\",tool_input:{command:\$c},cwd:\$d}" | "$1"' _ "$GUARD" "$p"
        [ "$status" -eq 2 ] || { echo "allowed: $p"; return 1; }
        [[ "$output" == *"payload's cwd is relative or is not a directory"* ]]
    done
}

@test "#1186 review: a bad payload cwd does not block a commit with an absolute git -C" {
    run bash -c 'jq -nc --arg c "git -C $2 commit -m wip" "{tool_name:\"Bash\",tool_input:{command:\$c},cwd:\"relative/dir\"}" | "$1"' _ "$GUARD" "$TEST_TMP"
    [ "$status" -eq 2 ]
    [[ "$output" == *"appear to contain a secret"* ]]
    [[ "$output" != *"payload's cwd"* ]]
}

@test "#1186: shapes the matcher reads only as unresolved are blocked, not scanned in the wrong repo" {
    local c
    for c in 'echo "$(git commit -m x)"' "bash -c 'git commit -m x'" 'env $OPT /tmp git commit -m x' \
             'GIT_CONFIG_PARAMETERS="core.worktree=/w" git commit -m x' "trap 'cd /clean' DEBUG; git commit -m x" \
             'C=cd; $C /other && git commit -m x'; do
        run run_guard "$c"
        [ "$status" -eq 2 ] || { echo "allowed: $c"; return 1; }
        [[ "$output" == *"cannot tell which repository"* ]]
    done
}

@test "#1179 round 4: stray and sourced have their own Cause sentences" {
    run run_guard "git help commit && git commit -m wip"
    [ "$status" -eq 2 ]
    [[ "$output" == *"Cause: a word commit sits in a command this guard does not read as a commit"* ]]
    run run_guard "source ./e && git commit -m wip"
    [ "$status" -eq 2 ]
    [[ "$output" == *"Cause: a sourced file or eval string can change the directory or the environment"* ]]
    [[ "$output" != *"is exported"* ]]
}
