#!/usr/bin/env bats
#
# Unit tests for ai_clients/claude/hooks/commit_body_wrap.sh
#
# Focus: the shared matcher integration (dotfiles-linux-dev#324) — does the hook actually reflow the
# message file for all four `git commit` invocation shapes, and does it correctly leave a mere
# mention of "git commit" alone? The reflow mechanics themselves are exercised implicitly (a
# rewrite only happens when the matcher lets the hook past its early exit).
#
# Strategy: write a message file whose body has one line > 72 chars, run the hook with `-F
# <file>`, and check whether the file was rewritten (MATCH) or left untouched (MISS / no match).
#
# Run locally:  bats tests/            (install with: sudo apt-get install -y bats)

setup() {
    GUARD="$(cd "$BATS_TEST_DIRNAME/.." && pwd)/ai_clients/claude/hooks/commit_body_wrap.sh"
    TEST_TMP="$(mktemp -d)"
    MSG_FILE="$TEST_TMP/msg.txt"
}

teardown() {
    rm -rf "$TEST_TMP"
}

write_long_body() {
    cat > "$MSG_FILE" <<'MSG'
subject line

This single body line is deliberately long enough that it exceeds the seventy two character wrap limit and must be reflowed by the hook.
MSG
}

payload() {
    jq -nc --arg cmd "$1" '{tool_name: "Bash", tool_input: {command: $cmd}}'
}

run_guard() {
    payload "$1" | "$GUARD"
}

# --- issue #324 table: all four invocation shapes -----------------------------------------------

@test "#324 row 1/4: reflows body for bare git commit -F <file>" {
    write_long_body
    run run_guard "git commit -F $MSG_FILE"
    [ "$status" -eq 0 ]
    run grep -c '.\{73,\}' "$MSG_FILE"
    [ "$output" -eq 0 ]
}

@test "#324 row 2/4: reflows body for rtk git commit -F <file>" {
    write_long_body
    run run_guard "rtk git commit -F $MSG_FILE"
    [ "$status" -eq 0 ]
    run grep -c '.\{73,\}' "$MSG_FILE"
    [ "$output" -eq 0 ]
}

@test "#324 row 3/4: reflows body for rtk proxy git commit -F <file> (was a MISS pre-#324)" {
    write_long_body
    run run_guard "rtk proxy git commit -F $MSG_FILE"
    [ "$status" -eq 0 ]
    run grep -c '.\{73,\}' "$MSG_FILE"
    [ "$output" -eq 0 ]
}

@test "#324 row 4/4: reflows body for git add -A && rtk proxy git commit -F <file> (was a MISS pre-#324)" {
    write_long_body
    run run_guard "git add -A && rtk proxy git commit -F $MSG_FILE"
    [ "$status" -eq 0 ]
    run grep -c '.\{73,\}' "$MSG_FILE"
    [ "$output" -eq 0 ]
}

@test "#324 false positive: a mere mention of 'git commit' in an argument leaves the file untouched" {
    write_long_body
    before="$(cat "$MSG_FILE")"
    run run_guard "gh pr create --body \"run git commit first\" -F $MSG_FILE"
    [ "$status" -eq 0 ]
    after="$(cat "$MSG_FILE")"
    [ "$before" = "$after" ]
}

# --- issue #961: inline -m bodies are blocked, and commits inside `bash <script>.sh` are seen ----
# 127 chars of two-letter words: over the 72 target, and wrappable (so not exempt as one token).

LONG_BODY="$(printf 'ab %.0s' $(seq 1 42))"

@test "#961: BLOCKS a multi -m commit whose body paragraph is over the limit" {
    run run_guard "git commit -m 'feat: x' -m '$LONG_BODY'"
    [ "$status" -eq 2 ]
    [[ "$output" == *"126 chars"* ]]
    [[ "$output" == *"72"* ]]
}

@test "#961: BLOCKS a single -m whose own body lines (after the title) are over the limit" {
    run run_guard "git commit -m 'feat: x

$LONG_BODY'"
    [ "$status" -eq 2 ]
}

