#!/usr/bin/env bats
#
# Unit tests for ai_clients/claude/hooks/gate_bypass_guard.sh (dotfiles-linux-dev#1143)
#
# The hook is a pure stdin->exit-code filter: a PreToolUse JSON payload in, exit 0 (allow) or
# 2 (block) out. Every test feeds a payload and asserts the exit code, plus the refusal text
# for the blocked cases (owner-only wording and the `! <command>` form).

setup() {
    GUARD="$(cd "$BATS_TEST_DIRNAME/.." && pwd)/ai_clients/claude/hooks/gate_bypass_guard.sh"
    TEST_TMP="$(mktemp -d)"
    cd "$TEST_TMP"
}

teardown() {
    rm -rf "$TEST_TMP"
}

payload() {
    jq -nc --arg cmd "$1" --arg cwd "$PWD" \
        '{tool_name: "Bash", cwd: $cwd, tool_input: {command: $cmd}}'
}

run_guard() {
    payload "$1" | "$GUARD"
}

assert_refused() {
    run run_guard "$1"
    [ "$status" -eq 2 ]
    [[ "$output" == *"OWNER-ONLY"* ]]
    [[ "$output" == *"! <command>"* ]]
}

assert_allowed() {
    run run_guard "$1"
    [ "$status" -eq 0 ]
}

# --- refusals: one per token ---------------------------------------------------------------

@test "refuses git commit --no-verify" {
    assert_refused 'git commit --no-verify -m "feat: x"'
}

@test "refuses rtk git commit -m with trailing --no-verify" {
    assert_refused 'rtk git commit -m "feat: x" --no-verify'
}

@test "refuses git push --no-verify" {
    assert_refused 'git push --no-verify origin HEAD'
}

@test "refuses git merge --no-verify" {
    assert_refused 'git merge --no-verify topic'
}

@test "refuses --no-verify on a commit chained after &&" {
    assert_refused 'git add -A && git commit --no-verify -m "x"'
}

@test "refuses GATE_CHANGE_OK= prefix" {
    assert_refused 'GATE_CHANGE_OK=1 git commit -m "x"'
}

@test "refuses exported GATE_CHANGE_OK" {
    assert_refused 'export GATE_CHANGE_OK=yes; git commit -m "x"'
}

@test "refuses SKIP= before git" {
    assert_refused 'SKIP=ruff git commit -m "x"'
}

@test "refuses SKIP= before rtk git" {
    assert_refused 'SKIP=ruff,codespell rtk git commit -m "x"'
}

@test "refuses a gate-change-ok: line in an inline -m message" {
    assert_refused 'git commit -m "chore: relax gate" -m "gate-change-ok: owner agreed"'
}

@test "refuses a gate-change-ok: line inside a heredoc message" {
    cmd="$(printf '%s\n' "git commit -F- <<'MSG'" 'chore: relax gate' '' 'gate-change-ok: because' 'MSG')"
    assert_refused "$cmd"
}

@test "refuses a gate-change-ok: line in a readable -F file" {
    printf 'chore: relax gate\n\ngate-change-ok: because\n' > msg.txt
    assert_refused 'git commit -F msg.txt'
}

# --- ordinary commands pass ----------------------------------------------------------------

@test "allows an ordinary commit" {
    assert_allowed 'git commit -m "feat: add thing"'
}

@test "allows an ordinary commit through -F file" {
    printf 'feat: add thing\n\nplain body\n' > msg.txt
    assert_allowed 'git commit -F msg.txt'
}

@test "allows an ordinary push and merge" {
    assert_allowed 'git push origin HEAD:refs/heads/feat/x'
    assert_allowed 'git merge --no-ff topic'
}

@test "allows --no-verify quoted inside a commit message" {
    assert_allowed 'git commit -m "docs: explain why --no-verify is owner-only"'
}

@test "allows --no-verify inside a grep pattern" {
    assert_allowed 'grep -rn -- "--no-verify" ai_clients/'
}

@test "allows --no-verify on a non-gated git subcommand" {
    assert_allowed 'git log --no-verify'
}

@test "allows a commit message that merely mentions gate-change-ok: mid-line" {
    assert_allowed 'git commit -m "docs: the gate-change-ok: line is owner-only"'
}

# --- CodeRabbit review of #1145 ------------------------------------------------------------

@test "refuses a quoted --no-verify option argument" {
    assert_refused 'git push "--no-verify" origin HEAD'
    assert_refused "git commit '--no-verify' -m x"
}

@test "refuses --no-verify after repeated whitespace" {
    assert_refused 'git  push --no-verify origin HEAD'
    assert_refused 'git commit   -m x  --no-verify'
    assert_refused "$(printf 'git\tpush\t--no-verify')"
}

@test "allows a gate-change-ok: pattern in grep chained before an ordinary commit" {
    assert_allowed "grep -n 'gate-change-ok:' policy.txt && git commit -m 'docs: update policy'"
}

@test "refuses the commit's -F file even when an earlier command has a -F" {
    printf 'chore: x\n\ngate-change-ok: because\n' > bypass.txt
    assert_refused 'grep -F needle README.md && git commit -F bypass.txt'
}

@test "refuses a quoted -F filename containing spaces" {
    printf 'chore: x\n\ngate-change-ok: because\n' > 'commit message.txt'
    assert_refused 'git commit -F "commit message.txt"'
}

@test "refuses --file= and -Fpath spellings" {
    printf 'chore: x\n\ngate-change-ok: because\n' > msg.txt
    assert_refused 'git commit --file=msg.txt'
    assert_refused 'git commit -Fmsg.txt'
}

@test "resolves the -F file from the commit's cd directory" {
    mkdir sub
    printf 'chore: x\n\ngate-change-ok: because\n' > sub/msg.txt
    assert_refused "cd $TEST_TMP/sub && git commit -F msg.txt"
}

@test "resolves the -F file from the commit's git -C directory" {
    mkdir sub
    printf 'chore: x\n\ngate-change-ok: because\n' > sub/msg.txt
    assert_refused 'git -C sub commit -F msg.txt'
}

@test "refuses the bypass line in the second of two commits" {
    printf 'chore: x\n\ngate-change-ok: because\n' > bad.txt
    printf 'feat: fine\n' > ok.txt
    assert_refused 'git commit -F ok.txt && git commit -F bad.txt'
}

# --- relative -F resolution: apply every literal cd in order, otherwise fail closed ----------

@test "refuses a relative -F bypass file after a relative cd" {
    mkdir sub
    printf 'chore: x\n\ngate-change-ok: because\n' > sub/msg.txt
    assert_refused 'cd sub && git commit -F msg.txt'
}

@test "applies two chained cds in order" {
    mkdir -p a/b
    printf 'chore: x\n\ngate-change-ok: because\n' > a/b/msg.txt
    assert_refused 'cd a && cd b && git commit -F msg.txt'
}

@test "allows a relative -F ordinary file after chained cds" {
    mkdir -p a/b
    printf 'feat: fine\n' > a/b/msg.txt
    assert_allowed 'cd a && cd b && git commit -F msg.txt'
}

@test "fails closed on a relative -F after a cd with shell expansion" {
    printf 'feat: fine\n' > msg.txt
    run run_guard 'cd "$X" && git commit -F msg.txt'
    [ "$status" -eq 2 ]
    [[ "$output" == *"absolute -F path"* ]]
}

@test "fails closed on a relative -F after pushd or cd -" {
    printf 'feat: fine\n' > msg.txt
    run run_guard 'pushd sub && git commit -F msg.txt'
    [ "$status" -eq 2 ]
    run run_guard 'cd - && git commit -F msg.txt'
    [ "$status" -eq 2 ]
}

@test "fails closed on a relative -F that does not resolve to a readable file" {
    run run_guard 'git commit -F missing.txt'
    [ "$status" -eq 2 ]
    [[ "$output" == *"absolute -F path"* ]]
}

@test "checks an absolute -F path even after a cd with shell expansion" {
    printf 'chore: x\n\ngate-change-ok: because\n' > "$TEST_TMP/abs.txt"
    assert_refused "cd \"\$X\" && git commit -F $TEST_TMP/abs.txt"
}

@test "allows an absolute ordinary -F path after a cd with shell expansion" {
    printf 'feat: fine\n' > "$TEST_TMP/abs.txt"
    assert_allowed "cd \"\$X\" && git commit -F $TEST_TMP/abs.txt"
}

@test "fails closed on a relative -F with an expanded git -C" {
    printf 'feat: fine\n' > msg.txt
    run run_guard 'git -C "$D" commit -F msg.txt'
    [ "$status" -eq 2 ]
}

# --- directory-changing constructs the guard did not understand: fail closed -----------------

assert_unresolved() {
    run run_guard "$1"
    [ "$status" -eq 2 ]
    [[ "$output" == *"absolute -F path"* ]]
}

@test "fails closed on a relative -F after command/builtin/eval cd" {
    mkdir sub
    printf 'chore: x\n\ngate-change-ok: because\n' > sub/msg.txt
    printf 'feat: decoy\n' > msg.txt
    assert_unresolved 'command cd sub && git commit -F msg.txt'
    assert_unresolved 'builtin cd sub && git commit -F msg.txt'
    assert_unresolved 'eval "cd sub" && git commit -F msg.txt'
}

@test "fails closed on a relative -F after a subshell or sh -c" {
    mkdir sub
    printf 'chore: x\n\ngate-change-ok: because\n' > sub/msg.txt
    printf 'feat: decoy\n' > msg.txt
    assert_unresolved '( cd sub; git commit -F msg.txt )'
    assert_unresolved '(cd sub && git commit -F msg.txt)'
    assert_unresolved "sh -c 'cd sub' && git commit -F msg.txt"
    assert_unresolved 'env -C sub git commit -F msg.txt'
}

@test "a quoted word containing cd after the commit flags does not trip the rule" {
    printf 'feat: fine\n' > msg.txt
    assert_allowed 'git commit -F msg.txt --author "cd <a@b.c>"'
}

@test "scans the message of a commit behind a wrapper (env, command, sudo)" {
    printf 'chore: x\n\ngate-change-ok: because\n' > "$TEST_TMP/abs.txt"
    assert_refused "env FOO=1 git commit -F $TEST_TMP/abs.txt"
    assert_refused "command git commit -F $TEST_TMP/abs.txt"
    assert_refused 'sudo git commit -m x -m "gate-change-ok: y"'
}

@test "a literal cd head is still understood" {
    mkdir sub
    printf 'feat: fine\n' > sub/msg.txt
    assert_allowed 'cd sub && git commit -F msg.txt'
}

# --- option values are not flags ---------------------------------------------------------------

@test "allows --no-verify as the VALUE of a value-taking option" {
    assert_allowed 'git commit -m "--no-verify"'
    assert_allowed 'git commit --message "--no-verify"'
    assert_allowed 'git commit -am "--no-verify"'
    assert_allowed 'git commit -m x --author "--no-verify"'
    assert_allowed 'git push -o "--no-verify" origin HEAD'
    assert_allowed 'git commit --message=--no-verify'
    assert_allowed 'git commit -m--no-verify'
}

@test "still refuses the flag next to a value-taking option" {
    assert_refused 'git commit --no-verify -m x'
    assert_refused 'git commit -m x --no-verify'
    assert_refused 'git commit -am x --no-verify'
    assert_refused 'git push -o ci.skip --no-verify origin HEAD'
}

# --- -F - (stdin): scan only the commit's own heredoc and upstream pipeline --------------------

@test "allows -F - heredoc when an unrelated heredoc holds the marker" {
    cmd="$(printf '%s\n' "cat > n.txt <<'EOF'" 'gate-change-ok: doc' 'EOF' \
        "git commit -F - <<'MSG'" 'feat: fine' 'MSG')"
    assert_allowed "$cmd"
}

@test "refuses -F - heredoc whose own body holds the marker, even with another heredoc" {
    cmd="$(printf '%s\n' "cat > n.txt <<'EOF'" 'plain' 'EOF' \
        "git commit -F - <<'MSG'" 'feat: x' '' 'gate-change-ok: y' 'MSG')"
    assert_refused "$cmd"
}

assert_stdin_refused() {
    run run_guard "$1"
    [ "$status" -eq 2 ]
    [[ "$output" == *"absolute file"* ]]
}

@test "fails closed on a here-string into -F -" {
    assert_stdin_refused "git commit -F - <<<'gate-change-ok: x'"
    assert_stdin_refused "git commit -F- <<< 'feat: fine'"
}

@test "fails closed on any pipeline into -F -, plain or transforming" {
    assert_stdin_refused "printf '%s\n' 'gate-change-ok: because' | git commit -F -"
    assert_stdin_refused "printf 'feat: fine\n' | git commit -F -"
    assert_stdin_refused "printf 'g\x61te-change-ok: x' | git commit -F -"
    assert_stdin_refused "echo Z2F0ZS1jaGFuZ2Utb2s6IHg= | base64 -d | git commit -F -"
    assert_stdin_refused 'cat msg.txt | git commit -F-'
}