@test "#961: PASSES a multi -m commit with a short body" {
    run run_guard "git commit -m 'feat: x' -m 'short body line'"
    [ "$status" -eq 0 ]
}

@test "#961: a long TITLE alone is not a body problem (the title guard owns it)" {
    run run_guard "git commit -m '$LONG_BODY'"
    [ "$status" -eq 0 ]
}

@test "#961: PASSES an over-long single token (URL) in the body, which cannot be wrapped" {
    run run_guard "git commit -m 'feat: x' -m 'https://example.com/$(printf 'a%.0s' $(seq 1 90))'"
    [ "$status" -eq 0 ]
}

@test "#961: BLOCKS a long -m body inside bash <script>.sh" {
    printf 'git add -A\ngit commit -m "feat: x" -m "%s"\n' "$LONG_BODY" > "$TEST_TMP/c.sh"
    run run_guard "bash $TEST_TMP/c.sh"
    [ "$status" -eq 2 ]
}

@test "#961: PASSES a bash <script>.sh whose commit body is short" {
    printf 'git commit -m "feat: x" -m "short"\n' > "$TEST_TMP/c.sh"
    run run_guard "bash $TEST_TMP/c.sh"
    [ "$status" -eq 0 ]
}

@test "#961: PASSES (fails open) when the script is unreadable" {
    run run_guard "bash $TEST_TMP/does-not-exist.sh"
    [ "$status" -eq 0 ]
}

@test "#961: PASSES a -m body built from shell expansion (cannot be measured)" {
    run run_guard "git commit -m 'feat: x' -m \"\$(printf '%0100d' 0)\""
    [ "$status" -eq 0 ]
}

@test "#961: PASSES a long body line that is one token followed by a trailing space" {
    run run_guard "git commit -m 'feat: x' -m 'https://example.com/$(printf 'a%.0s' $(seq 1 90)) '"
    [ "$status" -eq 0 ]
}

@test "#961: stops reading options at --, so a -m-looking pathspec is not a message" {
    run run_guard "git commit -m 'feat: x' -- '-m $LONG_BODY'"
    [ "$status" -eq 0 ]
}

@test "#961: a value-taking option (--author) does not leak into the messages" {
    run run_guard "git commit --author '-m $LONG_BODY' -m 'feat: x'"
    [ "$status" -eq 0 ]
}

@test "#961: a script that does cd before -F <relative> is left untouched (fail open)" {
    write_long_body
    before="$(cat "$MSG_FILE")"
    cd "$TEST_TMP"
    printf 'cd /tmp\ngit commit -F msg.txt\n' > "$TEST_TMP/c.sh"
    run run_guard "bash $TEST_TMP/c.sh"
    [ "$status" -eq 0 ]
    [ "$before" = "$(cat "$TEST_TMP/msg.txt")" ]
}

@test "#961: bash -n (syntax check only) does not block a script holding a long body" {
    printf 'git commit -m "feat: x" -m "%s"\n' "$LONG_BODY" > "$TEST_TMP/c.sh"
    run run_guard "bash -n $TEST_TMP/c.sh"
    [ "$status" -eq 0 ]
}

@test "#961: a script with a heredoc is not scanned (heredoc body is data)" {
    printf 'cat <<EOF\ngit commit -m "feat: x" -m "%s"\nEOF\n' "$LONG_BODY" > "$TEST_TMP/c.sh"
    run run_guard "bash $TEST_TMP/c.sh"
    [ "$status" -eq 0 ]
}

@test "#961: a quoted ; in an unrelated argument does not make a bash invocation" {
    printf 'git commit -m "feat: x" -m "%s"\n' "$LONG_BODY" > "$TEST_TMP/c.sh"
    run run_guard "printf '%s' 'a; bash $TEST_TMP/c.sh'"
    [ "$status" -eq 0 ]
}

@test "#961/#1198: a relative script path after cd is resolved through the cd, and refused when missing there" {
    printf 'git commit -m "feat: x" -m "%s"\n' "$LONG_BODY" > "$TEST_TMP/c.sh"
    cd "$TEST_TMP"
    run run_guard "cd /tmp && bash c.sh"
    [ "$status" -eq 2 ]
}