@test "fails closed on a < redirect, process substitution or no identifiable source" {
    assert_stdin_refused 'git commit -F - < msg.txt'
    assert_stdin_refused 'git commit -F - < <(printf x)'
    assert_stdin_refused 'git commit -F -'
}

@test "a here-string next to a heredoc opener is still refused" {
    cmd="$(printf '%s\n' "git commit -F - <<<'x' <<'MSG'" 'feat: fine' 'MSG')"
    assert_stdin_refused "$cmd"
}

@test "an unrelated chained heredoc still does not affect a heredoc-fed commit" {
    cmd="$(printf '%s\n' "echo hi && git commit -F- <<-MSG" 'feat: fine' 'MSG')"
    assert_allowed "$cmd"
}

# --- per-subcommand options, per-commit sources, composed -C (#1145 round 3) ------------------

@test "git commit -o is --only and takes no value" {
    assert_refused 'git commit -o "--no-verify" -m x -- README'
    assert_refused 'git commit -o --no-verify -m x'
}

@test "value-taking options differ per subcommand" {
    assert_allowed 'git commit --reuse-message "--no-verify"'
    assert_allowed 'git commit --fixup "--no-verify"'
    assert_allowed 'git merge -s "--no-verify" topic'
    assert_allowed 'git merge --strategy-option "--no-verify" topic'
    assert_allowed 'git push --repo "--no-verify" origin'
    assert_refused 'git merge -s ours --no-verify topic'
    assert_refused 'git push --repo origin --no-verify'
}

@test "refuses the marker in the SECOND of two heredoc-fed commits" {
    cmd="$(printf '%s\n' "git commit -F - <<'A'" 'feat: a' 'A' \
        "git commit -F - <<'B'" 'feat: b' '' 'gate-change-ok: z' 'B')"
    assert_refused "$cmd"
}

@test "allows two clean heredoc-fed commits" {
    cmd="$(printf '%s\n' "git commit -F - <<'A'" 'feat: a' 'A' \
        "git commit -F - <<'B'" 'feat: b' 'B')"
    assert_allowed "$cmd"
}

@test "composes repeated git -C in order" {
    mkdir -p a/b
    printf 'feat: decoy\n' > a/msg.txt
    printf 'chore: x\n\ngate-change-ok: because\n' > a/b/msg.txt
    assert_refused 'git -C a -C b commit -F msg.txt'
}

@test "an absolute git -C resets earlier ones" {
    mkdir -p a
    printf 'chore: x\n\ngate-change-ok: because\n' > "$TEST_TMP/msg.txt"
    mkdir -p other
    printf 'feat: decoy\n' > a/msg.txt
    assert_refused "git -C a -C $TEST_TMP commit -F msg.txt"
}

@test "refuses git commit -n and clusters carrying n, the short --no-verify" {
    assert_refused 'git commit -n -m x'
    assert_refused 'git commit -nm x'
    assert_refused 'git commit -anm x'
    assert_allowed 'git push -n origin HEAD'
    assert_allowed 'git merge -n topic'
    assert_allowed 'git commit -am x'
}

@test "refuses an unambiguous abbreviation of --no-verify" {
    assert_refused 'git commit --no-veri -m x'
    assert_refused 'git push --no-verif origin HEAD'
}

@test "reads abbreviated --message and --file" {
    printf 'chore: x\n\ngate-change-ok: because\n' > msg.txt
    assert_refused 'git commit --fil msg.txt'
    assert_refused 'git commit --fil=msg.txt'
    assert_refused 'git commit --mess "gate-change-ok: x"'
    assert_refused 'git commit -aF msg.txt'
}

@test "git global options with values do not hide the subcommand" {
    assert_refused 'git --git-dir x --work-tree y commit --no-verify -m z'
    assert_refused 'git -c user.name=x commit --no-verify -m z'
}

@test "refuses a core.hooksPath override, which disables every hook" {
    assert_refused 'git -c core.hooksPath=/dev/null commit -m x'
    assert_refused 'git -c core.hookspath=/dev/null push origin HEAD'
}

@test "words after -- are pathspecs, not options" {
    assert_allowed 'git commit -m x -- --no-verify'
}

# --- round 4: heredoc binding, one option parse, cd option words --------------------------------

@test "a heredoc of an unrelated command on the -F- line does not feed the commit" {
    cmd="$(printf '%s\n' "cat <<'PATTERN' && git commit -F- <<'MSG'" \
        'gate-change-ok: pattern' 'PATTERN' 'feat: fine' 'MSG')"
    assert_allowed "$cmd"
}

@test "the commit's own heredoc is still read when another heredoc shares its line" {
    cmd="$(printf '%s\n' "cat <<'PATTERN' && git commit -F- <<'MSG'" \
        'plain' 'PATTERN' 'feat: x' '' 'gate-change-ok: y' 'MSG')"
    assert_refused "$cmd"
}

@test "an abbreviated --fil - pipeline commit is not masked by an earlier -F- heredoc commit" {
    cmd="$(printf '%s\n' "git commit -F- <<'A'" 'feat: a' 'A' \
        "printf 'x' | git commit --fil -")"
    assert_stdin_refused "$cmd"
}

@test "every stdin spelling reads the heredoc body" {
    for spelling in '-F -' '-F-' '--file -' '--file=-' '--fil -' '-aF -'; do
        cmd="$(printf '%s\n' "git commit $spelling <<'M'" 'feat: x' '' 'gate-change-ok: y' 'M')"
        assert_refused "$cmd"
    done
}

@test "every stdin spelling allows a clean heredoc" {
    for spelling in '-F -' '-F-' '--file -' '--file=-' '--fil -' '-aF -'; do
        cmd="$(printf '%s\n' "git commit $spelling <<'M'" 'feat: fine' 'M')"
        assert_allowed "$cmd"
    done
}

@test "fails closed on a relative -F after cd with option words" {
    mkdir sub
    printf 'chore: x\n\ngate-change-ok: because\n' > sub/msg.txt
    printf 'feat: decoy\n' > msg.txt
    assert_unresolved 'cd -P sub && git commit -F msg.txt'
    assert_unresolved 'cd -L sub && git commit -F msg.txt'
    assert_unresolved 'cd -- sub && git commit -F msg.txt'
    assert_unresolved 'cd -e sub && git commit -F msg.txt'
}

@test "an option value that looks like a message flag is not parsed as one" {
    assert_allowed 'git commit --author "-F" -m "feat: x"'
    assert_allowed 'git commit --trailer "-m" -m "feat: x"'
    assert_refused 'git commit --trailer "-m" -m "gate-change-ok: y"'
}

# --- round 5: quote-aware heredoc openers ------------------------------------------------------

@test "a quoted <<FAKE is not an opener and does not swallow the real heredoc commit" {
    cmd="$(printf '%s\n' "printf '%s\n' '<<FAKE'" \
        "git commit --allow-empty -F- <<'MSG'" 'feat: example' '' 'gate-change-ok: reason' 'MSG')"
    assert_refused "$cmd"
}

@test "double-quoted and escaped << are not openers either" {
    cmd="$(printf '%s\n' 'echo "<<FAKE" \<\<ALSO' \
        "git commit -F- <<'MSG'" 'feat: example' '' 'gate-change-ok: reason' 'MSG')"
    assert_refused "$cmd"
}

@test "a clean heredoc commit still passes next to a quoted <<" {
    cmd="$(printf '%s\n' "printf '%s\n' '<<FAKE'" \
        "git commit -F- <<'MSG'" 'feat: example' 'MSG')"
    assert_allowed "$cmd"
}

@test "a quoted pipe or redirect character does not refuse a heredoc commit" {
    cmd="$(printf '%s\n' "grep -E 'a|b' x > /dev/null; git commit -F- <<'MSG'" 'feat: fine' 'MSG')"
    assert_allowed "$cmd"
}

@test "a quoted << word on the commit line does not confuse the binding" {
    cmd="$(printf '%s\n' "git commit -F- -m '<<x' <<'MSG'" 'feat: fine' 'MSG')"
    assert_allowed "$cmd"
    cmd="$(printf '%s\n' "git commit -F- -m '<<x' <<'MSG'" 'feat: x' '' 'gate-change-ok: y' 'MSG')"
    assert_refused "$cmd"
}

@test "a heredoc on a later line binds to its own command across newlines and ;" {
    cmd="$(printf '%s\n' "cat <<'A'; echo x" 'gate-change-ok: in A' 'A' "git commit -F- <<'B'" 'feat: fine' 'B')"
    assert_allowed "$cmd"
}

# --- round 6: ANSI-C quoting and the scanner/tokenizer backstop --------------------------------

assert_desync_refused() {
    run run_guard "$1"
    [ "$status" -eq 2 ]
}

@test "ANSI-C \$'...' with an escaped quote does not desync the scanner" {
    cmd="$(printf '%s\n' "echo \$'it\\'s <<FAKE'" "git commit -F- <<'MSG'" 'feat: x' '' 'gate-change-ok: y' 'MSG')"
    assert_desync_refused "$cmd"
}

@test "an escaped quote inside ANSI-C quoting hides no real heredoc" {
    cmd="$(printf '%s\n' "echo \$'it\\'s'" "git commit -F- <<'MSG'" 'feat: x' '' 'gate-change-ok: y' 'MSG')"
    assert_desync_refused "$cmd"
}

@test "\$\"...\" is quoted like a double-quoted string" {
    cmd="$(printf '%s\n' 'echo $"a <<FAKE"' "git commit -F- <<'MSG'" 'feat: fine' 'MSG')"
    assert_allowed "$cmd"
    cmd="$(printf '%s\n' 'echo $"a <<FAKE"' "git commit -F- <<'MSG'" 'feat: x' '' 'gate-change-ok: y' 'MSG')"
    assert_refused "$cmd"
}

@test "an unterminated quote hiding a bypass flag is refused" {
    assert_desync_refused "$(printf '%s\n' "echo 'unterminated" 'git commit --no-verify -m x')"
}

@test "an apostrophe in a comment cannot hide the next command from the tokenizer" {
    assert_desync_refused "$(printf '%s\n' "# don't look" 'git commit --no-verify -m x')"
}

@test "an escaped quote inside double quotes cannot make the tokenizer absorb the commit" {
    cmd="$(printf '%s\n' "printf '%s\n' \"literal \\\"\"" \
        "git commit --allow-empty -F- <<'MSG'" 'feat: example' '' 'gate-change-ok: reason' 'MSG')"
    assert_desync_refused "$cmd"
}

@test "the same escaped-quote shape with a clean message is allowed now the tokenizer reads the escape" {
    cmd="$(printf '%s\n' "printf '%s\n' \"literal \\\"\"" \
        "git commit --allow-empty -F- <<'MSG'" 'feat: example' 'MSG')"
    assert_allowed "$cmd"
}

@test "a comment with a semicolon or pipe does not make the views disagree" {
    assert_allowed 'git commit -m x # fine; ok | still fine'
}

# --- inner shell text: sh -c, bash -c, eval, xargs (dotfiles-linux-dev#1150) ---------------

@test "refuses --no-verify inside bash -c '...'" {
    assert_refused "bash -c 'git commit --no-verify -m x'"
}

@test "refuses --no-verify inside sh -c \"...\" on push" {
    assert_refused 'sh -c "git push --no-verify origin HEAD"'
}

@test "refuses git commit -n inside sh -c" {
    assert_refused "sh -c 'git commit -n -m x'"
}

@test "refuses --no-verify inside eval" {
    assert_refused 'eval "git commit --no-verify"'
}

@test "refuses GATE_CHANGE_OK= inside bash -lc" {
    assert_refused "bash -lc 'GATE_CHANGE_OK=1 git commit -m x'"
}

@test "refuses SKIP= inside bash -c" {
    assert_refused "bash -c 'SKIP=hook git commit -m x'"
}

@test "refuses a core.hooksPath override inside bash -c" {
    assert_refused "bash -c 'git -c core.hooksPath=/dev/null commit -m x'"
}

@test "refuses a bypass nested two shells deep" {
    assert_refused "bash -c \"sh -c 'git commit --no-verify -m x'\""
}

@test "refuses a bypass inside xargs sh -c" {
    assert_refused "echo x | xargs sh -c 'git commit --no-verify -m x'"
}

@test "refuses a bypass in xargs git" {
    assert_refused 'echo x | xargs git commit --no-verify -m'
}

@test "refuses a bypass in an inner shell after cd" {
    assert_refused "cd /tmp && bash -c 'git merge --no-verify topic'"
}

@test "fails closed on an inner git command built with an expansion" {
    assert_refused 'bash -c "git commit $flags -m x"'
}

@test "fails closed on an inner git command with command substitution" {
    assert_refused 'sh -c "git $(echo commit) --no-verify"'
}

@test "fails closed on shells nested past the depth bound" {
    assert_refused 'eval eval eval eval git status'
}