@test "#961: -F <relative> is anchored to ITS OWN commit's git -C dir, not the first commit's" {
    mkdir "$TEST_TMP/a" "$TEST_TMP/b"
    for d in a b; do
        printf 'subject\n\n%s\n' "$LONG_BODY" > "$TEST_TMP/$d/msg.txt"
    done
    decoy="$(cat "$TEST_TMP/a/msg.txt")"
    run run_guard "git -C $TEST_TMP/a commit -m first; git -C $TEST_TMP/b commit -F msg.txt"
    [ "$status" -eq 0 ]
    [ "$decoy" = "$(cat "$TEST_TMP/a/msg.txt")" ]
    run grep -c '.\{73,\}' "$TEST_TMP/b/msg.txt"
    [ "$output" -eq 0 ]
}

@test "#1175: a relative -F of a commit whose target is unresolved is not rewritten in the cwd" {
    mkdir "$TEST_TMP/cwd" "$TEST_TMP/target"
    printf 'subject\n\n%s\n' "$LONG_BODY" > "$TEST_TMP/cwd/msg.txt"
    before="$(cat "$TEST_TMP/cwd/msg.txt")"
    cd "$TEST_TMP/cwd"
    run run_guard "git --git-dir=$TEST_TMP/target/.git -C $TEST_TMP/target commit -F msg.txt"
    [ "$status" -eq 0 ]
    [ "$before" = "$(cat "$TEST_TMP/cwd/msg.txt")" ]
}

@test "#1175: a sudo chroot commit's absolute -F is the jail's file, never reflowed on the host" {
    write_long_body
    before="$(cat "$MSG_FILE")"
    run run_guard "sudo -R /j git commit -F $MSG_FILE"
    [ "$status" -eq 0 ]
    [ "$before" = "$(cat "$MSG_FILE")" ]
    run run_guard "sudo --chroot=/j git commit -F $MSG_FILE"
    [ "$status" -eq 0 ]
    [ "$before" = "$(cat "$MSG_FILE")" ]
}

@test "#1175: --file=<abs> and -F<abs> are still found and reflowed" {
    local c
    for c in "git commit --file=$MSG_FILE" "git commit -F$MSG_FILE" "git -C /x commit --file $MSG_FILE"; do
        write_long_body
        run run_guard "$c"
        [ "$status" -eq 0 ]
        run grep -c '.\{73,\}' "$MSG_FILE"
        [ "$output" -eq 0 ]
    done
}

@test "#1175: two file-fed commits are ambiguous, so neither absolute file is reflowed" {
    write_long_body
    before="$(cat "$MSG_FILE")"
    run run_guard "git commit -F $MSG_FILE; git commit -F /nonexistent/other"
    [ "$status" -eq 0 ]
    [ "$before" = "$(cat "$MSG_FILE")" ]
}

@test "#1175: a plain or --git-dir commit's absolute -F is still reflowed" {
    local c
    for c in "git commit -F $MSG_FILE" "git --git-dir=/x commit -F $MSG_FILE" "git -C /x commit -F $MSG_FILE"; do
        write_long_body
        run run_guard "$c"
        [ "$status" -eq 0 ]
        run grep -c '.\{73,\}' "$MSG_FILE"
        [ "$output" -eq 0 ]
    done
}

@test "#1175: an absolute -F is still reflowed when the target is unresolved" {
    write_long_body
    run run_guard "git --git-dir=/nowhere/.git commit -F $MSG_FILE"
    [ "$status" -eq 0 ]
    run grep -c '.\{73,\}' "$MSG_FILE"
    [ "$output" -eq 0 ]
}

@test "#961: a git commit -m example inside a heredoc in a command is data, not a commit" {
    run run_guard "cat <<'123'
git commit -m 'feat: x' -m '$LONG_BODY'
123"
    [ "$status" -eq 0 ]
}

@test "#961: a heredoc with a digits-only delimiter is stripped from a script" {
    printf "cat <<'123'\ngit commit -m \"feat: x\" -m \"%s\"\n123\n" "$LONG_BODY" > "$TEST_TMP/c.sh"
    run run_guard "bash $TEST_TMP/c.sh"
    [ "$status" -eq 0 ]
}

@test "#961: git -C /a, cd /b, then -F msg.txt rewrites neither message file" {
    mkdir "$TEST_TMP/a" "$TEST_TMP/b"
    for d in a b; do printf 'subject\n\n%s\n' "$LONG_BODY" > "$TEST_TMP/$d/msg.txt"; done
    before="$(cat "$TEST_TMP/a/msg.txt")"
    cd "$TEST_TMP/a"
    run run_guard "git -C $TEST_TMP/a commit -m first; cd $TEST_TMP/b; git commit -F msg.txt"
    [ "$status" -eq 0 ]
    [ "$before" = "$(cat "$TEST_TMP/a/msg.txt")" ]
    [ "$before" = "$(cat "$TEST_TMP/b/msg.txt")" ]
}

@test "#961: a quoted heredoc delimiter containing a space hides the body from scanning" {
    run run_guard "cat <<'END WORD'
git commit -m 'feat: x' -m '$LONG_BODY'
END WORD"
    [ "$status" -eq 0 ]
}

@test "#961: BLOCKS a long body after a here-string (<<< is not a heredoc)" {
    run run_guard "read x <<< \"\$y\"
git commit -m 'feat: x' -m '$LONG_BODY'"
    [ "$status" -eq 2 ]
}

@test "#961: BLOCKS git commit -S -m <title> -m <long body> (-S takes no separate value)" {
    run run_guard "git commit -S -m 'feat: x' -m '$LONG_BODY'"
    [ "$status" -eq 2 ]
}

# --- #1198: unresolved script mark and payload cwd ------------------------------------------------

@test "#1198: refuses a script the expander could not resolve (fail closed)" {
    run run_guard 'source nosuch.sh'
    [ "$status" -eq 2 ]
    [[ "$output" == *"OWNER-ONLY"* ]]
}

@test "#1198: a relative script resolves against the payload cwd, not the hook cwd" {
    mkdir "$TEST_TMP/real" "$TEST_TMP/proc"
    body="$(printf 'word %.0s' $(seq 1 40))"
    printf 'git commit -m "feat: x" -m "%s"\n' "$body" > "$TEST_TMP/real/long.sh"
    printf 'echo clean\n' > "$TEST_TMP/proc/long.sh"
    cd "$TEST_TMP/proc"
    run bash -c 'jq -nc --arg c "$1" --arg d "$2" "{tool_name:\"Bash\",cwd:\$d,tool_input:{command:\$c}}" | "$3"' _ 'bash long.sh' "$TEST_TMP/real" "$GUARD"
    [ "$status" -eq 2 ]
}

@test "#1198: a relative -F inside a script resolves against the payload cwd, not the hook cwd" {
    mkdir "$TEST_TMP/real" "$TEST_TMP/proc"
    printf 'git commit -F msg.txt\n' > "$TEST_TMP/real/run.sh"
    printf 'subject\n\n%s\n' "$LONG_BODY" > "$TEST_TMP/real/msg.txt"
    printf 'subject\n\nshort body\n' > "$TEST_TMP/proc/msg.txt"
    cp "$TEST_TMP/real/msg.txt" "$TEST_TMP/real.orig"
    cd "$TEST_TMP/proc"
    run bash -c 'jq -nc --arg c "$1" --arg d "$2" "{tool_name:\"Bash\",cwd:\$d,tool_input:{command:\$c}}" | "$3"' _ 'bash run.sh' "$TEST_TMP/real" "$GUARD"
    [ "$status" -eq 0 ]
    run cmp -s "$TEST_TMP/real/msg.txt" "$TEST_TMP/real.orig"
    [ "$status" -ne 0 ]
    [ "$(cat "$TEST_TMP/proc/msg.txt")" = "$(printf 'subject\n\nshort body')" ]
}