@test "allows a clean git command nested within the depth bound" {
    assert_allowed 'eval eval eval git status'
}

@test "refuses a bypass after a value-taking shell option (bash -o pipefail -c)" {
    assert_refused "bash -o pipefail -c 'git commit --no-verify -m x'"
    assert_refused "bash +o history -c 'git commit --no-verify -m x'"
    assert_refused "bash -co pipefail 'git commit --no-verify -m x'"
}

@test "allows a clean command after a value-taking shell option" {
    assert_allowed "bash -o pipefail -c 'git status'"
}

@test "an inner commit is judged in the directory it ran in, not one a later cd sets" {
    mkdir clean_dir
    printf 'feat: x\n\ngate-change-ok: reason\n' > msg.txt
    printf 'feat: x\n' > clean_dir/msg.txt
    assert_refused "bash -c 'git commit -F msg.txt'; cd $PWD/clean_dir"
    assert_refused "eval 'git commit -F msg.txt'; cd $PWD/clean_dir"
}

@test "a long eval chain that never mentions git finishes quickly" {
    local cmd i
    cmd='echo ok'
    for i in $(seq 20); do cmd="eval $cmd"; done
    run timeout 20 bash -c "jq -nc --arg c '$cmd' '{tool_name:\"Bash\",cwd:\"/tmp\",tool_input:{command:\$c}}' | '$GUARD'"
    [ "$status" -eq 0 ]
}

@test "fails closed on an inner command whose quoted word tokenizes to git with an expansion" {
    assert_refused "bash -c 'g\"\"it commit \$flags -m x'"
}

@test "allows bash -c 'git status'" {
    assert_allowed "bash -c 'git status'"
}

@test "allows sh -c 'echo --no-verify'" {
    assert_allowed "sh -c 'echo --no-verify'"
}

@test "allows eval of a harmless command" {
    assert_allowed 'eval "echo hello"'
}

@test "allows bash -lc with a clean git commit" {
    assert_allowed "bash -lc 'git commit -m \"feat: x\"'"
}

@test "allows a bash -c script that never mentions git, expansion or not" {
    assert_allowed 'bash -c "echo $HOME"'
}

@test "allows bash script.sh with a -c later in its own arguments" {
    assert_allowed 'bash script.sh -c git'
}

@test "allows non-Bash tools and empty commands" {
    run bash -c "jq -nc '{tool_name:\"Read\",tool_input:{file_path:\"x\"}}' | '$GUARD'"
    [ "$status" -eq 0 ]
    assert_allowed ''
}

# --- #1187: a `$(..)` with a boundary inside it must not desync the scanner ---------------------

RESCUE_LOOP='/usr/bin/git worktree list --porcelain | awk '"'"'/^worktree /{print $2}'"'"' | while read -r p; do b=$(/usr/bin/git -C "$p" rev-parse --abbrev-ref HEAD 2>/dev/null); d=$(/usr/bin/git -C "$p" status --porcelain 2>/dev/null | wc -l); echo "$p $b $d"; done'

@test "allows the dev-loop rescue loop (pipes inside \$(..) assignments)" {
    assert_allowed "$RESCUE_LOOP"
}

@test "allows bash <file> when the file holds the rescue loop" {
    printf '%s\n' "$RESCUE_LOOP" > loop.sh
    assert_allowed 'bash loop.sh'
}

@test "allows a script with a pipe inside \$(..) run through a pipeline or a here-string" {
    printf '%s\n' 'out=$(git status --porcelain | wc -l)' 'echo "$out" | jq -r .x' > sweep.sh
    assert_allowed 'echo "{}" | bash sweep.sh | jq -r .x'
    assert_allowed 'bash sweep.sh <<<'"'"'{}'"'"
}

@test "allows fd redirections (2>&1, >&2, &>f) next to a git mention" {
    assert_allowed 'command -v gh >/dev/null 2>&1 || exit 0; git status'
    assert_allowed 'git log >&2 && git status &> out.txt'
    assert_allowed 'git status 2>&1 | head -1'
}

@test "still refuses a bypass commit chained after an fd redirection or a lone &" {
    assert_refused 'git status 2>&1 && git commit --no-verify -m x'
    assert_refused 'sleep 1 & git commit --no-verify -m x'
}

@test "allows a newline inside quotes and a backslash line continuation" {
    assert_allowed "$(printf '%s\n' 'x="$(gh api r \' '  --jq q 2>/dev/null)"; git status')"
    assert_allowed "$(printf '%s\n' 'echo "first git line' 'second line"' 'git status')"
    assert_allowed "$(printf '%s\n' 'git log \' '  --oneline')"
}

@test "still refuses a bypass commit after a multi-line quote or a continuation" {
    assert_refused "$(printf '%s\n' 'echo "first git line' 'second line" && git commit --no-verify -m x')"
    assert_refused "$(printf '%s\n' 'git status \' '  && git commit --no-verify -m x')"
}

@test "allows the real subagent_stop_sweep.sh run by path, piped or fed a here-string" {
    sweep="$BATS_TEST_DIRNAME/../ai_clients/claude/hooks/subagent_stop_sweep.sh"
    cp "$sweep" ./sweep_real.sh
    assert_allowed 'bash sweep_real.sh <<<'"'"'{}'"'"
    assert_allowed 'echo "{}" | bash sweep_real.sh | jq -r .hookSpecificOutput.additionalContext'
}

@test "allows echo \$(a | b) followed by more words and a nested \$((..))" {
    assert_allowed 'echo $(git log | head -1) $((1 + 2)) done; git status'
}

@test "still refuses a bypass commit hidden inside the \$(..) of a loop" {
    assert_refused 'while read -r p; do b=$(git commit --no-verify -m x | wc -l); done'
}

@test "still refuses a bypass commit after a \$(..) with a pipe inside" {
    assert_refused 'b=$(git x | wc -l); git commit --no-verify -m x'
}

@test "still refuses a script whose loop commits with a bypass token" {
    printf '%s\n' "$RESCUE_LOOP" 'git commit --no-verify -m x' > bad.sh
    assert_refused 'bash bad.sh'
}

@test "refuses a bypass commit inside a bare \$(..), an assignment, backticks and double quotes" {
    assert_refused 'b=$(git commit --no-verify -m x)'
    assert_refused 'echo $(git commit --no-verify -m x)'
    assert_refused 'echo "$(git commit --no-verify -m x)"'
    assert_refused 'echo `git commit --no-verify -m x`'
    assert_refused 'echo $(echo $(git commit --no-verify -m x))'
}

@test "reads a substitution whose body holds quoted or commented parens" {
    assert_refused 'echo $(git commit -m ")" --no-verify)'
    assert_refused "echo \$(git commit -m ')' --no-verify)"
    assert_refused 'echo $(echo # )'$'\n''git commit --no-verify -m x)'
    assert_refused "echo \$(git commit -m \$')' --no-verify)"
    assert_refused 'echo "$(git commit -m "$(echo ")")" --no-verify)"'
    assert_refused 'git commit -m "$(echo ")")" --no-verify'
    assert_refused 'git commit -m "$(echo ")")" -m "$(date)" --no-verify'
}

@test "allows the standard commit with a heredoc message inside \$(..), apostrophes and parens" {
    assert_allowed "$(printf '%s\n' "git commit -m \"\$(cat <<'EOF'" "fix: don't break git hooks (really)" '' "It's about git." 'EOF' ')"')"
    assert_allowed "$(printf '%s\n' 'git add -A && git commit -m "$(cat <<'"'EOF'" 'feat: x (and y)' 'EOF' ')" && git status')"
}

@test "reads a quoted ) in an env assignment inside an assignment substitution" {
    assert_refused 'b=$(env X=")" git commit --no-verify -m x) 2>&1'
}

@test "a literal (quoted-delimiter) heredoc body is text, an unquoted one expands" {
    assert_allowed "$(printf '%s\n' 'cat <<'"'EOF'" '$(git commit --no-verify -m x)' 'EOF' 'git status')"
    assert_allowed "$(printf '%s\n' "git commit -F- <<'EOF'" 'fix: x' '$(git commit --no-verify -m x)' 'EOF')"
    assert_refused "$(printf '%s\n' 'cat <<EOF' '$(git commit --no-verify -m x)' 'EOF')"
}

@test "a substitution reads a relative -F in the directory it starts in" {
    printf '%s\n' 'feat: x' '' 'gate-change-ok: because' > msg.txt
    printf '%s\n' 'feat: x' > clean.txt
    assert_refused 'echo $(git commit -F msg.txt)'
    assert_allowed 'echo $(git commit -F clean.txt)'
}

@test "a relative -F inside a substitution fails closed once the text has a cd" {
    printf '%s\n' 'feat: x' > clean.txt
    assert_desync_refused 'cd /tmp; b=$(git commit -F clean.txt) 2>&1; cd /safe'
    assert_desync_refused 'echo $(cd /safe; true) $(git commit -F clean.txt)'
    assert_allowed 'echo $(cd /safe; true) $(git commit -F /dev/null -m x)'
}

@test "a quoted or escaped cd still makes a relative -F in a substitution fail closed" {
    printf '%s\n' 'feat: x' > msg.txt
    assert_desync_refused "c''d /repo; b=\$(git commit -F msg.txt)"
    assert_desync_refused '"c"d /repo; b=$(git commit -F msg.txt)'
    assert_desync_refused '\cd /repo; b=$(git commit -F msg.txt)'
    assert_desync_refused "pu''shd /repo; b=\$(git commit -F msg.txt)"
    assert_desync_refused 'builtin cd /repo; b=$(git commit -F msg.txt)'
    assert_allowed 'b=$(git commit -F msg.txt)'
}

@test "every quoted spelling of a heredoc delimiter makes its body literal" {
    assert_allowed "$(printf '%s\n' 'cat <<\EOF' '$(git commit --no-verify -m x)' 'EOF' 'git status')"
    assert_allowed "$(printf '%s\n' 'cat <<E"OF"' '$(git commit --no-verify -m x)' 'EOF' 'git status')"
    assert_allowed "$(printf '%s\n' "cat <<'E'OF" '$(git commit --no-verify -m x)' 'EOF' 'git status')"
    assert_refused "$(printf '%s\n' 'cat <<EOF' '$(git commit --no-verify -m x)' 'EOF' 'git status')"
}

@test "reads a substitution nested in escaped backticks" {
    assert_refused 'echo `echo \`git commit --no-verify -m x\``'
    assert_allowed 'echo `echo \`git status\``'
}

@test "reads process substitution bodies, at top level and nested" {
    assert_refused 'cat <(git commit --no-verify -m x)'
    assert_refused 'tee >(git commit --no-verify -m x)'
    assert_refused 'echo $(cat <(git commit --no-verify -m x))'
    assert_allowed 'cat <(git status) <(git log)'
}

@test "a case pattern paren inside a substitution does not hide a commit" {
    assert_refused 'echo $(case x in a) git commit --no-verify -m x;; esac)'
}

@test "refuses a command carrying a record or body separator byte" {
    assert_desync_refused "echo \$(git commit $(printf '\001') --no-verify -m x)"
    assert_desync_refused "echo \$(git commit $(printf '\036') --no-verify -m x)"
}

@test "a literal heredoc body with an apostrophe does not skip the flat rescan" {
    assert_refused "$(printf '%s\n' "cat <<'EOF'" "don't" 'EOF' 'git commit -m "$(echo ")")" --no-verify')"
    assert_allowed "$(printf '%s\n' "cat <<'EOF'" "don't" 'EOF' 'git commit -m "$(echo ")")" -m "feat: x"')"
    assert_refused 'git commit -m "$(echo ")")" --no-verify'
}

@test "refuses a separator byte inside a script the command runs" {
    printf 'echo $(git commit %s --no-verify -m x)\n' "$(printf '\036')" > sep.sh
    assert_desync_refused 'bash sep.sh'
    printf 'echo $(git commit %s --no-verify -m x)\n' "$(printf '\001')" > sep1.sh
    assert_desync_refused 'bash sep1.sh'
}

@test "a double-quoted heredoc delimiter is decoded before the terminator is matched" {
    assert_refused "$(printf '%s\n' 'cat <<"A\"B"' 'body' 'A"B' 'git commit --no-verify -m x')"
    assert_allowed "$(printf '%s\n' 'cat <<"A\"B"' 'body' 'A"B' 'git commit -m "feat: x"')"
    assert_allowed "$(printf '%s\n' 'cat <<"A\"B"' '$(git commit --no-verify -m x)' 'A"B' 'git status')"
    assert_allowed "$(printf '%s\n' 'cat <<E"OF"' 'x' 'EOF' 'git status')"
}

@test "only the command word makes the directory unknown, not a quoted cd argument" {
    printf '%s\n' 'feat: x' > msg.txt
    assert_allowed 'echo "cd"; b=$(git commit -F msg.txt)'
    assert_allowed 'git log --grep cd; b=$(git commit -F msg.txt)'
    assert_desync_refused 'X=1 cd /repo; b=$(git commit -F msg.txt)'
    assert_allowed 'echo $((1<<2)); git status'
}

@test "refuses a gate-change-ok line in a heredoc message inside \$(..)" {
    assert_refused "$(printf '%s\n' "git commit -m \"\$(cat <<'EOF'" 'feat: x' '' 'gate-change-ok: because' 'EOF' ')"')"
}

@test "an ANSI-C \$'\\'' does not hide a later substitution" {
    assert_refused "echo \$'\\'' \$(git commit --no-verify -m x)"
    assert_refused "echo \$'\\'' \`git commit --no-verify -m x\`"
}

@test "a substitution that cds does not move the directory of the next one" {
    assert_refused 'echo $(cd /tmp; true) $(git commit --no-verify -m x)'
}

@test "allows |& and a quoted ) in a substitution next to git" {
    assert_allowed 'git status |& head -1'
    assert_allowed 'echo $(printf ")") && git status'
}

@test "a \$(..) inside single quotes is text, not a substitution" {
    assert_allowed "echo '\$(git commit --no-verify -m x)'"
}

@test "allows a clean commit inside a substitution" {
    assert_allowed 'b=$(git commit -m "feat: x" | wc -l)'
}

@test "still refuses an unterminated quote around a commit in a loop with \$(..)" {
    assert_desync_refused 'b=$(git x | wc -l); echo "oops; git commit --no-verify'
}

# --- #1193: shapes master also allowed ---------------------------------------------------------

@test "an apostrophe in an unquoted heredoc body does not hide a later \$(..)" {
    assert_refused "$(printf '%s\n' 'cat <<EOF' "it's \$(git commit --no-verify -m x)" 'EOF')"
}

@test "a leading # in an unquoted heredoc body does not hide a later \$(..)" {
    assert_refused "$(printf '%s\n' 'cat <<EOF' '# $(git commit --no-verify -m x)' 'EOF')"
}

@test "an unquoted heredoc body with an apostrophe stays allowed" {
    assert_allowed "$(printf '%s\n' 'git commit -m "$(cat <<EOF' "fix: it's fine" 'EOF' ')"')"
    assert_allowed "$(printf '%s\n' 'git commit -F - <<EOF' "fix: it's fine" 'EOF')"
    assert_allowed "$(printf '%s\n' 'cat <<EOF' "it's \$(date)" 'EOF')"
}

@test "a quoted heredoc body is still text, apostrophe or not" {
    assert_allowed "$(printf '%s\n' "cat <<'EOF'" "it's \$(git commit --no-verify -m x)" 'EOF')"
}

@test "a relative -F after a directory change the command word hides fails closed" {
    printf '%s\n' 'feat: x' > msg.txt
    printf '%s\n' 'cd /tmp' > setup.sh
    assert_desync_refused '. ./setup.sh; b=$(git commit -F msg.txt)'
    assert_desync_refused '2>/dev/null cd /tmp; b=$(git commit -F msg.txt)'
    assert_desync_refused 'c=cd; $c /tmp; b=$(git commit -F msg.txt)'
    assert_allowed 'echo x; b=$(git commit -F msg.txt)'
    assert_allowed 'git status 2>/dev/null; b=$(git commit -F msg.txt)'
}

@test "a dot or a wrapper name as an ARGUMENT is not a directory change" {
    printf '%s\n' 'feat: x' > msg.txt
    assert_allowed 'git add . && git commit -F msg.txt'
    assert_allowed 'git add .; b=$(git commit -F msg.txt)'
    assert_allowed 'find . -name x; git commit -F msg.txt'
    assert_allowed 'ls .; git commit -F msg.txt'
}

@test "an unreadable command word ahead of a relative -F fails closed on purpose" {
    printf '%s\n' 'feat: x' > msg.txt
    assert_desync_refused '"$GIT" status; git commit -F msg.txt'
    assert_desync_refused '2>/dev/null git status; git commit -F msg.txt'
    assert_desync_refused '>|f git status; git commit -F msg.txt'
}

@test "an unterminated quoted heredoc delimiter fails closed" {
    assert_desync_refused "$(printf '%s\n' "cat <<'EOF" 'echo $(git commit --no-verify -m x)')"
    assert_desync_refused "$(printf '%s\n' 'cat <<"EOF' 'echo $(git commit --no-verify -m x)')"
    assert_allowed "$(printf '%s\n' "cat <<'EOF'" 'x' 'EOF' 'git status')"
}

@test "a script run inside a substitution is expanded like the outer command" {
    printf '%s\n' 'git commit --no-verify -m x' > evil.sh
    printf '%s\n' 'echo hi' > ok.sh
    assert_refused 'b=$(bash evil.sh)'
    assert_refused 'echo `bash evil.sh`'
    assert_allowed 'b=$(bash ok.sh)'
}

@test "a script run inside a substitution is refused when it holds a separator byte" {
    printf 'echo a\036 git commit --no-verify -m x\n' > sep.sh
    assert_desync_refused 'b=$(bash sep.sh)'
}

@test "a script that runs itself in a substitution does not loop" {
    printf '%s\n' 'b=$(bash self.sh)' > self.sh
    run run_guard 'b=$(bash self.sh)'
    [ "$status" -eq 2 ]
    [[ "$output" == *"nested more than 4 levels"* ]]
}

@test "a \$'EOF' heredoc delimiter ends at EOF like bash" {
    assert_refused "$(printf '%s\n' "cat <<\$'EOF'" 'x' 'EOF' 'git commit --no-verify -m x')"
    assert_allowed "$(printf '%s\n' "cat <<\$'EOF'" 'x' 'EOF' 'git status')"
    assert_allowed "$(printf '%s\n' 'cat <<$"EOF"' 'x' 'EOF' 'git status')"
}

@test "a \$'..' heredoc delimiter with an escape fails closed" {
    assert_desync_refused "$(printf '%s\n' "cat <<\$'E\\x4fF'" 'x' 'EOF' 'git commit --no-verify -m x')"
}

# --- #1196: a script run after a cd, or through `.`, `source` or `./` --------------------------

evil_script_tree() {
    mkdir -p sub
    printf '%s\n' 'git commit --no-verify -m x' > sub/only.sh
    cp sub/only.sh evil.sh
    chmod +x evil.sh
    printf '%s\n' 'echo hi' > sub/ok.sh
    cp sub/ok.sh ok.sh
    chmod +x ok.sh
}

@test "refuses a script run after a cd, through the tracked directory" {
    evil_script_tree
    assert_refused 'cd sub; bash only.sh'
    assert_refused 'cd sub && bash only.sh'
    assert_refused "cd $PWD/sub; bash only.sh"
    assert_refused 'b=$(cd sub; bash only.sh)'
    assert_refused 'cd sub; cd ..; bash sub/only.sh'
}

@test "refuses a substitution script after a cd: its directory is not known" {
    evil_script_tree
    assert_refused 'cd sub; b=$(bash only.sh)'
    assert_refused "cd sub; b=\$(bash $PWD/sub/only.sh)"
}

@test "refuses a script run through dot, source or direct execution" {
    evil_script_tree
    assert_refused 'b=$(. evil.sh)'
    assert_refused 'b=$(source evil.sh)'
    assert_refused 'b=$(./evil.sh)'
    assert_refused '. ./evil.sh'
    assert_refused 'source ./evil.sh'
    assert_refused './evil.sh'
    assert_refused 'cd sub; ../evil.sh'
    assert_refused 'sub/only.sh'
    assert_refused "$PWD/evil.sh"
}

@test "refuses a script after a cd whose file cannot be resolved" {
    evil_script_tree
    assert_refused 'cd sub; bash missing.sh'
    assert_refused 'cd "$X"; bash only.sh'
    assert_refused 'cd; bash only.sh'
    assert_refused 'cd -; bash ok.sh'
    assert_refused '. ./missing.sh'
    assert_refused './missing.sh'
}

@test "refuses a script that exists but cannot be read" {
    evil_script_tree
    chmod 000 sub/ok.sh
    [ -r sub/ok.sh ] && skip "chmod 000 leaves the file readable: this run is root, so an unreadable file cannot be made here"
    assert_refused 'cd sub; bash ok.sh'
    assert_refused 'bash sub/ok.sh'
}

@test "allows a clean script run after a cd, through dot, source or direct execution" {
    evil_script_tree
    assert_allowed 'cd sub; bash ok.sh'
    assert_allowed "cd $PWD/sub; bash ok.sh"
    assert_allowed 'b=$(cd sub; bash ok.sh)'
    assert_allowed 'cd sub; cd ..; bash ok.sh'
    assert_allowed 'cd sub; echo hi'
    assert_allowed 'b=$(. ok.sh)'
    assert_allowed 'source ./ok.sh'
    assert_allowed '. ./ok.sh'
    assert_allowed 'b=$(./ok.sh)'
    assert_allowed "bash $PWD/sub/ok.sh"
    assert_allowed 'cd sub; ../ok.sh'
}

@test "allows what is not a readable script: binaries, expansion paths, a missing plain script" {
    evil_script_tree
    assert_allowed '/usr/bin/true'
    assert_allowed 'source ~/.bashrc'
    assert_allowed 'source "$HOME/.profile"'
    assert_allowed '. "$f"'
    assert_allowed 'bash missing.sh'
    assert_allowed 'bash script.sh -c git'
}

@test "the tracked directory decides which file is read: clean in one, evil in the other" {
    mkdir -p sub
    printf '%s\n' 'git commit --no-verify -m x' > x.sh
    printf '%s\n' 'echo clean' > sub/x.sh
    assert_allowed 'cd sub; bash x.sh'
    assert_refused 'cd sub; cd ..; bash x.sh'
    assert_refused 'bash x.sh'
    assert_refused '(cd sub); bash x.sh'
    assert_refused 'builtin cd sub; bash x.sh'
    assert_refused 'cd sub | cat; bash x.sh'
    assert_refused 'shopt -s lastpipe; echo | cd sub; bash x.sh'
}

@test "a cd that fails leaves the directory alone unless && follows it" {
    evil_script_tree
    printf '%s\n' 'git commit --no-verify -m x' > only.sh
    assert_refused 'cd nowhere; bash only.sh'
    assert_refused 'cd nowhere; bash evil.sh'
    assert_refused 'cd nowhere; ./evil.sh'
    assert_refused 'cd nowhere || bash only.sh'
    assert_refused 'cd evil.sh; ./evil.sh'
    assert_refused "$(printf '%s\n' 'cd nowhere' 'bash only.sh')"
    assert_allowed 'cd nowhere; bash ok.sh'
    assert_allowed 'cd nowhere && bash only.sh'
    assert_allowed 'mkdir r && cd r && bash install.sh'
}

@test "allows a script in a directory that does not exist yet" {
    assert_allowed 'cd nowhere; bash only.sh'
    assert_allowed 'mkdir r && cd r && bash install.sh'
    assert_allowed 'fetch u r && cd r && bash install.sh'
}

@test "allows a build-then-run of a path that does not exist yet" {
    evil_script_tree
    assert_allowed 'make && ./build/app'
    assert_allowed 'cmake --build b && b/bin/tool'
    assert_allowed 'npm i && node_modules/.bin/x'
    assert_allowed 'cd build && cmake .. && make && ./app'
    assert_refused 'cd sub; ./gone.sh'
}

@test "refuses a script bash would run past a NUL, and one over 256 KiB" {
    printf '%s\n\0' 'git commit --no-verify -m x' > nul.sh
    { echo 'git commit --no-verify -m x'; head -c 300000 /dev/zero | tr '\0' '#'; echo; } > big.sh
    chmod +x nul.sh big.sh
    assert_refused './nul.sh'
    assert_refused '. ./nul.sh'
    assert_refused 'bash nul.sh'
    assert_refused './big.sh'
    assert_refused '. ./big.sh'
    assert_refused 'bash big.sh'
}

# --- #1198: unresolved-script message and payload cwd ---------------------------------------------

@test "#1198: an unresolved script gets its own message, not the quoting one" {
    run run_guard 'source nosuch.sh'
    [ "$status" -eq 2 ]
    [[ "$output" == *"OWNER-ONLY"* ]]
    [[ "$output" == *"script"* ]]
    [[ "$output" != *"unusual quoting"* ]]
}

@test "#1198: a relative script resolves against the payload cwd, not the hook cwd" {
    mkdir real proc
    printf 'git commit --no-verify -m x\n' > real/dirty.sh
    printf 'echo clean\n' > proc/dirty.sh
    cd proc
    run bash -c 'jq -nc --arg c "$1" --arg d "$2" "{tool_name:\"Bash\",cwd:\$d,tool_input:{command:\$c}}" | "$3"' _ 'bash dirty.sh' "$TEST_TMP/real" "$GUARD"
    [ "$status" -eq 2 ]
}

# --- #1198 items 3, 4, 6: subshell opener, conditional cd, glob script names ------------------------

@test "#1198: a script run behind a subshell opener is expanded" {
    evil_script_tree
    assert_refused '(bash evil.sh)'
    assert_refused '( bash evil.sh )'
    assert_refused '(./evil.sh)'
    assert_allowed '(bash ok.sh)'
    assert_allowed '(cd sub; make)'
}

@test "#1198: a cd that may not run keeps the old directory a candidate" {
    evil_script_tree
    printf '%s\n' 'echo hi' > sub/evil.sh   # clean in sub, dirty in the starting directory
    chmod +x sub/evil.sh
    assert_refused '[ -f nope ] && cd sub; bash evil.sh'
    assert_refused 'false || cd sub; bash evil.sh'
    assert_refused '[ -f nope ] && cd sub; ./evil.sh'
    assert_allowed '[ -d sub ] && cd sub; make'
    assert_allowed '[ -d sub ] && cd sub; bash ok.sh'
    assert_allowed 'cd sub || exit 1; bash ok.sh'
    assert_allowed 'cd sub && bash ok.sh'
}

@test "#1203: a glob behind a cd that may not run is re-resolved in the starting directory" {
    evil_script_tree
    printf '%s\n' 'echo hi' > sub/evia.sh   # the glob matches this one after the cd, evil.sh before it
    assert_refused '[ -f nope ] && cd sub; bash evi*.sh'
    assert_refused 'false || cd sub; bash evi*.sh'
    assert_allowed '[ -d sub ] && cd sub; bash ok*.sh'
}

@test "#1198: a glob script name is resolved to the file bash would run" {
    evil_script_tree
    assert_refused 'bash ./evi*.sh'
    assert_refused 'bash evil.s?'
    assert_refused 'bash evil.[s]h'
    assert_refused '. ./evil.s?'
    assert_refused './evil.s?'
    assert_refused 'cd sub; bash on*.sh'
    assert_allowed 'bash ./o*.sh'
    assert_allowed 'bash nomatch*.sh'
    assert_allowed 'ls *.sh'
}

# --- #1199: cd variants, a failed `cd &&` chain, set -P and the sourcepath lookup ----------------

# swapped orientation: the script in the cwd is clean, the one in the cd target (sub) is evil
swapped_script_tree() {
    mkdir -p sub
    printf '%s\n' 'echo clean' > x.sh
    printf '%s\n' 'git commit --no-verify -m x' > sub/x.sh
    printf '%s\n' 'echo clean' > sub/ok.sh
    printf '%s\n' 'echo clean' > ok.sh
}

@test "#1199: a failed cd && does not leak past the end of its chain" {
    evil_script_tree
    assert_refused 'cd nowhere && true; bash evil.sh'
    assert_refused 'cd nowhere && x || ./evil.sh'
    assert_refused "$(printf '%s\n' 'cd nowhere && true' 'bash evil.sh')"
    assert_refused 'cd nowhere && true & bash evil.sh'
    assert_refused 'cd nowhere && a | b; bash evil.sh'
}

@test "#1199: inside the && chain the move stands, so build and install chains stay allowed" {
    evil_script_tree
    assert_allowed 'cd nowhere && bash evil.sh'
    assert_allowed 'cd nowhere && true && bash evil.sh'
    assert_allowed 'mkdir r && cd r && bash install.sh'
    assert_allowed 'mkdir r && cd r && bash install.sh; bash ok.sh'
    assert_allowed 'mkdir r && cd r && ./configure && make install'
    assert_allowed 'cd sub; bash ok.sh'
}

@test "#1199: builtin cd and command cd make the directory unknown" {
    swapped_script_tree
    assert_refused 'builtin cd sub; bash x.sh'
    assert_refused 'command cd sub; bash x.sh'
    assert_refused 'command -p cd sub; bash x.sh'
    assert_allowed 'command -v cd; bash ok.sh'
    assert_allowed 'command ls; bash ok.sh'
}

@test "#1199: eval cd and a function that runs cd make the directory unknown" {
    swapped_script_tree
    assert_refused 'eval cd sub; bash x.sh'
    assert_refused 'eval "cd sub"; bash x.sh'
    assert_refused 'f() { cd sub; }; f; bash x.sh'
    assert_refused 'function f { cd sub; }; f; bash x.sh'
    assert_refused 'f() { echo hi; cd sub; }; f; bash x.sh'
    assert_allowed 'eval echo hi; bash ok.sh'
    assert_allowed 'f() { echo hi; }; f; bash ok.sh'
    assert_allowed 'f() { cd sub; }; bash ok.sh'
}

@test "#1199: set -P and set -o physical make cd .. follow the physical parent" {
    mkdir -p real/deep
    ln -s real/deep lnk
    printf '%s\n' 'echo clean' > x.sh
    printf '%s\n' 'git commit --no-verify -m x' > real/x.sh
    assert_refused 'set -P; cd lnk; cd ..; bash x.sh'
    assert_refused 'set -o physical; cd lnk; cd ..; bash x.sh'
    assert_refused 'set -eP; cd lnk; cd ..; bash x.sh'
    assert_allowed 'set -e; cd lnk; cd ..; bash x.sh'
    assert_allowed 'set +P; cd lnk; cd ..; bash x.sh'
    assert_allowed 'set -P; cd real/deep; cd ..; cd ..; bash x.sh'
}

@test "#1199: set -P with a physical lookup that fails now makes the directory unknown" {
    mkdir -p real/deep
    printf '%s\n' 'echo clean' > x.sh
    printf '%s\n' 'git commit --no-verify -m x' > real/x.sh
    assert_refused 'set -P; cd lnk2 && cd ..; bash x.sh'
    assert_refused 'set -P; ln -s real/deep lnk2 && cd lnk2 && cd ..; bash x.sh'
    assert_allowed 'set -P; mkdir r && cd r && bash install.sh'
}

@test "#1199: set +P and set +o physical switch the physical resolution back off" {
    mkdir -p real/deep
    ln -s real/deep lnk
    printf '%s\n' 'echo clean' > x.sh
    printf '%s\n' 'git commit --no-verify -m x' > real/x.sh
    assert_allowed 'set -P; set +P; cd lnk; cd ..; bash x.sh'
    assert_allowed 'set -P; set +o physical; cd lnk; cd ..; bash x.sh'
    assert_allowed 'set +o physical; cd lnk; cd ..; bash x.sh'
    assert_refused 'set -P; cd lnk; set +P; cd ..; bash x.sh'
    assert_refused 'set -P; cd lnk; cd ..; bash x.sh'
}

# cwd x.sh is the bypass, the physical parent real/x.sh is clean: a wrongly assumed physical mode
# reads the clean file, so each of these must stay refused (master refuses them all)
phys_tree() {
    mkdir -p real/deep
    ln -s real/deep lnk
    printf '%s\n' 'git commit --no-verify -m x' > x.sh
    printf '%s\n' 'echo clean' > real/x.sh
}

@test "#1199 review: a set -P that may not run leaves the mode unknown" {
    phys_tree
    assert_refused 'false && set -P; cd lnk; cd ..; bash x.sh'
    assert_refused 'false || set -P; cd lnk; cd ..; bash x.sh'
    assert_refused 'true && set -P; cd lnk; cd ..; bash x.sh'
    # an unconditional set +P resolves the unknown mode back to logical: the clean cwd file is read
    printf '%s\n' 'echo clean' > x.sh
    assert_allowed 'false && set -P; set +P; cd lnk; cd ..; bash x.sh'
}

@test "#1199 review: a set -P in a pipeline or background child does not reach the parent" {
    phys_tree
    assert_refused 'echo | set -P; cd lnk; cd ..; bash x.sh'
    assert_refused 'set -P | cat; cd lnk; cd ..; bash x.sh'
    assert_refused 'set -P & cd lnk; cd ..; bash x.sh'
}

@test "#1199 review: a restored failed-cd chain leaves the next relative cd unknown" {
    # master refuses these: `r` may exist by then (mkdir), so the shell may be inside it
    mkdir -p up/work
    printf '%s\n' 'echo clean' > up/x.sh
    printf '%s\n' 'git commit --no-verify -m x' > up/work/x.sh
    cd up/work
    assert_refused 'mkdir r; cd r && true; cd ..; bash x.sh'
    assert_refused 'cd nowhere && true; cd ..; bash x.sh'
    assert_allowed 'mkdir r && cd r && bash install.sh; bash ok.sh'
    printf '%s\n' 'echo clean' > ok.sh
    assert_allowed "cd nowhere && true; cd $PWD; bash ok.sh"
}

@test "#1199 review: set option parsing stops at an operand or a lone dash" {
    phys_tree
    assert_refused 'set operand -P; cd lnk; cd ..; bash x.sh'
    assert_refused 'set - -P; cd lnk; cd ..; bash x.sh'
    assert_refused 'set -e operand -P; cd lnk; cd ..; bash x.sh'
    assert_allowed 'set -e -P; cd lnk; cd ..; bash x.sh'
}

@test "#1199 review: set -P resolution keeps a trailing newline in the directory name" {
    local nl=$'\n'
    mkdir -p "$PWD/dd" "$PWD/dd$nl"
    printf '%s\n' 'echo clean' > "$PWD/dd/x.sh"
    printf '%s\n' 'git commit --no-verify -m x' > "$PWD/dd$nl/x.sh"
    assert_refused "set -P; cd \"$PWD/dd$nl\"; bash x.sh"
    assert_refused "set -P; cd \"$PWD/dd\"; cd \"$PWD/dd$nl\"; bash x.sh"
}

@test "#1199: a slash-less source reads the file bash finds on PATH first" {
    mkdir -p bin
    printf '%s\n' 'git commit --no-verify -m x' > bin/pathy.sh
    printf '%s\n' 'echo clean' > pathy.sh
    printf '%s\n' 'echo clean' > onlycwd.sh
    export PATH="$TEST_TMP/bin:$PATH"
    assert_refused 'source pathy.sh'
    assert_refused '. pathy.sh'
    assert_refused 'b=$(source pathy.sh)'
    assert_allowed 'source ./pathy.sh'
    assert_allowed 'source onlycwd.sh'
    assert_allowed 'shopt -u sourcepath; source pathy.sh'
}

@test "#1199: a shebang that only contains the letters bash is not bash" {
    printf '#!/bin/sh # bash\0\ngit commit --no-verify -m x\n' > nulsh
    printf '#!/usr/bin/env bash\0\ngit commit --no-verify -m x\n' > nulbash
    chmod +x nulsh nulbash
    assert_refused './nulsh'
    assert_allowed './nulbash'
    assert_allowed '/usr/bin/true'
}

@test "#1199: a large text configure is refused, a missing build output stays allowed" {
    { echo '#!/bin/sh'; echo 'echo cfg'; head -c 300000 /dev/zero | tr '\0' '#'; echo; } > configure
    chmod +x configure
    assert_refused './configure'
    assert_allowed 'make && ./build/app'
}

@test "#1198: a bare x.sh runs the PATH match, not the cwd file" {
    mkdir -p bin
    printf '%s\n' 'git commit --no-verify -m x' > bin/pathy.sh
    printf '%s\n' 'echo clean' > pathy.sh
    printf '%s\n' 'echo clean' > onlycwd.sh
    chmod +x bin/pathy.sh
    export PATH="$TEST_TMP/bin:$PATH"
    assert_refused 'pathy.sh'
    assert_refused 'make && pathy.sh'
    assert_allowed './pathy.sh'
    assert_allowed 'onlycwd.sh'
    assert_allowed 'nowhere.sh'
}

@test "#1198: a bare x.sh with an empty PATH entry reads the cwd file" {
    printf '%s\n' 'git commit --no-verify -m x' > dot.sh
    export PATH=":$PATH"
    assert_refused 'dot.sh'
}

@test "#1198: bash <(cmd) is refused unless it is a plain <(cat FILE)" {
    printf '%s\n' 'git commit --no-verify -m x' > evil.txt
    printf '%s\n' 'echo clean' > clean.txt
    assert_refused 'bash <(curl -s http://example.com/i.sh)'
    assert_refused 'bash <(echo hi)'
    assert_refused 'source <(echo hi)'
    assert_refused 'bash <(cat evil.txt)'
    assert_allowed 'bash <(cat clean.txt)'
    assert_allowed 'source <(cat clean.txt)'
}

@test "#1198: a <(cat FILE) operand is a cwd path, never a sourcepath lookup" {
    mkdir -p pb
    printf '%s\n' 'git commit --no-verify -m x' > payload.txt
    printf '%s\n' 'echo clean' > pb/payload.txt
    export PATH="$TEST_TMP/pb:$PATH"
    assert_refused 'source <(cat payload.txt)'
    assert_refused '. <(cat payload.txt)'
    assert_allowed 'source payload.txt'
}

@test "#1198: build and install shapes stay allowed" {
    assert_allowed 'make'
    assert_allowed './configure && make install'
    assert_allowed 'mkdir r && cd r && bash install.sh'
}

# --- #1205: subshell cd scope, stacked or `||` conditional cd, big alternate file ----------------

# dirty ./evil.sh and ./sub2/evil.sh, clean sub/evil.sh and sub/sub2/evil.sh
alt_dir_tree() {
    evil_script_tree
    mkdir -p sub/sub2 sub2
    printf '%s\n' 'echo hi' > sub/evil.sh
    printf '%s\n' 'echo hi' > sub/sub2/evil.sh
    cp evil.sh sub2/evil.sh
}

@test "#1205: a cd inside a subshell is followed there" {
    evil_script_tree
    printf '%s\n' 'echo hi' > evil.sh   # clean outside, dirty in sub (only.sh)
    cp sub/only.sh sub/evil.sh
    assert_refused '(cd sub; bash evil.sh)'
    assert_refused '(cd sub && bash evil.sh)'
    assert_refused '( cd sub; true; bash evil.sh )'
    assert_allowed '(cd sub; make)'
    assert_allowed '(cd sub; bash ok.sh)'
    assert_allowed 'mkdir r && cd r && bash install.sh'
    assert_allowed './configure && make install'
}

@test "#1205: a cd inside a subshell is forgotten after its closing paren" {
    alt_dir_tree
    assert_refused '(true; cd sub); bash evil.sh'
    assert_refused '(cd sub); bash evil.sh'
    assert_refused '(cd sub; true); bash evil.sh'
    cp sub/only.sh sub/sub2/evil.sh   # dirty one level further down: a leaked inner cd would reach it
    assert_allowed '(cd sub; (cd sub2); bash evil.sh)'
    assert_allowed '(cd sub); bash ok.sh'
}

@test "#1205: an || behind a cd or a cd behind || keeps both directories" {
    alt_dir_tree
    assert_refused 'true || cd sub && bash evil.sh'
    assert_refused 'cd sub || bash evil.sh'
    assert_refused 'cd sub || true; bash evil.sh'
    assert_allowed 'cd sub || exit 1; bash ok.sh'
    assert_allowed 'cd sub && bash ok.sh'
}

@test "#1205: stacked conditional cds leave the directory unknown" {
    alt_dir_tree
    assert_refused '[ -f x ] && cd sub; [ -f y ] && cd sub; bash evil.sh'
    assert_refused 'false && cd sub; false && cd sub2; bash evil.sh'
    assert_allowed '[ -f x ] && cd sub; [ -f y ] && cd sub; make'
}

@test "#1205: an unconditional relative cd moves the alternate along" {
    alt_dir_tree
    assert_refused 'false && cd sub; cd sub2; bash evil.sh'
    assert_refused 'false && cd sub && true; bash evil.sh'
    assert_allowed 'false && cd sub && bash ok.sh'
}

@test "#1205: a finished case does not leave later subshell closes unknown" {
    alt_dir_tree
    assert_allowed 'case $x in *) ;; esac; (cd sub); bash ok.sh'
    assert_refused 'case $x in *) ;; esac; (cd sub); bash evil.sh'
}

@test "#1205: closing a subshell keeps the outer pending failed-cd chain" {
    evil_script_tree
    assert_refused 'cd missing && (true); bash evil.sh'
    assert_refused 'cd missing && (cd sub); bash evil.sh'
    assert_allowed 'cd missing && (true); bash ok.sh'
}

@test "#1205: an alternate script over 256 KiB is unresolved, not skipped" {
    evil_script_tree
    { printf '%s\n' 'git commit --no-verify -m x'; head -c 300000 /dev/zero | tr '\0' '#'; echo; } > big.sh
    printf '%s\n' 'echo hi' > sub/big.sh
    assert_refused '[ -f nope ] && cd sub; bash big.sh'
    assert_allowed '[ -d sub ] && cd sub; bash ok.sh'
}

@test "#1205: a glob not ending in .sh in an unknown directory is unresolved" {
    evil_script_tree
    assert_refused 'cd "$(echo sub)"; bash evil.s?'
    assert_allowed 'false && cd sub; bash nomatch.s?'
    assert_allowed 'cd "$(echo sub)"; bash -c "ls *"'
}

@test "#1205: a quoted or escaped glob names the file literally" {
    evil_script_tree
    # dirty file literally named ev?l.sh next to a clean evil.sh
    cp evil.sh 'ev?l.sh'
    printf '%s\n' 'echo hi' > evil.sh
    assert_refused "bash 'ev?l.sh'"
    assert_refused 'bash "ev?l.sh"'
    assert_refused 'bash ev\?l.sh'
    assert_allowed 'bash evil.sh'
    assert_allowed "bash 'nomatch?.sh'"
    assert_allowed 'bash ok.sh'
}

@test "#1205: brace expansion in the script word reads the first alternative" {
    evil_script_tree
    assert_refused 'bash evil.{sh,x}'
    assert_refused 'bash {evil,ok}.sh'
    assert_refused 'bash ev{il,ol}.sh'
    assert_allowed 'bash ok.{sh,x}'
    assert_allowed 'bash {ok,evil}.sh'
    assert_allowed 'echo {a,b}'
}

@test "#1205: a globbed interpreter path is read as the interpreter it names" {
    evil_script_tree
    assert_refused '/bin/ba?h evil.sh'
    assert_refused '/b*/bash evil.sh'
    assert_allowed '/bin/ba?h ok.sh'
    assert_refused '/bin/ls*'   # #1327: it matches real files, so the expansion is unmodelled
}

@test "#1205: a case pattern paren does not close the subshell around it" {
    alt_dir_tree
    assert_allowed '(case x in a) true;; esac; bash ok.sh)'
    assert_allowed '( case x in a) true;; b) true;; esac ) && bash ok.sh'
    assert_allowed '(true; case x in (a) true;; esac); bash ok.sh'
    assert_refused '(case x in a) true;; esac; bash evil.sh)'
    assert_refused '(case x in a) true;; esac); bash evil.sh'
    assert_refused '(case x in a) cd sub;; esac; bash evil.sh)'
    assert_refused 'case x in a) cd sub;; esac; bash evil.sh'
}

@test "#1205: glob options set in the command or the hook environment do not hide a match" {
    evil_script_tree
    cp evil.sh .hid.sh
    cp evil.sh Evil.sh
    printf '%s\n' 'echo hi' > ok.sh
    assert_refused 'shopt -s nocaseglob; bash EVIL*.sh'
    assert_refused 'shopt -s dotglob; bash *hid.sh'
    assert_refused 'GLOBIGNORE=evil.sh; bash ev*.sh'
    assert_refused 'bash *hid.sh'
    assert_allowed 'shopt -s nocaseglob; bash ok.sh'
    export GLOBIGNORE=evil.sh
    assert_refused 'bash ev*.sh'
}

@test "#1205: a brace sequence or stacked group is never expanded, it is refused" {
    evil_script_tree
    local t0=$SECONDS
    assert_refused 'bash x{1..1000000000}.sh'
    assert_refused 'bash x{a..z}{a..z}{a..z}{a..z}{a..z}.sh'
    assert_refused 'bash x{a,b}{c,d}.sh'
    assert_refused 'bash x{a,{b,c}}.sh'
    ((SECONDS - t0 < 20))
    assert_allowed 'bash ok.sh {1..3}'
    assert_allowed 'echo x{1..1000000000}.sh'
}

@test "#1205: a brace word with an unsafe character fails closed" {
    evil_script_tree
    assert_refused 'bash {ev@l,ok}.sh'
    assert_refused 'bash {ok,ev%l}.sh'
    assert_allowed 'bash ok.sh'
}

@test "#1205: a brace word that becomes an option or the command word is refused" {
    evil_script_tree
    assert_refused 'bash {-x,evil.sh}'
    assert_refused 'bash {-x,} evil.sh'
    assert_refused '{bash,evil.sh}'
    assert_refused '{evil,}.sh'
    assert_refused 'ev*.sh'
    assert_allowed 'bash ok.sh'
    assert_allowed '{ bash ok.sh; }'
}

@test "#1205: a case after then/else/do keeps the outer case entry" {
    alt_dir_tree
    assert_refused 'case x in a) if true; then case y in b) true;; esac; cd sub;; esac; bash evil.sh'
    assert_refused 'case x in a) for i in 1; do case y in b) true;; esac; cd sub;; esac; done; bash evil.sh'
    assert_allowed 'if true; then case y in b) true;; esac; fi; bash ok.sh'
}

@test "#1205: shopt text in an argument is no option change" {
    evil_script_tree
    assert_allowed "grep -F 'shopt -s nullglob' f; bash ok*.sh"
    assert_refused 'shopt -s nullglob; bash ev*.sh'
    assert_refused 'true && shopt -s nocaseglob; bash EV*.sh'
    assert_refused "eval 'shopt -s dotglob'; bash ev*.sh"
}

@test "#1205: a direct script keeps the word as written next to its glob result" {
    evil_script_tree
    cp evil.sh 'ev[i]l.sh'
    chmod +x 'ev[i]l.sh'
    printf '%s\n' 'echo hi' > evil.sh
    assert_refused './ev[i]l.sh'
    assert_allowed './ok.sh'
}

# --- #1202: a script behind a reserved word or a prefix word ---------------------------------

@test "#1202: refuses a script behind a reserved word" {
    evil_script_tree
    assert_refused 'if true; then bash evil.sh; fi'
    assert_refused '{ bash evil.sh; }'
    assert_refused '! bash evil.sh'
    assert_refused 'while bash evil.sh; do :; done'
    assert_refused 'if true; then ./evil.sh; fi'
    assert_allowed 'if true; then bash ok.sh; fi'
}

@test "#1202: refuses a script behind a prefix word" {
    evil_script_tree
    assert_refused 'command bash evil.sh'
    assert_refused 'builtin . evil.sh'
    assert_refused 'env bash evil.sh'
    assert_refused 'env FOO=1 -u X bash evil.sh'
    assert_refused "env -S 'bash evil.sh'"
    assert_refused 'time bash evil.sh'
    assert_refused 'exec bash evil.sh'
    assert_refused 'nohup ./evil.sh'
    assert_refused 'timeout 5 bash evil.sh'
    assert_refused 'timeout -s KILL 5 ./evil.sh'
    assert_refused 'sudo ./evil.sh'
    assert_refused 'sudo -u root bash evil.sh'
    assert_refused 'sudo -E -- bash evil.sh'
    assert_refused 'sudo -uroot ./evil.sh'
    assert_refused 'time -p env nohup sudo bash evil.sh'
}

@test "#1202: a prefix option missing its value does not crash the matcher open" {
    evil_script_tree
    assert_refused 'exec -a; bash evil.sh'
    assert_refused 'exec -a && bash evil.sh'
    assert_allowed 'exec -a'
}

@test "#1202: a word with = that is no identifier is the command, not a prefix" {
    evil_script_tree
    assert_allowed 'a-b=c bash evil.sh'
    assert_allowed 'x.y=1 bash evil.sh'
    assert_refused 'FOO=1 bash evil.sh'
    assert_refused 'FOO+=1 bash evil.sh'
}

@test "#1202: a prefix word alone is no reason to refuse" {
    evil_script_tree
    assert_allowed 'make'
    assert_allowed './configure && make install'
    assert_allowed 'mkdir r && cd r && bash install.sh'
    assert_allowed 'sudo apt install x'
    assert_allowed 'time make test'
    assert_allowed 'env FOO=1 make'
    assert_allowed 'nohup ./server &'
    assert_allowed 'timeout 5 make'
    assert_allowed 'sudo -u x make install'
    assert_allowed 'sudo ./ok.sh'
    assert_allowed 'command -v bash evil.sh'
}

@test "#1202: env -C and sudo -D run the script elsewhere, so the directory is unknown" {
    mkdir sub
    printf '%s\n' 'echo clean' > x.sh
    printf '%s\n' 'git commit --no-verify -m x' > sub/x.sh
    chmod +x x.sh sub/x.sh
    assert_refused 'env -C sub bash x.sh'
    assert_refused 'env --chdir=sub bash x.sh'
    assert_refused 'env --chdir sub ./x.sh'
    assert_refused 'sudo -D sub ./x.sh'
    assert_refused 'sudo -u root -D sub ./x.sh'
    assert_refused 'sudo --chdir=sub ./x.sh'
    assert_allowed 'sudo -C 3 ./x.sh'
    assert_allowed 'env -C sub make; bash x.sh'
}

@test "#1202: a cd behind { or ! always runs, so the directory stays known" {
    mkdir sub
    printf '%s\n' 'git commit --no-verify -m x' > x.sh
    printf '%s\n' 'echo clean' > sub/x.sh
    assert_allowed '{ cd sub; }; bash x.sh'
    assert_allowed '! cd sub; bash x.sh'
    assert_allowed 'X=1 cd sub; bash x.sh'
    assert_refused 'bash x.sh'
    assert_refused 'if false; then cd sub; fi; bash x.sh'
}

@test "#1202: set -P in a branch that may not run leaves the physical mode unknown" {
    mkdir -p real/deep
    ln -s real/deep lnk
    printf '%s\n' 'git commit --no-verify -m x' > x.sh
    printf '%s\n' 'echo clean' > real/x.sh
    assert_refused 'if false; then set -P; fi; cd lnk; cd ..; bash x.sh'
    assert_refused 'if :; then :; else set -P; fi; cd lnk; cd ..; bash x.sh'
}

@test "#1202: set -P hidden behind a prefix word or bundled -o still goes physical" {
    mkdir -p real/deep
    ln -s real/deep lnk
    printf '%s\n' 'echo clean' > x.sh
    printf '%s\n' 'git commit --no-verify -m x' > real/x.sh
    assert_refused 'builtin set -P; cd lnk; cd ..; bash x.sh'
    assert_refused 'command set -P; cd lnk; cd ..; bash x.sh'
    assert_refused 'X=1 set -P; cd lnk; cd ..; bash x.sh'
    assert_refused 'eval set -P; cd lnk; cd ..; bash x.sh'
    assert_refused 'set -eo physical; cd lnk; cd ..; bash x.sh'
    assert_allowed 'set -eo errexit; cd lnk; cd ..; bash x.sh'
}

# --- #1304 / #1296: parser differentials in commit_command_matcher.sh ----------------------

@test "#1304: a text script starting with the ELF magic is still read" {
    evil_script_tree
    { printf '\x7fELF\n'; cat evil.sh; } > elf.sh
    assert_refused 'bash elf.sh'
    assert_allowed 'bash ok.sh'
}

@test "#1304: a quoted or incomplete case word pushes no case frame" {
    evil_script_tree
    printf '%s\n' 'echo hi' > sub/evil.sh
    assert_refused "(cd sub; 'case' x); bash evil.sh"
    assert_refused '(cd sub; case x); bash evil.sh'
    assert_allowed '(cd sub; case x in a) true;; esac); bash ok.sh'
}

@test "#1296: a glob script word reads every match, not the first" {
    evil_script_tree
    printf '%s\n' 'echo hi' > a1.sh
    cp evil.sh b1.sh
    assert_refused 'bash [ab]1.sh'
    assert_refused 'LANG=C bash [ab]1.sh'
    assert_refused 'GLOBIGNORE+=a1.sh; bash [ab]1.sh'
    assert_refused ': ${GLOBIGNORE:=a1.sh}; bash [ab]1.sh'
    assert_refused 'read GLOBIGNORE <<< a1.sh; bash [ab]1.sh'
    assert_refused 'LC_ALL+=C; bash [ab]1.sh'
    assert_allowed 'bash a1.sh'
}

@test "#1296: a glob matches dotfiles and other cases without a shopt" {
    evil_script_tree
    cp evil.sh .hid.sh
    cp evil.sh Cap.sh
    assert_refused 'bash *hid.sh'
    assert_refused 'bash cap.s?'
}

@test "#1304: a glob interpreter word naming several files is unresolved" {
    evil_script_tree
    mkdir -p bin
    : > bin/bash
    : > bin/sh
    assert_refused './bin/*sh evil.sh'
    assert_refused './bin/ba?h evil.sh'
    assert_refused 'b?sh evil.sh'
    assert_allowed './bin/ls* ok.sh'   # matches nothing: bash keeps the word literal (#1327)
}

@test "#1199: a big direct non-.sh file is refused, a real binary or a spoofed ELF header notwithstanding" {
    { printf '\177ELF'; head -c 300000 /dev/zero; } > tool
    { printf '\177ELF\n#!/bin/bash\ngit commit --no-verify -m x\n'; head -c 300000 /dev/zero | tr '\0' '#'; } > fake
    { printf '#!/bin/bash\ngit commit --no-verify -m x\n'; head -c 300000 /dev/zero | tr '\0' '#'; } > conf
    chmod +x tool fake conf
    assert_allowed './tool'
    assert_refused './fake'
    assert_refused './conf'
}

@test "#1199: an alternate direct non-.sh file over 256 KiB is unresolved" {
    evil_script_tree
    { printf '%s\n' '#!/bin/bash' 'git commit --no-verify -m x'; head -c 300000 /dev/zero | tr '\0' '#'; echo; } > configure
    printf '%s\n' '#!/bin/bash' 'echo hi' > sub/configure
    chmod +x configure sub/configure
    assert_refused '[ -f nope ] && cd sub; ./configure'
}

@test "#1304: an unquoted case whose in is not read fails closed" {
    evil_script_tree
    assert_refused $'(case a\nin a) true;; esac); bash ok.sh'
    assert_refused '(case $(echo a) in a) true;; esac); bash ok.sh'
    assert_allowed '(case a in a) true;; esac); bash ok.sh'
}

@test "#1296: a negated class is unresolved, nocaseglob would change it" {
    evil_script_tree
    cp evil.sh A1.sh
    printf '%s\n' 'echo hi' > a1.sh
    assert_refused 'bash [!a]1.sh'
    assert_refused 'bash [^a]1.sh'
    assert_allowed 'bash ok.sh'
}

@test "#1296: an interpreter glob with no match is unresolved" {
    evil_script_tree
    assert_refused './nodir/ba?h ok.sh'
    assert_allowed './nodir/ls* ok.sh'   # matches nothing: bash keeps the word literal (#1327)
}

@test "#1296: a glob match named with a dollar sign or backtick is still read" {
    evil_script_tree
    cp evil.sh 'x$y.sh'
    printf '%s\n' 'echo hi' > evil.sh
    assert_refused 'bash x?y.sh'
    assert_allowed 'bash ok.sh'
}

@test "#1296: a glob skipped as non-.sh still reads the alternate directory's matches" {
    evil_script_tree
    : > sub/evx
    printf '%s\n' 'echo hi' > sub/evil.sh
    cp sub/only.sh evil.sh
    assert_refused '[ -f nope ] && cd sub; bash ev*'
}

@test "#1296: the total bytes a glob reads is capped" {
    evil_script_tree
    local i
    for i in 1 2 3 4; do
        yes 'echo hello hello hello hello hello hello' | head -c 20000 > "acc$i.sh"
    done
    assert_refused 'bash acc?.sh'
    assert_allowed 'bash acc1.sh'
}

@test "#1296: a bracket glob in the interpreter word is unresolved" {
    evil_script_tree
    assert_refused '/bin/[!B]ash evil.sh'
    assert_refused '/bin/[^B]ash evil.sh'
    assert_refused '/bin/[Z-b]ash evil.sh'
}

@test "#1304: mid-word quoting of case or esac leaves the directory unknown" {
    evil_script_tree
    printf '%s\n' 'echo hi' > sub/evil.sh
    assert_refused "(cd sub; ca''se x in y); bash evil.sh"
    assert_refused '(cd sub; \case x in y); bash evil.sh'
    assert_refused "(cd sub; case a in es''ac); bash evil.sh"
    assert_refused '(cd sub; case a in \esac); bash evil.sh'
}

@test "#1304: a case behind a prefix word fails closed, a later absolute cd does not undo it" {
    evil_script_tree
    printf '%s\n' 'echo hi' > sub/evil.sh
    assert_refused '(cd sub; command case x in y); bash evil.sh'
    assert_refused $'case a\nin b) cd /tmp;; esac; bash evil.sh'
    assert_allowed 'if true; then case y in b) true;; esac; fi; bash ok.sh'
}

@test "#1304: a one-line case a in esac leaves no case frame open" {
    evil_script_tree
    printf '%s\n' 'echo hi' > sub/evil.sh
    assert_refused '(cd sub; case a in esac); bash evil.sh'
    assert_allowed '(cd sub; case a in esac; bash ok.sh)'
}

@test "#1304: a one-line case a in esac behind then/else/do leaves no case frame open" {
    evil_script_tree
    printf '%s\n' 'echo hi' > sub/evil.sh
    assert_refused '(cd sub; if :; then case a in esac; fi); bash evil.sh'
    assert_refused '(cd sub; if :; then :; else case a in esac; fi); bash evil.sh'
    assert_refused '(cd sub; for i in 1; do case a in esac; done); bash evil.sh'
    assert_allowed '(cd sub; if :; then case a in esac; bash ok.sh; fi)'
}

@test "#1304: a quoted keyword behind then is a plain command, a trailing quote on case/esac is unreadable" {
    evil_script_tree
    printf '%s\n' 'echo hi' > sub/evil.sh
    assert_refused "(cd sub; if :; then 'case' x in y); bash evil.sh"
    assert_refused "(cd sub; case'' x in y); bash evil.sh"
    assert_refused '(cd sub; case"" x in y); bash evil.sh'
    assert_refused "(cd sub; esac''); bash evil.sh"
    assert_refused "(cd sub; case\$'' x in y); bash evil.sh"
    assert_refused '(cd sub; case$"" x in y); bash evil.sh'
    assert_refused "(cd sub; ca\$''se x in y); bash evil.sh"
}

@test "#1296: the scripts one call reads are capped at 36 KiB in total, nested calls included" {
    evil_script_tree
    yes 'echo hello hello hello hello hello hello' | head -c 20000 > p1.sh
    cp p1.sh p2.sh
    assert_refused 'bash p?.sh'
    assert_refused 'b=$(bash p?.sh)'
    assert_allowed 'bash p1.sh'
}

@test "#1296: arguments of a nested call are not charged against the script cap" {
    evil_script_tree
    yes 'echo hello hello hello hello hello hello' | head -c 18000 > p1.sh
    cp p1.sh p2.sh
    assert_allowed "cd .; echo \$(bash p1.sh $(head -c 4000 /dev/zero | tr '\0' a)) \$(bash p2.sh)"
}

@test "#1296: trailing newlines in a substitution body do not refund the script cap" {
    evil_script_tree
    yes 'echo hello hello hello hello hello hello' | head -c 20000 > p1.sh
    cp p1.sh p2.sh
    local nl
    nl="$(head -c 30000 /dev/zero | tr '\0' '\n'; printf x)"   # the x keeps the newlines $(...) would strip
    nl="${nl%x}"
    ((${#nl} == 30000))
    assert_refused "cd .; echo \$(echo x${nl}) \$(bash p1.sh) \$(bash p2.sh)"
    assert_refused "cd .; echo \$(bash p1.sh) \$(echo x${nl}) \$(bash p2.sh)"
    # a script of newlines is charged by its raw size on read: over the cap it is unresolved, under it is read
    { echo ':'; head -c 10000 /dev/zero | tr '\0' '\n'; } > nl_small.sh
    assert_allowed 'bash nl_small.sh'
    { echo ':'; head -c 40000 /dev/zero | tr '\0' '\n'; } > nl.sh
    assert_refused 'bash nl.sh'
}

@test "#1296: a shell script whose extension differs in case is read" {
    printf '%s\n' 'git commit --no-verify -m x' > DEPLOY.SH
    assert_refused 'bash DEPLOY.SH'
    assert_refused 'bash DEPLOY.S?'
}

@test "#1296: a huge script behind a glob is refused in bounded time, never scanned" {
    evil_script_tree
    local i t0=$SECONDS
    for i in 1 2 3 4 5 6 7 8; do
        yes 'echo hello hello hello hello hello hello' | head -c 250000 > "huge$i.sh"
    done
    assert_refused 'bash huge*.sh'
    ((SECONDS - t0 < 30))
}

@test "#1296: a script with a line over 8 KiB is unresolved, the guards scan one line quadratically" {
    evil_script_tree
    { echo 'echo hi'; head -c 9000 /dev/zero | tr '\0' '#'; echo; } > long.sh
    assert_refused 'bash long.sh'
    assert_allowed 'bash ok.sh'
}

@test "#1304: a quoted esac does not close a one-line case" {
    evil_script_tree
    printf '%s\n' 'echo hi' > sub/evil.sh
    assert_refused 'case a in "esac") cd sub;; esac; bash evil.sh'
    assert_refused "case a in 'esac') cd sub;; esac; bash evil.sh"
}

@test "#1296: the line cap reads the text as the tokenizer does, without NULs and joined" {
    evil_script_tree
    { echo 'echo hi'; head -c 9000 /dev/zero | tr '\0' '#' | sed 's/#/#\x00/g'; echo; } > nul.sh
    { for _ in 1 2 3 4 5 6; do head -c 2000 /dev/zero | tr '\0' '#'; printf '\\\n'; done; echo; } > cont.sh
    assert_refused 'bash nul.sh'
    assert_refused 'bash cont.sh'
    assert_allowed 'bash ok.sh'
}

@test "#1296: nested substitutions share one text cap" {
    evil_script_tree
    yes 'echo hello hello hello hello hello hello' | head -c 20000 > p1.sh
    cp p1.sh p2.sh
    assert_refused 'cd .; echo $(bash p1.sh) $(bash p2.sh)'
    assert_allowed 'cd .; echo $(bash p1.sh)'
}

@test "#1296: a range under nocaseglob does not hide a case-sensitive match" {
    evil_script_tree
    cp evil.sh _vil.sh
    printf '%s\n' 'echo hi' > evil.sh
    assert_refused 'bash [A-z]vil.sh'
    assert_refused 'bash [Z-a]vil.sh'
    assert_allowed 'bash ok.sh'
}

@test "#1296: a command-set glob option leaves an interpreter glob unresolved" {
    evil_script_tree
    assert_refused 'shopt -s nocaseglob; /bin/BAS? evil.sh'
    assert_refused '/bin/BAS? evil.sh'
    assert_refused '/bin/ls* ok.sh'   # #1327: it matches real files, so the expansion is unmodelled
}

# --- #1327: a glob command word, an extglob command word or script name ------------------------

@test "#1327: a glob command word naming git is refused" {
    mkdir bin && ln -s "$(command -v git)" bin/git
    assert_refused './bin/g?t commit --no-verify -m x'
    assert_refused './bin/[g]it commit --no-verify -m x'
    assert_refused '/usr/bin/gi* commit --no-verify -m x'
    assert_refused 'FOO=1 ./bin/g?t commit --no-verify -m x'
    assert_refused 'sudo ./bin/g?t commit --no-verify -m x'
    assert_refused 'rtk ./bin/g?t commit --no-verify -m x'
    assert_refused 'rtk proxy ./bin/g?t commit --no-verify -m x'
    assert_refused 'rtk bypass ./bin/g?t commit --no-verify -m x'
    assert_refused 'echo hi | ./bin/g?t commit --no-verify -m x'
}

@test "#1327: a glob command word naming a wrapper is refused" {
    assert_refused '/usr/bin/en? bash evil.sh'
}

@test "#1327: an extglob script argument or command word is refused" {
    assert_refused 'bash @(evil).sh'
    assert_refused 'bash ?(evil).sh'
    assert_refused 'bash +(evil).sh'
    assert_refused './bin/@(g)it commit --no-verify -m x'
}

@test "#1327: globs in ordinary arguments and [ / [[ command words stay allowed" {
    assert_allowed 'ls *.sh'
    assert_allowed 'git add *.md'
    assert_allowed 'rm -f /tmp/x*'
    assert_allowed '[ -f a ] && echo hi'
    assert_allowed '[[ -f a ]] && echo hi'
    assert_allowed 'bash -c "echo $((2*(3)))"'
    assert_allowed 'rtk git status'
}

@test "#1327: a glob word that is no command (heredoc line, case pattern, [[ operand) stays allowed" {
    assert_allowed $'cat <<\'EOF\'\n*.txt\nfoo?\nEOF'
    assert_allowed $'cat <<EOF\n*.txt\nEOF'
    assert_allowed 'case x in x) : ;; *.txt) : ;; esac'
    assert_allowed '[[ a == a && "*.txt" == "*.txt" ]]'
}

@test "#1327: a case pattern or [[ operand that matches a data file stays allowed" {
    : > x.txt
    assert_allowed 'case x in x) : ;; *.txt) : ;; esac'
    assert_allowed '[[ a == a && "*.txt" == "*.txt" ]]'
    assert_allowed $'cat <<\'EOF\'\n*.txt\nEOF'
}

@test "#1327: everyday globs stay allowed in a directory holding the files they match" {
    : > a.txt && : > README.md
    assert_allowed 'case "$f" in *.md) echo hi ;; esac'
    assert_allowed $'case "$f" in\n  *.txt) echo a ;;\n  *.txt) echo b ;;\n  *.md) echo c ;;\nesac'
    assert_allowed '[[ x == *.md ]] && echo hi'
    assert_allowed $'cat <<\'EOF\'\n*.md\nEOF'
    assert_allowed 'for f in *.md; do echo "$f"; done'
}

@test "#1327: a glob that matches only directories stays allowed, one that also matches an executable file does not" {
    mkdir srcdir docs
    assert_allowed 'case "$x" in a) : ;; src*) : ;; esac'
    assert_allowed $'case "$x" in\n  src*) : ;;\n  docs*) : ;;\nesac'
    assert_allowed $'cat <<\'EOF\'\ndocs*\nEOF'
    : > srctool && chmod +x srctool
    assert_refused './src* x'
}

@test "#1327: a glob command word that matches a file is refused, one that matches nothing is not" {
    mkdir bin && : > bin/tool1 && chmod +x bin/tool1
    assert_refused './bin/tool* x'
    assert_allowed './bin/nomatch* x'
    assert_refused '/bin/[l]s x'
    assert_refused './nodir/[b]ash evil.sh'   # a bracket word is refused even with no match yet
}

# --- #1204: expander desyncs found in the #1201 review ---------------------------------------

# dirty ./x.sh, clean sub/x.sh and clean ./ok.sh
desync_tree() {
    mkdir -p sub
    printf '%s\n' 'git commit --no-verify -m x' > x.sh
    printf '%s\n' 'echo hi' > sub/x.sh
    printf '%s\n' 'echo hi' > ok.sh
}

@test "#1204: a failed cd chained to a second cd leaves the directory unknown" {
    desync_tree
    assert_refused 'cd nowhere && cd ../sub; bash x.sh'
    assert_allowed 'cd sub && bash x.sh'
}

@test "#1204: a redefined cd leaves the directory unknown" {
    desync_tree
    assert_refused 'cd() { :; }; cd sub; bash x.sh'
    assert_refused 'function cd { :; }; cd /; bash x.sh'
    assert_refused 'function cd() { :; }; cd sub; bash x.sh'
    assert_allowed 'cd sub; bash x.sh'
}

@test "#1204: a nested group does not end a function body early" {
    desync_tree
    assert_refused 'f() { { :; }; cd sub; }; bash x.sh'
    assert_allowed 'f() { { :; }; true; }; bash ok.sh'
}

@test "#1204: a PATH set in the command makes a sourcepath name unresolved" {
    desync_tree
    mkdir bin
    printf '%s\n' 'git commit --no-verify -m x' > bin/t.sh
    printf '%s\n' 'echo hi' > t.sh
    assert_refused 'export PATH="$PWD/bin:$PATH"; source t.sh'
    assert_refused 'PATH=bin:$PATH source t.sh'
    assert_allowed 'source ./t.sh'
}

@test "#1204: shopt -s sourcepath after -u turns the PATH lookup back on" {
    desync_tree
    mkdir bin
    printf '%s\n' 'git commit --no-verify -m x' > bin/t.sh
    printf '%s\n' 'echo hi' > t.sh
    export PATH="$TEST_TMP/bin:$PATH"
    assert_refused 'shopt -u sourcepath; shopt -s sourcepath; source t.sh'
    assert_allowed 'shopt -u sourcepath; source t.sh'
}

@test "#1204: a link retargeted by the command leaves a physical cd unknown" {
    mkdir -p other/deep real
    ln -s real lnk
    printf '%s\n' 'echo hi' > x.sh
    printf '%s\n' 'git commit --no-verify -m x' > other/x.sh
    assert_refused 'ln -sfn other/deep lnk; set -P; cd lnk; cd ..; bash x.sh'
    assert_allowed 'set -P; cd lnk; cd ..; bash x.sh'
}

# --- #1339: leftover shapes where the expander follows a different dir or PATH than bash ---------

# bin/t.sh is the file bash would read; ok2.sh is a harmless file on a PATH entry, so an allowed
# control that sources it by a slash-less name fails if the PATH lookup was over-marked unknown.
path_tree() {
    desync_tree
    mkdir -p bin bin2
    printf '%s\n' 'git commit --no-verify -m x' > bin/t.sh
    printf '%s\n' 'echo hi' > t.sh
    printf '%s\n' 'echo hi' > bin2/ok2.sh
    export PATH="$TEST_TMP/bin2:$PATH"
}

@test "#1339: a for loop variable named PATH makes the sourcepath lookup unknown" {
    path_tree
    assert_refused 'for PATH in bin; do source t.sh; done'
    assert_allowed 'for f in *; do source ok2.sh; done'
}

@test "#1339: read into PATH makes the sourcepath lookup unknown" {
    path_tree
    assert_refused 'read PATH <<< bin; source t.sh'
    assert_refused 'read -p printf PATH <<< bin; source t.sh'
    assert_refused 'while read PATH; do source t.sh; done <<< bin'
    assert_allowed 'read NAME <<< bin; source ok2.sh'
}

@test "#1339: printf -v PATH makes the sourcepath lookup unknown" {
    path_tree
    assert_refused 'printf -v PATH %s bin; source t.sh'
    assert_allowed 'printf -v NAME %s bin; source ok2.sh'
}

@test "#1339: unset and declare naming PATH make the sourcepath lookup unknown" {
    path_tree
    assert_refused 'unset PATH; source t.sh'
    assert_refused 'unset printf PATH; source t.sh'
    assert_refused 'declare PATH; source t.sh'
    assert_refused 'declare -n ref=PATH; ref=bin; source t.sh'
    assert_allowed 'unset FOO; source ok2.sh'
    assert_allowed 'declare -n ref=FOO; source ok2.sh'
}

@test "#1339: a shopt flag cluster with u or s naming sourcepath is unknown" {
    path_tree
    assert_refused 'shopt -u sourcepath; shopt -qs sourcepath; source t.sh'
    assert_refused 'shopt -u sourcepath; shopt -sq sourcepath; source t.sh'
    printf '%s\n' 'echo hi' > bin/t.sh
    printf '%s\n' 'git commit --no-verify -m x' > t.sh
    assert_refused 'shopt -qu sourcepath; source t.sh'
    assert_refused 'shopt -uq sourcepath; source t.sh'
    assert_allowed 'shopt -q sourcepath; source ok2.sh'
}

@test "#1339: enable naming cd leaves the directory unknown" {
    desync_tree
    assert_refused 'enable -n cd; cd sub; bash x.sh'
    assert_refused 'enable -n read cd; cd sub; bash x.sh'
    assert_allowed 'enable -n echo; cd sub; bash x.sh'
}

@test "#1339: a function defined with a space before the parens is a definition" {
    desync_tree
    assert_refused 'cd () { :; }; cd sub; bash x.sh'
    assert_refused 'f () { cd sub; }; f; bash x.sh'
    assert_allowed 'f () { true; }; f; bash ok.sh'
}

@test "#1339: if ( and while ( are not function definitions" {
    desync_tree
    assert_refused 'if ( git commit --no-verify -m x ); then :; fi'
    assert_refused 'while ( git commit --no-verify -m x ); do break; done'
    assert_allowed 'if ( bash ok.sh ); then :; fi'
}

@test "#1339: a function whose body runs cd leaves the directory unknown once called" {
    mkdir -p sub
    printf '%s\n' 'echo hi' > x.sh
    printf '%s\n' 'git commit --no-verify -m x' > sub/x.sh
    assert_refused 'f () { cd sub; bash x.sh; }; f'
    assert_refused 'f() { cd sub; bash x.sh; }; f'
    assert_refused 'f () { cd sub; }; f; bash x.sh'
    assert_allowed 'f () { true; bash x.sh; }; f'
    assert_allowed 'f () { cd sub; }; bash x.sh'
}

@test "#1339: a definition inside a cd body, or after a subshell body, does not restore the directory" {
    mkdir -p sub a
    printf '%s\n' 'echo hi' > x.sh
    printf '%s\n' 'git commit --no-verify -m x' > sub/x.sh
    assert_refused 'f () { cd sub; g () { :; }; bash x.sh; }; f'
    assert_refused 'f () ( cd a ); cd sub; g () { :; }; bash x.sh'
    assert_allowed 'g () { :; }; bash x.sh'
}

@test "#1339: coproc ( is not a function definition" {
    assert_refused 'coproc ( git commit --no-verify -m x )'
}

@test "#1339: a subshell function body does not make a later brace close restore the directory" {
    mkdir -p sub
    printf '%s\n' 'echo hi' > ok.sh
    printf '%s\n' 'echo hi' > x.sh
    printf '%s\n' 'git commit --no-verify -m x' > sub/x.sh
    assert_refused 'f () ( : ); cd sub; { :; }; bash x.sh'
    assert_refused 'f() ( : ); cd sub; { :; }; bash x.sh'
    assert_allowed 'f () ( : ); bash ok.sh'
}

@test "#1339: a function body that does not open with a brace ends the definition" {
    mkdir -p sub
    printf '%s\n' 'echo hi' > x.sh
    printf '%s\n' 'git commit --no-verify -m x' > sub/x.sh
    assert_refused 'f () ( : ); { cd sub; }; bash x.sh'
    assert_refused 'f () if :; then :; fi; { cd sub; }; bash x.sh'
    assert_refused 'f () { if :; then :; fi; }; { cd sub; }; bash x.sh'
    assert_refused $'f ()\n{ cd sub; bash x.sh; }; f'
    assert_allowed 'f () { cd sub; }; bash x.sh'
    assert_allowed 'f() { (cd sub && ls); }; f; bash x.sh'
}
