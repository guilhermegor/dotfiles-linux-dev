#!/usr/bin/env bats
#
# Unit tests for ai_clients/claude/hooks/lib/commit_command_matcher.sh
#
# Direct tests of command_has_git_commit(), the matcher shared by
# commit_title_length_guard.sh, commit_body_wrap.sh and commit_secret_guard.sh
# (dotfiles-linux-dev#324). Per-hook end-to-end coverage lives in each hook's own
# .bats file; this file pins the matcher's own contract so all three hooks
# inherit it correctly.
#
# Run locally:  bats tests/            (install with: sudo apt-get install -y bats)

setup() {
    MATCHER="$(cd "$BATS_TEST_DIRNAME/.." && pwd)/ai_clients/claude/hooks/lib/commit_command_matcher.sh"
}

# --- issue #324 table: the four invocation shapes -----------------------------------------------

@test "MATCH: bare git commit" {
    run bash -c "source '$MATCHER' && command_has_git_commit 'git commit -m x'"
    [ "$status" -eq 0 ]
}

@test "MATCH: rtk git commit" {
    run bash -c "source '$MATCHER' && command_has_git_commit 'rtk git commit -m x'"
    [ "$status" -eq 0 ]
}

@test "MATCH (was MISS pre-#324): rtk proxy git commit" {
    run bash -c "source '$MATCHER' && command_has_git_commit 'rtk proxy git commit -m x'"
    [ "$status" -eq 0 ]
}

@test "MATCH (was MISS pre-#324): git add -A && rtk proxy git commit" {
    run bash -c "source '$MATCHER' && command_has_git_commit 'git add -A && rtk proxy git commit -m x'"
    [ "$status" -eq 0 ]
}

# --- additional chain operators the fix must also cover --------------------------------------

@test "MATCH: chained after ; " {
    run bash -c "source '$MATCHER' && command_has_git_commit 'git add -A; git commit -m x'"
    [ "$status" -eq 0 ]
}

@test "MATCH: chained after ||" {
    run bash -c "source '$MATCHER' && command_has_git_commit 'git add -A || git commit -m x'"
    [ "$status" -eq 0 ]
}

@test "MATCH: chained after a single pipe" {
    run bash -c "source '$MATCHER' && command_has_git_commit 'echo x | xargs -I{} git commit -m {}'"
    # xargs runs its command line (#1173): bash commits here, so the old "no match" expectation was wrong
    [ "$status" -eq 0 ]
}

# --- the house-style spellings: absolute path + global flags ------------------------------------
#
# Not hypothetical. The global CLAUDE.md and the dev-loop skill both mandate `/usr/bin/git` where
# the rtk proxy must be bypassed, and discourage `cd <dir> &&` in favour of `git -C <dir>`. Their
# composition below is the exact form this repo's commits are written with — and it was a MISS
# against the first #324 fix, measured while landing that fix.

@test "MATCH (was MISS): absolute path /usr/bin/git commit" {
    run bash -c "source '$MATCHER' && command_has_git_commit '/usr/bin/git commit -m x'"
    [ "$status" -eq 0 ]
}

@test "MATCH (was MISS): global flag between binary and subcommand -- git -C <dir> commit" {
    run bash -c "source '$MATCHER' && command_has_git_commit 'git -C /some/path commit -m x'"
    [ "$status" -eq 0 ]
}

@test "MATCH (was MISS): the composed house form -- /usr/bin/git -C <dir> commit -F <file>" {
    run bash -c "source '$MATCHER' && command_has_git_commit '/usr/bin/git -C /some/path commit -F /tmp/msg'"
    [ "$status" -eq 0 ]
}

@test "MATCH: a valueless global flag -- git --no-pager commit" {
    run bash -c "source '$MATCHER' && command_has_git_commit 'git --no-pager commit -m x'"
    [ "$status" -eq 0 ]
}

@test "MATCH: an inline-value global flag -- git --git-dir=/some/.git commit" {
    run bash -c "source '$MATCHER' && command_has_git_commit 'git --git-dir=/some/.git commit -m x'"
    [ "$status" -eq 0 ]
}

@test "NO MATCH: a global flag's VALUE is skipped, not read as the subcommand" {
    # `-C commit` names a DIRECTORY called commit and then runs `status`. Reading the flag's
    # value as the subcommand would make this a false positive.
    run bash -c "source '$MATCHER' && command_has_git_commit 'git -C commit status'"
    [ "$status" -eq 1 ]
}

# --- false positive: a mere mention must NOT match ---------------------------------------------

@test "NO MATCH: git commit merely mentioned inside an argument" {
    run bash -c "source '$MATCHER' && command_has_git_commit 'gh pr create --body \"run git commit first\"'"
    [ "$status" -eq 1 ]
}

@test "NO MATCH: unrelated command" {
    run bash -c "source '$MATCHER' && command_has_git_commit 'git status'"
    [ "$status" -eq 1 ]
}

@test "NO MATCH: git commit-graph (word-boundary: commit is a distinct token, not a prefix match)" {
    run bash -c "source '$MATCHER' && command_has_git_commit 'git commit-graph write'"
    [ "$status" -eq 1 ]
}

# --- source-only guard -----------------------------------------------------------------------

@test "refuses direct execution (must be sourced)" {
    run bash "$MATCHER"
    [ "$status" -eq 1 ]
    [[ "$output" == *"meant to be sourced"* ]]
}

# --- quoted -C paths (CodeRabbit, PR #325) ------------------------------------------------------
#
# `read -ra` ignores quotes, so `git -C '/tmp/repo with spaces' commit` tokenised as six words and
# the matcher read `with` as the subcommand -> MISS -> the secret guard exited before scanning.

@test "MATCH: single-quoted -C path containing spaces" {
    run bash -c "source '$MATCHER' && command_has_git_commit \"git -C '/tmp/repo with spaces' commit -m x\""
    [ "$status" -eq 0 ]
}

@test "MATCH: double-quoted -C path containing spaces" {
    run bash -c "source '$MATCHER' && command_has_git_commit 'git -C \"/tmp/repo with spaces\" commit -m x'"
    [ "$status" -eq 0 ]
}

# --- COMMIT_COMMAND_GIT_DIR: the effective directory a caller must honour ------------------------

@test "exports the -C directory so callers scan the repo the commit targets" {
    run bash -c "source '$MATCHER' && command_has_git_commit 'git -C /tmp/other commit -m x' && printf '%s' \"\$COMMIT_COMMAND_GIT_DIR\""
    [ "$status" -eq 0 ]
    [ "$output" = "/tmp/other" ]
}

@test "exports the -C directory with spaces intact" {
    run bash -c "source '$MATCHER' && command_has_git_commit \"git -C '/tmp/repo with spaces' commit -m x\" && printf '%s' \"\$COMMIT_COMMAND_GIT_DIR\""
    [ "$status" -eq 0 ]
    [ "$output" = "/tmp/repo with spaces" ]
}

@test "leaves the directory empty for an ordinary same-directory commit" {
    run bash -c "source '$MATCHER' && command_has_git_commit 'git commit -m x' && printf '[%s]' \"\$COMMIT_COMMAND_GIT_DIR\""
    [ "$status" -eq 0 ]
    [ "$output" = "[]" ]
}

@test "does not evaluate command substitution while tokenizing" {
    # The matcher must never execute what it inspects. If \$(...) were evaluated, the marker file
    # would exist. Reading it must stay pure text processing.
    marker="$BATS_TEST_TMPDIR/pwned"
    run bash -c "source '$MATCHER' && command_has_git_commit 'git -C \$(touch $marker) commit -m x' || true"
    [ ! -e "$marker" ]
}

# --- #1147: _strip_heredoc_bodies is quote-aware ----------------------------------------------

_strip() {
    bash -c "source '$MATCHER' && printf '%s\n' \"\$1\" | _strip_heredoc_bodies" _ "$1"
}

@test "STRIP: plain heredoc body is dropped, opener and later lines kept" {
    run _strip $'cat <<EOF\nbody\nEOF\necho after'
    [ "$output" = $'cat <<EOF\necho after' ]
}

@test "STRIP: single-quoted <<FAKE decoy does not swallow a real heredoc" {
    run _strip $'printf \'%s\\n\' \'<<FAKE\'\ngit commit -F- <<\'MSG\'\nsecret body\nMSG\necho after'
    [ "$output" = $'printf \'%s\\n\' \'<<FAKE\'\ngit commit -F- <<\'MSG\'\necho after' ]
}

@test "STRIP: double-quoted, escaped and ANSI-C <<FAKE decoys are not openers" {
    local d
    for d in '"<<FAKE"' '\<<FAKE' "\$'<<FAKE'" '$"<<FAKE"'; do
        run _strip "echo $d"$'\nkept line\nFAKE'
        [ "$output" = "echo $d"$'\nkept line\nFAKE' ]
    done
}

@test "STRIP: <<FAKE in a comment is not an opener" {
    run _strip $'echo hi # <<FAKE\nkept'
    [ "$output" = $'echo hi # <<FAKE\nkept' ]
}

@test "STRIP: a quote opened on one line hides <<FAKE on the next" {
    run _strip $'echo "a\n<<FAKE" b\nkept'
    [ "$output" = $'echo "a\n<<FAKE" b\nkept' ]
}

@test "STRIP: a heredoc inside \$(..) inside double quotes is stripped (#1148 review)" {
    run _strip $'git commit -m "$(cat <<\'EOF\'\nfix: x "quoted" --no-verify\nEOF\n)"\necho after'
    [ "$output" = $'git commit -m "$(cat <<\'EOF\'\n)"\necho after' ]
}

@test "STRIP: a backslash-quoted delimiter loses the backslash (#1148 review)" {
    run _strip $'cat <<\\EOF\nbody\nEOF\necho after'
    [ "$output" = $'cat <<\\EOF\necho after' ]
}

@test "STRIP: << inside \$((..)) arithmetic is not an opener (#1148 review)" {
    run _strip $'echo $((1<<2))\nkept\ngit commit -m x'
    [ "$output" = $'echo $((1<<2))\nkept\ngit commit -m x' ]
}

@test "STRIP: << inside \$((..)) in double quotes is not an opener either" {
    run _strip $'echo "$((1<<2))"\nkept'
    [ "$output" = $'echo "$((1<<2))"\nkept' ]
}

@test "STRIP: \$( inside single quotes is literal and a later real heredoc is still stripped" {
    run _strip $'echo \'$(\' ; git commit -F- <<\'MSG\'\nbody\nMSG\necho after'
    [ "$output" = $'echo \'$(\' ; git commit -F- <<\'MSG\'\necho after' ]
}

@test "STRIP: \$( inside \$'..' is literal and a later real heredoc is still stripped" {
    run _strip $'echo $\'$(\' ; git commit -F- <<\'MSG\'\nbody\nMSG\necho after'
    [ "$output" = $'echo $\'$(\' ; git commit -F- <<\'MSG\'\necho after' ]
}

@test "STRIP: a backslash is literal in single quotes, so 'a\\' ends there" {
    run _strip $'echo \'a\\\' ; git commit -F- <<\'MSG\'\nbody\nMSG\necho after'
    [ "$output" = $'echo \'a\\\' ; git commit -F- <<\'MSG\'\necho after' ]
}

@test "STRIP: an unbalanced \$( fails closed and prints the whole input" {
    run _strip $'echo $(cat\ncat <<EOF\nbody\nEOF'
    [ "$output" = $'echo $(cat\ncat <<EOF\nbody\nEOF' ]
}

@test "STRIP: an escaped quote inside \$'..' does not close it early" {
    run _strip $'echo $\'it\\\'s <<FAKE\'\ngit commit -F- <<\'MSG\'\nbody\nMSG\necho after'
    [ "$output" = $'echo $\'it\\\'s <<FAKE\'\ngit commit -F- <<\'MSG\'\necho after' ]
}

@test "STRIP: a quote still open at end of input prints the whole input unstripped" {
    run _strip $'cat <<EOF\nbody\nEOF\necho "unterminated'
    [ "$output" = $'cat <<EOF\nbody\nEOF\necho "unterminated' ]
}

# --- #1147: the tokenizer skips comments and fails closed on an open quote --------------------

@test "TOKENIZER: an apostrophe in a # comment does not swallow the next command" {
    run bash -c "source '$MATCHER' && command_has_git_commit \$'# don\\'t look\ngit commit -m x'"
    [ "$status" -eq 0 ]
}

@test "TOKENIZER: a plain apostrophe comment line before a commit is seen" {
    run bash -c "source '$MATCHER' && command_has_git_commit \$'echo hi # it\\'s\ngit commit -m x'"
    [ "$status" -eq 0 ]
}

@test "TOKENIZER: an unterminated quote does not hide a later commit" {
    run bash -c "source '$MATCHER' && command_has_git_commit \$'echo \"oops\ngit commit -m x'"
    [ "$status" -eq 0 ]
}

# Walks the whole multi-line command through the split-mode tokenizer (the path commit_inline_messages
# uses) and succeeds when some simple command starts with `git`. A trailing lone quote makes the
# quote count odd, so the pre-fix tokenizer ended balanced and absorbed the commit into one word.
_has_commit() {
    run bash -c 'source "$1"
        seen() { [[ "${_CMD_WORDS[0]:-}" == git ]] && echo GIT; return 0; }
        _for_each_command "$2" seen' _ "$MATCHER" "$1"
    [[ "$output" == *GIT* ]]
}

@test "TOKENIZER: an escaped quote inside double quotes does not end the string" {
    _has_commit $'printf \'%s\\n\' "literal \\""\ngit commit --allow-empty -F- <<\'MSG\'\nt\nMSG\necho "'
}

@test "TOKENIZER: \"a \\\\\" b\" keeps the escaped backslash and closes on the next quote" {
    _has_commit $'echo "a \\\\" b\ngit commit -m x\necho "'
}

@test "TOKENIZER: an escaped dollar inside double quotes is literal and the string still closes" {
    _has_commit $'echo "cost \\$5"\ngit commit -m x\necho "'
}

@test "TOKENIZER: a backslash outside quotes escapes the next char" {
    _has_commit $'echo \\"\ngit commit -m x\necho "'
}

@test "TOKENIZER: an escaped quote inside \$'..' does not end it" {
    _has_commit $'echo $\'it\\\'s\'\ngit commit -m x\necho \''
}

@test "TOKENIZER: a # inside a string with escaped quotes is not a comment (#1148 review)" {
    _has_commit $'echo "a \\" # \\" b"; git commit -m x'
}

@test "STRIP: an escaped space before # keeps it a word char, so a later <<EOF still opens (#1148 review)" {
    run _strip $'echo a\\ #b <<EOF\nbody\nEOF\necho after'
    [ "$output" = $'echo a\\ #b <<EOF\necho after' ]
}

@test "TOKENIZER: a git commit inside an escaped-quote string is still only an argument" {
    run bash -c 'source "$1" && command_has_git_commit "$2"' _ "$MATCHER" $'echo "say \\"git commit -m x\\""'
    [ "$status" -eq 1 ]
}

# --- #1152: four gaps that hid a git commit from every guard ------------------------------------
# Each case is the shape followed by a real `git commit --no-verify`; the commit must be seen.

_sees_no_verify() {
    run bash -c 'source "$1"
        seen() { [[ "${_CMD_WORDS[0]:-}" == git && " ${_CMD_WORDS[*]} " == *" --no-verify "* ]] && echo SEEN; return 0; }
        _for_each_command "$(printf "%s" "$2" | _strip_heredoc_bodies)" seen' _ "$MATCHER" "$1"
    [[ "$output" == *SEEN* ]]
}

@test "GAP1: line continuation inside the command word (git \\<NL> commit)" {
    run bash -c 'source "$1" && command_has_git_commit "$2"' _ "$MATCHER" $'git \\\n commit --no-verify -m x'
    [ "$status" -eq 0 ]
}

@test "GAP1: an even backslash run before a newline is a real separator, not a continuation" {
    run bash -c 'source "$1" && command_has_git_commit "$2"' _ "$MATCHER" $'echo \\\\\ngit commit -m x'
    [ "$status" -eq 0 ]
}

@test "GAP1: a backslash ending a #comment is comment text, not a continuation" {
    run bash -c 'source "$1" && command_has_git_commit "$2"' _ "$MATCHER" $'echo hi # note \\\ngit commit --no-verify -m x'
    [ "$status" -eq 0 ]
}

@test "GAP1: a double-quote spanning lines, then a # comment ending in a backslash" {
    run bash -c 'source "$1" && command_has_git_commit "$2"' _ "$MATCHER" $'echo "a\nb" # note \\\ngit commit -m x'
    [ "$status" -eq 0 ]
}

@test "GAP1: a single-quote spanning lines, then a # comment ending in a backslash" {
    run bash -c 'source "$1" && command_has_git_commit "$2"' _ "$MATCHER" $'echo \'a\nb\' # note \\\ngit commit -m x'
    [ "$status" -eq 0 ]
}

@test "GAP1: a # right after a closing paren is a comment" {
    run bash -c 'source "$1" && command_has_git_commit "$2"' _ "$MATCHER" $'(true)# note \\\ngit commit -m x'
    [ "$status" -eq 0 ]
}

@test "GAP1: an escaped apostrophe inside \$'..' before a # comment ending in a backslash" {
    run bash -c 'source "$1" && command_has_git_commit "$2"' _ "$MATCHER" $'echo $\'it\\\'s\' # note \\\ngit commit -m x'
    [ "$status" -eq 0 ]
}

@test "GAP1: a quote inside \$(..) before a # comment ending in a backslash" {
    run bash -c 'source "$1" && command_has_git_commit "$2"' _ "$MATCHER" $'echo "$(printf \'"\')" # note \\\ngit commit -m x'
    [ "$status" -eq 0 ]
}

@test "GAP2: a backslash inside a double-quoted heredoc delimiter part (<<E\"\\\\OF\")" {
    _sees_no_verify $'cat <<E"\\\\OF"\nE\nE\\OF\ngit commit --no-verify -m x\nE\\\\OF'
}

@test "GAP1: \$'\\'' (escaped apostrophe only) before a # comment ending in a backslash" {
    run bash -c 'source "$1" && command_has_git_commit "$2"' _ "$MATCHER" $'echo $\'\\\'\' # c \\\ngit commit -m x'
    [ "$status" -eq 0 ]
}

@test "GAP1: a quote inside a nested \$(..) before a # comment ending in a backslash" {
    run bash -c 'source "$1" && command_has_git_commit "$2"' _ "$MATCHER" $'echo "$(echo \'"\')" # c \\\ngit commit -m x'
    [ "$status" -eq 0 ]
}

@test "GAP1: an apostrophe in a heredoc body does not hide a later # comment continuation" {
    run bash -c 'source "$1" && command_has_git_commit "$2"' _ "$MATCHER" $'cat <<E\nit\'s\nE\necho a # c \\\ngit commit -m x'
    [ "$status" -eq 0 ]
}

@test "GAP1: a # inside quotes does not stop a real continuation" {
    run bash -c 'source "$1" && command_has_git_commit "$2"' _ "$MATCHER" $'echo "a # b" && git \\\n commit -m x'
    [ "$status" -eq 0 ]
}

@test "GAP2: partially quoted heredoc delimiter <<\"E\"OF" {
    _sees_no_verify $'cat <<"E"OF\nbody\nEOF\ngit commit --no-verify -m x'
}

@test "GAP2: partially quoted heredoc delimiter <<E\"OF\"" {
    _sees_no_verify $'cat <<E"OF"\nbody\nEOF\ngit commit --no-verify -m x'
}

@test "GAP2: an unterminated quote in the delimiter fails closed (input unstripped)" {
    run _strip $'cat <<E"OF\nbody\nEOF'
    [ "$output" = $'cat <<E"OF\nbody\nEOF' ]
}

@test "GAP3: bare arithmetic command ((x<<2)) is not a heredoc opener" {
    _sees_no_verify $'((x<<2))\ngit commit --no-verify -m x'
}

@test "GAP4: two heredocs on one line strip both bodies" {
    # B's body holds `cat <<Z`: unstripped, it opened a heredoc that swallowed the commit
    _sees_no_verify $'cat <<A <<B\na\nA\ncat <<Z\nB\ngit commit --no-verify -m x'
}

@test "GAP4: two heredocs on one line, plain strip drops both bodies" {
    run _strip $'cat <<A <<B\na\nA\nb\nB\necho after'
    [ "$output" = $'cat <<A <<B\necho after' ]
}

# --- #1158: four more ways to hide a commit --------------------------------------------------
# Each shape was run in real bash with `git` stubbed as a function that prints its argv: every one
# of them commits. The $'..' and $".." delimiter shapes were checked against GNU bash 5.2.21.
# _strip_sees_commit reads the stripped text the way the inline-message guards do.

_strip_sees_commit() {
    run bash -c 'source "$1"
        seen() { _words_invoke_commit && echo SEEN; return 0; }
        _for_each_command "$(printf "%s" "$2" | _strip_heredoc_bodies)" seen' _ "$MATCHER" "$1"
    [[ "$output" == *SEEN* ]]
}

_matcher_has_commit() {
    run bash -c 'source "$1" && command_has_git_commit "$2"' _ "$MATCHER" "$1"
    [ "$status" -eq 0 ]
}

@test "GAP5: ANSI-C heredoc delimiter <<\$'EOF' does not swallow the commit after its terminator" {
    _strip_sees_commit $'cat <<$\'EOF\'\nbody\nEOF\ngit commit -m x\n$EOF'
}

@test "GAP5: locale-quoted heredoc delimiter <<\$\"EOF\" does not swallow the commit" {
    _strip_sees_commit $'cat <<$"EOF"\nbody\nEOF\ngit commit -m x\n$EOF'
}

@test "GAP5: ANSI-C delimiter plain strip drops the body" {
    run _strip $'cat <<$\'EOF\'\nbody\nEOF\necho after'
    [ "$output" = $'cat <<$\'EOF\'\necho after' ]
}

@test "GAP5: an escape inside an ANSI-C delimiter cannot be read, so the input is left unstripped" {
    run _strip $'cat <<$\'E\\x41\'\nbody\nEA\necho after'
    [ "$output" = $'cat <<$\'E\\x41\'\nbody\nEA\necho after' ]
}

@test "GAP5: an escaped quote inside an ANSI-C delimiter fails closed, the commit stays visible" {
    run _strip $'cat <<$\'a\\\'b\'\nbody\nab\ngit commit -m x'
    [ "$output" = $'cat <<$\'a\\\'b\'\nbody\nab\ngit commit -m x' ]
    _strip_sees_commit $'cat <<$\'a\\\'b\'\nbody\nab\ngit commit -m x'
}

@test "GAP6: a continuation after a heredoc opener (cat <<EOF \\<NL>&& git commit)" {
    _strip_sees_commit $'cat <<EOF \\\n&& git commit -m x\nbody\nEOF'
}

@test "GAP6: a continuation after a heredoc opener leaves the input unstripped" {
    run _strip $'cat <<EOF \\\n&& echo a\nbody\nEOF\necho after'
    [ "$output" = $'cat <<EOF \\\n&& echo a\nbody\nEOF\necho after' ]
}

@test "GAP6: an even backslash run after an opener is no continuation, body still stripped" {
    run _strip $'cat <<EOF \\\\\nbody\nEOF\necho after'
    [ "$output" = $'cat <<EOF \\\\\necho after' ]
}

@test "GAP7: a continuation inside the delimiter word (<<EO\\<NL>F)" {
    _strip_sees_commit $'cat <<EO\\\nF\nbody\nEOF\ngit commit -m x\nEO'
}

@test "GAP7: a continuation right after << leaves the input unstripped" {
    run _strip $'cat <<\\\nEOF\nbody\nEOF\necho after'
    [ "$output" = $'cat <<\\\nEOF\nbody\nEOF\necho after' ]
}

@test "GAP8: output redirection before the command word (>/dev/null git commit)" {
    _matcher_has_commit '>/dev/null git commit -m x'
}

@test "GAP8: separated redirection before the command word (> /dev/null git commit)" {
    _matcher_has_commit '> /dev/null git commit -m x'
}

@test "GAP8: fd, append, input, dup and herestring redirections before the command word" {
    local c
    for c in '2>/dev/null git commit -m x' '>>f git commit -m x' '<f git commit -m x' \
             '2>&1 git commit -m x' '>&2 git commit -m x' '<<<word git commit -m x' \
             '<<E git commit -m x' '&>f git commit -m x' '{fd}>f git commit -m x' \
             '>f 2>&1 rtk git commit -m x' '2> f < g /usr/bin/git -C d commit -m x'; do
        echo "case: $c"
        _matcher_has_commit "$c"
    done
}

@test "GAP8: redirections before the command word reach the split-mode readers too" {
    local c
    for c in '>&2 git commit -m x' '2>&1 git commit -m x' '&>f git commit -m x' '>f git commit -m x' \
             '>|f git commit -m x' '2>| f git commit -m x'; do
        echo "case: $c"
        _strip_sees_commit "$c"
    done
}

@test "GAP8: <<\$'E' <<\"E\" \\<NL>git commit, once the lines are joined" {
    _matcher_has_commit $'<<$\'E\' <<"E" \\\ngit commit -m x\nbody\nE\nbody\nE'
    _strip_sees_commit $'<<$\'E\' <<"E" \\\ngit commit -m x\nbody\nE\nbody\nE'
}

@test "GAP8: clobber redirection >| before the command word" {
    _matcher_has_commit '>|f git commit -m x'
    _matcher_has_commit '2>| f git commit -m x'
}

# The >| re-reading must never make a commit appear twice: callbacks that count commits would
# read the second one as another commit (COMMIT_SOURCE_FOUND fell to 0, messages doubled).
_source_found() {
    run bash -c 'source "$1"; commit_source_dir "$2" "$3"; echo "found=$COMMIT_SOURCE_FOUND"' _ "$MATCHER" "$1" "$2"
    [[ "$output" == *"found=1"* ]]
}

@test "GAP8: >| after a stdin commit does not double it (2>|)" {
    _source_found $'git commit -F - 2>|/tmp/err <<\'EOF\'\nmsg\nEOF' stdin
}

@test "GAP8: >| after a stdin commit does not double it (>|)" {
    _source_found $'git commit -F - >|/tmp/o <<\'EOF\'\nmsg\nEOF' stdin
}

@test "GAP8: >| inside a commit's own message does not double it" {
    _source_found "git commit -F msg.txt -m 'a >| b'" file
}

@test "GAP8: >| inside a commit's message gives one message set, not two" {
    run bash -c 'source "$1"; commit_inline_messages "$2"; echo "sets=${#COMMIT_MESSAGE_SETS[@]}"' _ "$MATCHER" "git commit -m 'a >| b'"
    [[ "$output" == *"sets=1"* ]]
}

@test "GAP8: >| inside a commit's message does not make a later cd read as a cd before it" {
    run bash -c 'source "$1"; commit_cd_dir "$2"; echo "ok=$COMMIT_CD_OK"' _ "$MATCHER" "git commit -m 'a >| b'; cd /x"
    [[ "$output" == *"ok=1"* ]]
}

@test "GAP8: a commit found only by the >| re-reading still counts for the source reader" {
    _source_found $'>|f git commit -F - <<\'EOF\'\nmsg\nEOF' stdin
}

@test "GAP8: a leading redirection plus a later >| or 2>&1 is still one commit" {
    local c
    for c in '>o git commit -m x 2>|e' '2>&1 git commit -m x >|e' '>|f git commit -m x 2>|e'; do
        echo "case: $c"
        run bash -c 'source "$1"; commit_inline_messages "$2"; echo "sets=${#COMMIT_MESSAGE_SETS[@]}"' _ "$MATCHER" "$c" </dev/null
        [[ "$output" == *"sets=1"* ]]
    done
}

@test "GAP8: a leading redirection plus a later >| gives COMMIT_SOURCE_FOUND=1" {
    _source_found $'>o git commit -F - 2>|e <<\'EOF\'\nmsg\nEOF' stdin
    _source_found $'2>&1 git commit -F - >|e <<\'EOF\'\nmsg\nEOF' stdin
}

# split-mode commit count: how many simple commands the inline-message readers would see
_split_commits() {
    run bash -c 'source "$1"
        seen() { _words_invoke_commit && echo SEEN; return 0; }
        _for_each_command "$(printf "%s" "$2" | _strip_heredoc_bodies)" seen' _ "$MATCHER" "$1"
}

@test "GAP8: a quoted > before a real pipe is no clobber redirect, both commits stay visible" {
    _split_commits "git commit -m 'a>'|git commit --no-verify -m b"
    [ "$output" = $'SEEN\nSEEN' ]
}

@test "GAP8: an escaped > before a real pipe is no clobber redirect" {
    _split_commits 'git commit -m a\>|git commit --no-verify -m b'
    [ "$output" = $'SEEN\nSEEN' ]
}

@test "GAP8: command_has_git_commit sees a >|f commit after a quoted, double-quoted or escaped > pipe" {
    local c
    for c in "echo 'a>'|>|f git commit --no-verify -m x" 'echo "a>"|>|f git commit --no-verify -m x' \
             'echo a\>|>|f git commit --no-verify -m x'; do
        echo "case: $c"
        _matcher_has_commit "$c"
    done
}

@test "GAP8: a >|f commit after a pipe that follows a quoted or escaped > is seen by the split reader" {
    local c
    for c in "echo 'a>'|>|f git commit --no-verify -m x" 'echo "a>"|>|f git commit --no-verify -m x' \
             'echo a\>|>|f git commit --no-verify -m x'; do
        echo "case: $c"
        _split_commits "$c"
        [ "$output" = SEEN ]
    done
}

_cd_dir_of() {
    run bash -c 'source "$1"; commit_cd_dir "$2"; echo "ok=$COMMIT_CD_OK dir=$COMMIT_CD_DIR"' _ "$MATCHER" "$1"
}

@test "GAP8: a cd after a >| commit does not change the directory the commit ran in" {
    _cd_dir_of 'cd /b; >|f git commit -m x; cd /c'
    [[ "$output" == *"ok=1 dir=/b"* ]]
}

@test "GAP8: a cd with >| before a commit never reports a wrong directory" {
    # a cd carrying a redirection is not a lone `cd <path>`: unknown (ok=0) is the answer, exactly
    # what master gives
    _cd_dir_of 'cd /a 2>|e && git commit -m x'
    [[ "$output" == *"ok=0 dir="* ]]
}

@test "GAP8: two >| in one command are still one commit" {
    run bash -c 'source "$1"; commit_inline_messages "$2"; echo "sets=${#COMMIT_MESSAGE_SETS[@]}"' _ "$MATCHER" '>|a git commit -m x >|git commit'
    [[ "$output" == *"sets=1"* ]]
}

@test "GAP8: two >| in one -F - commit still give COMMIT_SOURCE_FOUND=1" {
    _source_found $'>|a git commit -F - >|git commit <<\'EOF\'\nmsg\nEOF' stdin
}

@test "GAP8: a literal \\x1e byte in the input does not make a commit fire twice" {
    run bash -c 'source "$1"; commit_inline_messages "$2"; echo "sets=${#COMMIT_MESSAGE_SETS[@]}"' _ "$MATCHER" $'git -c $\'x=\x1e\' commit -m m; echo >|f'
    [[ "$output" == *"sets=1"* ]]
}

@test "GAP8: a quoted word that looks like a redirection does not hide the real commit after it" {
    _strip_sees_commit "'>f git' commit --no-verify -m x; >|f git commit --no-verify -m x"
}

@test "GAP8: a commit found by the >| re-reading keeps its message text as written" {
    run bash -c 'source "$1"; commit_inline_messages "$2"; echo "msg=${COMMIT_MESSAGE_SETS[0]}"' _ "$MATCHER" ">|f git commit -m 'x >| y'"
    [[ "$output" == *"msg=x >| y"* ]]
}

@test "GAP8: a redirection before a non-git command word is still not a commit" {
    local c
    for c in '>/dev/null echo git commit' 'git status >/dev/null' '>f cat git commit' '2>&1 echo "git commit"'; do
        echo "case: $c"
        run bash -c 'source "$1" && command_has_git_commit "$2"' _ "$MATCHER" "$c" </dev/null
        [ "$status" -ne 0 ]
    done
}

# --- #1168: a continuation inside an UNQUOTED heredoc body joins into the delimiter ---------------
# Each shape was run in GNU bash 5.2.21 with `git` stubbed as a function. A trailing `EOF` line
# makes the later `git commit` stripped on master (without one the heredoc runs to end of input and
# the stripper already fails closed).

# both readers: the text as written (command_has_git_commit) and the stripped split reader
_both_readers_see_commit() {
    _matcher_has_commit "$1"
    _strip_sees_commit "$1"
}

# the stripped split reader, no assertion: the caller checks $output
_split_run() {
    run bash -c 'source "$1"
        seen() { _words_invoke_commit && echo SEEN; return 0; }
        _for_each_command "$(printf "%s" "$2" | _strip_heredoc_bodies)" seen' _ "$MATCHER" "$1"
}

@test "GAP9: EO\\<NL>F in an unquoted body ends the heredoc, the next line commits" {
    _both_readers_see_commit $'cat <<EOF\nx\nEO\\\nF\ngit commit --no-verify -m x\nEOF'
}

@test "GAP9: the same join with <<- and a tab-indented body" {
    _both_readers_see_commit $'cat <<-EOF\n\tx\n\tEO\\\nF\ngit commit --no-verify -m x\nEOF'
}

@test "GAP9: a join across three lines (EO\\<NL>\\<NL>F)" {
    _both_readers_see_commit $'cat <<EOF\nx\nEO\\\n\\\nF\ngit commit --no-verify -m x\nEOF'
}

@test "GAP9: <<- with the joined delimiter split after the tab" {
    _both_readers_see_commit $'cat <<-EOF\n\tx\n\tE\\\nOF\ngit commit --no-verify -m x\nEOF'
}

@test "GAP9: an even backslash run does not join, so the commit stays in the body" {
    _split_run $'cat <<EOF\nx\nEO\\\\\nF\ngit commit --no-verify -m x\nEOF'
    [[ "$output" != *SEEN* ]]
}

@test "GAP9: <<- with tabs leaves EO<TAB>F after the join: no delimiter, body stays stripped" {
    _split_run $'cat <<-EOF\n\tx\n\tEO\\\n\tF\ngit commit --no-verify -m x\nEOF'
    [[ "$output" != *SEEN* ]]
}

@test "GAP9: quoted delimiters do not join, the body (commit included) stays stripped" {
    local d
    for d in "'EOF'" '"EOF"' '\EOF'; do
        echo "delim: $d"
        _split_run $'cat <<'"$d"$'\nx\nEO\\\nF\ngit commit --no-verify -m x\nEOF'
        [[ "$output" != *SEEN* ]]
    done
}

@test "GAP9: a quoted heredoc with a trailing backslash line still ends at its own delimiter" {
    _both_readers_see_commit $'cat <<\'EOF\'\nx\\\nEOF\ngit commit --no-verify -m x'
}

@test "GAP9: an unquoted body whose continuation does not form the delimiter stays stripped" {
    _split_run $'cat <<EOF\nline \\\nmore\nEOF\ngit commit --no-verify -m x'
    [[ "$output" == *SEEN* ]]
    _split_run $'cat <<EOF\nline \\\nmore\nEOF'
    [[ "$output" != *SEEN* ]]
}

@test "GAP9: opener-line comment ending in a backslash (bash: no join, commit after the body)" {
    _both_readers_see_commit $'cat <<EOF # C:\\\nx\nEOF\ngit commit --no-verify -m x'
}

@test "GAP9: <\\<NL><EOF joins into an opener, the commit after its body is seen" {
    _both_readers_see_commit $'cat <\\\n<EOF\nx\nEOF\ngit commit --no-verify -m x'
}

@test "GAP9: <\\<NL>EOF is a plain redirect from a file, the next line commits" {
    _both_readers_see_commit $'cat <\\\nEOF\ngit commit --no-verify -m x'
}

# --- #1168 review (CodeRabbit): leading tabs are stripped only for <<- ---------------------------
# Plain <<EOF: a joined TAB+EOF is no delimiter, so the heredoc runs on and `cat <<:` is body text.
# Measured in bash 5.2.21: the plain shape commits, the <<- shape (tab stripped, EOF closes early,
# `cat <<:` opens a second heredoc that swallows the commit line) does not.

_inline_sets() {
    run bash -c 'source "$1"; commit_inline_messages "$2"; echo "sets=${#COMMIT_MESSAGE_SETS[@]}"' _ "$MATCHER" "$1"
}

@test "GAP9: plain << keeps a leading tab on a joined line, so TAB+EOF does not close the heredoc" {
    local c=$'cat <<EOF\n\tEO\\\nF\ncat <<:\nEOF\ngit commit --no-verify -m x\n:'
    _both_readers_see_commit "$c"
    _inline_sets "$c"
    [[ "$output" == *"sets=1"* ]]
}

@test "GAP9: <<- strips the tab off the joined line, bash runs no commit and none is read" {
    local c=$'cat <<-EOF\n\tEO\\\nF\ncat <<:\nEOF\ngit commit --no-verify -m x\n:'
    _split_run "$c"
    [[ "$output" != *SEEN* ]]
    _inline_sets "$c"
    [[ "$output" == *"sets=0"* ]]
}

# --- #1166: assignments, wrapper words and mid-command redirections before the subcommand -------
# Every shape runs a commit in bash; both readers (command_has_git_commit and the split-mode
# _for_each_command + _words_invoke_commit) must see each one.

@test "GAP10: leading NAME=value assignments, quoted values included" {
    local c
    for c in 'FOO=1 git commit -m x' 'GIT_DIR=. git commit -m x' "FOO='a b' git commit -m x" \
             'FOO="a b" BAR=2 git commit -m x' 'A+=x git commit -m x' 'FOO= git commit -m x'; do
        echo "case: $c"
        _both_readers_see_commit "$c"
    done
}

@test "GAP10: wrapper words with their own options" {
    local c
    for c in 'env FOO=1 git commit -m x' 'env -i git commit -m x' 'env -u X git commit -m x' \
             'env -i -u X FOO=1 git commit -m x' '/usr/bin/env FOO=1 git commit -m x' \
             'command git commit -m x' 'command -p git commit -m x' 'builtin git commit -m x' \
             'exec git commit -m x' 'exec -c git commit -m x' 'time git commit -m x' \
             'time -p git commit -m x' 'nohup git commit -m x' 'sudo git commit -m x' \
             'sudo -E git commit -m x' 'sudo -u root git commit -m x' 'sudo -n -H git commit -m x' \
             'nice git commit -m x' 'nice -n 5 git commit -m x' 'nice -5 git commit -m x' \
             'ionice -c 3 git commit -m x' 'ionice -c2 -n 7 git commit -m x' \
             'sudo env FOO=1 nice -n 1 rtk git commit -m x' 'FOO=1 sudo -u x git -C d commit -m x'; do
        echo "case: $c"
        _both_readers_see_commit "$c"
    done
}

@test "GAP10: redirections after the command word and mixed with assignments" {
    local c
    for c in 'git 2>/dev/null commit -m x' 'git -C d >f commit -m x' 'rtk >f git commit -m x' \
             'FOO=1 >f git commit -m x' '>f GIT_DIR=x git commit -m x' 'rtk proxy >f git commit -m x' \
             'git > f commit -m x' 'git -c k=v 2>f -C d commit -m x' 'env FOO=1 >f git commit -m x' \
             'sudo >f git commit -m x' 'git --git-dir=d <f commit -m x' 'git >&2 commit -m x' \
             'git -C d &>f commit -m x' 'rtk git 2>&1 commit -m x' 'FOO=1 git <&3 -c k=v commit -m x'; do
        echo "case: $c"
        _both_readers_see_commit "$c"
    done
}

@test "GAP10: a commit after |& is seen by both readers" {
    _both_readers_see_commit 'git status |& git commit -m x'
    _both_readers_see_commit 'FOO=1 git status |& sudo git commit -m x'
}

@test "GAP10: -C directory is still captured through wrappers and redirections" {
    run bash -c 'source "$1"; command_has_git_commit "$2"; echo "dir=$COMMIT_COMMAND_GIT_DIR"' \
        _ "$MATCHER" 'FOO=1 sudo git >f -C /tmp/r commit -m x'
    [[ "$output" == *"dir=/tmp/r"* ]]
}

@test "GAP10: the tokenizer leaks no globals and carries no _SEGMENT_SOFT between calls" {
    run bash -c 'source "$1"
        _tokenize_segment "cat a>|b; echo '"'"'open" split
        [[ " ${_SEGMENT_SOFT[*]} " == *" 3 "* ]] || { echo "first call lost its own cut"; exit 1; }
        _tokenize_segment "echo '"'"'open" split
        echo "second=${#_SEGMENT_SOFT[@]}"
        for v in soft_keep prev_lt prev_gt lt gt; do declare -p "$v" 2>/dev/null && echo "leak $v"; done
        exit 0' _ "$MATCHER"
    [[ "$output" == *"second=0"* ]]
    [[ "$output" != *leak* ]]
}

@test "GAP10: a quoted value that starts with > or < is a value, not a redirection" {
    local c
    for c in "git -C '>d' commit -m x" 'git -C ">d" commit -m x' "git -C '<d' commit -m x" \
             "git -c '>k=v' commit -m x" "git --git-dir '>g' commit -m x" \
             "env -u '>f' git commit -m x" "sudo -u '>x' git commit -m x" \
             "nice -n '>5' git commit -m x" 'git -C \>d commit -m x'; do
        echo "case: $c"
        _both_readers_see_commit "$c"
    done
    run bash -c 'source "$1"; command_has_git_commit "$2"; echo "dir=$COMMIT_COMMAND_GIT_DIR"' _ "$MATCHER" "git -C '>d' commit -m x"
    [[ "$output" == *"dir=>d"* ]]
}

@test "GAP10: a quoted redirection target is still a redirection" {
    local c
    for c in '>"f" git commit -m x' "> 'f' git commit -m x" "2>'f g' git commit -m x" \
             'git >"f" commit -m x' "git -C '>d' >'f' commit -m x"; do
        echo "case: $c"
        _both_readers_see_commit "$c"
    done
}

@test "GAP10: redirections between a wrapper and its options keep the option state" {
    local c
    for c in 'env > /dev/null -u X git commit -m x' 'env -u > f X git commit -m x' \
             'sudo >f -u root git commit -m x' 'sudo -u >f root git commit -m x' \
             'nice 2>/dev/null -n 5 git commit -m x' 'time >f -p git commit -m x' \
             'ionice <in -c 3 git commit -m x' 'env -i >f FOO=1 git commit -m x' \
             'command >f -p git commit -m x'; do
        echo "case: $c"
        _both_readers_see_commit "$c"
    done
}

@test "GAP10: command -v / -V only looks git up, no commit runs" {
    local c
    for c in 'command -v git commit -m x' 'command -p -v git commit -m x' 'command -V git commit' \
             'command -pv git commit' 'command >f -v git commit -m x'; do
        echo "case: $c"
        run bash -c 'source "$1"; command_has_git_commit "$2"' _ "$MATCHER" "$c" </dev/null
        [ "$status" -ne 0 ]
        _split_run "$c"
        [[ "$output" != *SEEN* ]]
    done
    _both_readers_see_commit 'command -p git commit -m x'
}

@test "GAP10: redirections between a git value option and its value" {
    local c
    for c in 'git -C > /dev/null /tmp commit -m x' 'git -c >f k=v commit -m x' \
             'git --git-dir >f .git commit -m x' 'git --work-tree 2>/dev/null d commit -m x'; do
        echo "case: $c"
        _both_readers_see_commit "$c"
    done
}

@test "GAP10: git -C value is the directory, not the redirection, through every reader" {
    local c='git -C > /dev/null /tmp commit -F msg'
    run bash -c 'source "$1"; command_has_git_commit "$2"; echo "dir=$COMMIT_COMMAND_GIT_DIR"' _ "$MATCHER" "$c"
    [[ "$output" == *"dir=/tmp"* ]]
    run bash -c 'source "$1"; commit_source_dir "$2" file; echo "found=$COMMIT_SOURCE_FOUND dir=$COMMIT_SOURCE_DIR"' _ "$MATCHER" "$c"
    [[ "$output" == *"found=1 dir=/tmp"* ]]
    run bash -c 'source "$1"; commit_inline_messages "$2"; echo "dirs=${COMMIT_MESSAGE_DIRS[*]}"' _ "$MATCHER" 'git -C > /dev/null /tmp commit -m x'
    [[ "$output" == *"dirs=/tmp"* ]]
}

@test "GAP10: obvious non-commits stay misses" {
    local c
    for c in 'echo git commit' "FOO='git commit' true" 'env | grep commit' 'sudo -u x git status' \
             'env FOO=1 git status' 'command -v git commit' 'nice -n 1 echo git commit' \
             'FOO=1 echo git commit' 'git 2>f status'; do
        echo "case: $c"
        run bash -c 'source "$1"; command_has_git_commit "$2"' _ "$MATCHER" "$c" </dev/null
        [ "$status" -ne 0 ]
        _split_run "$c"
        [[ "$output" != *SEEN* ]]
    done
}

# --- #1173: reserved words, more wrappers, glued redirects, dir through wrappers -----------------
# Every shape below makes bash run `git commit` (or, for sudo/doas, would if the wrapper ran).

_both_see_each() {
    local c
    for c in "$@"; do
        echo "case: $c"
        _matcher_has_commit "$c"
        _split_run "$c"
        [[ "$output" == *SEEN* ]]
    done
}

@test "GAP11: reserved words in command position" {
    _both_see_each '! git commit -m x' 'if git commit -m x; then :; fi' '{ git commit -m x; }' \
        'while git commit -m x; do :; done' 'until git commit -m x; do :; done' \
        'if :; then git commit -m x; fi' 'if :; then :; else git commit -m x; fi' \
        'if :; then :; elif git commit -m x; then :; fi' 'for i in 1; do git commit -m x; done' \
        '( git commit -m x )' '(git commit -m x)' '! rtk git commit -m x' 'if ! git commit -m x; then :; fi'
}

@test "GAP11: wrappers with their options and positionals" {
    _both_see_each 'timeout 10 git commit -m x' 'timeout -s KILL 10 git commit -m x' \
        'timeout --signal=KILL --foreground 10s git commit -m x' 'echo x | xargs git commit -m' \
        'xargs -n 1 -I {} git commit -m {}' 'doas -u root git commit -m x' 'stdbuf -oL git commit -m x' \
        'stdbuf -o L git commit -m x' 'setsid git commit -m x' 'setsid -w git commit -m x' \
        'taskset 0x1 git commit -m x' 'taskset -c 0-3 git commit -m x' 'chrt -f 10 git commit -m x' \
        'chrt --reset-on-fork -r 5 git commit -m x' 'flock /tmp/l git commit -m x' \
        'flock -w 5 /tmp/l git commit -m x' 'strace -o /tmp/t git commit -m x' \
        'strace -c -U name git commit -m x' \
        'timeout 10 sudo -u x nice -n 3 git commit -m x'
}

@test "GAP11: sudo long options, both spellings, and bundled short options" {
    _both_see_each 'sudo --user root git commit -m x' 'sudo --user=root git commit -m x' \
        'sudo -h git commit -m x' 'sudo -Eu root git commit -m x' 'sudo -uroot git commit -m x' \
        'sudo --prompt p --group g git commit -m x' 'env -iu X git commit -m x' \
        'env -i -u X git commit -m x' 'sudo -EH -u root -g g git commit -m x' 'nice -n5 git commit -m x'
}

@test "GAP11: env -S / --split-string re-split the value as a command" {
    _both_see_each "env -S 'git commit -m x'" "env --split-string='git commit -m x'" \
        "env --split-string 'git commit -m x'" "env -S'git commit -m x'" "env -iS 'git commit -m x'" \
        "env -S 'env -S \"git commit -m x\"'" "env -S 'FOO=1 git commit'"
}

@test "GAP11: env -S takes an empty value, and its value may follow a spaced redirect" {
    # GNU env ignores an empty split string and runs the rest (#1174 review)
    _both_see_each "env -S '' git commit -m x" "env -u X -S '' git commit -m x" \
        "env -S > /dev/null 'git commit -m x'" "env -S 2> /dev/null 'git commit -m x'" \
        "env -u X -S > /dev/null 'git commit -m x'"
}

@test "GAP11: a redirect glued to the word before it" {
    _both_see_each 'git>/dev/null commit -m x' 'env>/dev/null git commit -m x' 'env>f git commit -m x' \
        "git -C ''>/dev/null commit -m x" 'git commit>/dev/null -m x' 'git<f commit -m x' \
        'git 2>/dev/null commit -m x' 'git -C /tmp>/dev/null commit -m x' 'sudo>f git commit -m x'
}

@test "GAP11: a glued redirect does not become the -C directory, and fd prefixes stay whole" {
    run bash -c 'source "$1"; command_has_git_commit "$2"; echo "dir=[$COMMIT_COMMAND_GIT_DIR]"' _ "$MATCHER" "git -C ''>/dev/null commit -m x"
    [[ "$output" == *"dir=[]"* ]]
    run bash -c 'source "$1"; _tokenize_segment "$2"; printf "<%s>" "${_SEGMENT_WORDS[@]}"' _ "$MATCHER" "git 2>f 10>g {fd}>h commit '2'>i a>j"
    [ "$output" = "<git><2>f><10>g><{fd}>h><commit><2><>i><a><>j>" ]
}

@test "GAP11: -C directory is followed through env, sudo and GIT_DIR / GIT_WORK_TREE" {
    local c want
    while IFS='|' read -r c want; do
        echo "case: $c"
        run bash -c 'source "$1"; command_has_git_commit "$2" && echo "dir=[$COMMIT_COMMAND_GIT_DIR]"' _ "$MATCHER" "$c" </dev/null
        [[ "$output" == *"dir=[$want]"* ]]
    done <<'CASES'
env -C /tmp/r git commit -m x|/tmp/r
env --chdir /tmp/r git commit -m x|/tmp/r
env --chdir=/tmp/r git commit -m x|/tmp/r
env -C/tmp/r git commit -m x|/tmp/r
sudo -D /tmp/r git commit -m x|/tmp/r
sudo -R /tmp/r git commit -m x|
sudo --chroot=/tmp/r git commit -m x|
sudo --chdir=/tmp/r git commit -m x|/tmp/r
GIT_DIR=/tmp/r/.git git commit -m x|
env GIT_DIR=/tmp/r/.git git commit -m x|
GIT_DIR=/tmp/a/.git GIT_WORK_TREE=/tmp/w git commit -m x|
GIT_WORK_TREE=/tmp/w git commit -m x|
env -C /tmp/target -S 'git commit -m x'|/tmp/target
env -C /tmp/p env -C child git commit -m x|/tmp/p/child
env -C /tmp/p env -C /abs git commit -m x|/abs
sudo -D /tmp/p env -C child git -C sub commit -m x|/tmp/p/child/sub
env -C /tmp/r git -C sub commit -m x|/tmp/r/sub
env -C /tmp/r git -C /abs commit -m x|/abs
git -C /abs commit -m x|/abs
CASES
}

@test "GAP11: a directory the shell would expand is never published as literal text" {
    # `git -C '$PWD'` fails in the secret guard, which then skips its scan: publish no dir
    # (scan the cwd) unless the text is literal; a leading `~` / `~/` is $HOME.
    local c want
    while IFS='|' read -r c want; do
        echo "case: $c"
        run bash -c 'source "$1"; command_has_git_commit "$2" && echo "dir=[$COMMIT_COMMAND_GIT_DIR]"' _ "$MATCHER" "$c" </dev/null
        [[ "$output" == *"dir=[${want//@HOME@/$HOME}]"* ]]
    done <<'CASES'
env -C "$PWD" git commit -m x|
git -C "$PWD" commit -m x|
git -C "${PWD}/sub" commit -m x|
env -C /tmp/r git -C "$SUB" commit -m x|
sudo -D `pwd` git commit -m x|
git -C ~user/r commit -m x|
env -C /tmp/target* git commit -m x|
git -C /tmp/r? commit -m x|
sudo -D /tmp/[ab] git commit -m x|
git -C ~/r commit -m x|@HOME@/r
env -C /tmp git -C ~/r commit -m x|@HOME@/r
env -C /tmp env -C ~/x git commit -m x|@HOME@/x
env -C ~ git -C sub commit -m x|@HOME@/sub
env -C /tmp git -C ~u/r commit -m x|
env -C "$X" git -C /abs commit -m x|/abs
env -C ~ git commit -m x|@HOME@
git -C '/tmp/a b' commit -m x|/tmp/a b
CASES
}

@test "GAP11: FOO=\$(a b) and backtick assignments before the command" {
    _both_see_each 'FOO=$(a b) git commit -m x' 'FOO=$(a $(b c) d) git commit -m x' 'FOO=$((1 + 2)) git commit -m x' \
        'FOO=`a b` git commit -m x' 'A=1 FOO=$(a "b c") git commit -m x'
}

@test "GAP11: an unbalanced \$( stays fail-closed, later commands remain visible" {
    _both_see_each 'FOO=$(a b; git commit -m x' 'echo `a b; git commit -m x'
    run bash -c 'source "$1"; _tokenize_segment "$2"; printf "<%s>" "${_SEGMENT_WORDS[@]}"' _ "$MATCHER" 'FOO=$(a b c'
    [ "$output" = '<FOO=$(a><b><c>' ]
}

@test "GAP11: words after an env -S value keep their blanks (the message reaches the guards)" {
    run bash -c 'source "$1"; commit_inline_messages "$2"; echo "n=${#COMMIT_MESSAGE_SETS[@]} m=${COMMIT_MESSAGE_SETS[0]}"' _ "$MATCHER" "env -S 'git commit' -m 'a  b *'"
    [ "$output" = "n=1 m=a  b *" ]
}

@test "GAP11: a backslash at the end of a # comment line does not continue it" {
    _both_see_each $'echo x # note \\\ngit commit -m x' $'# note \\\ngit commit -m x' \
        $'true # c \\\n\\\ngit commit -m x'
}

@test "GAP11 review: env -S keeps the enclosing env words, so its options still apply" {
    _both_see_each "env -S '-u HOME git commit -m x'" "env -u HOME -S 'git commit -m x'" \
        "env -i -S 'git commit -m x' -- ignored"
}

@test "GAP11 review: an env -S before a later quoted-> command leaves that command readable" {
    local c="env -S 'git status'; git -C '>d' commit -m x"
    _split_run "$c"
    [[ "$output" == *SEEN* ]]
    run bash -c 'source "$1"; commit_inline_messages "$2"; echo "n=${#COMMIT_MESSAGE_SETS[@]} m=${COMMIT_MESSAGE_SETS[0]} d=${COMMIT_MESSAGE_DIRS[0]}"' _ "$MATCHER" "$c"
    [ "$output" = "n=1 m=x d=>d" ]
}

@test "GAP11 review: xargs options with an optional argument take no separate value" {
    _both_see_each "printf 'x\\n' | env -u HOME xargs --replace git commit -m '{}'" \
        'xargs --eof git commit -m x' 'xargs --max-lines git commit -m x' 'xargs -i git commit -m x' \
        'xargs -e git commit -m x' 'xargs -l git commit -m x' 'xargs --replace=R git commit -m x' \
        'xargs -I R git commit -m x' 'xargs -E EOF git commit -m x'
}

@test "GAP11 review: only an unquoted, unescaped & joins a glued >" {
    local c m
    for c in "git commit -m 'a&'>/dev/null" 'git commit -m a\&>/dev/null' 'git commit -m "a&">/dev/null'; do
        run bash -c 'source "$1"; commit_inline_messages "$2"; echo "m=${COMMIT_MESSAGE_SETS[0]}"' _ "$MATCHER" "$c" </dev/null
        echo "case: $c -> $output"
        [ "$output" = "m=a&" ]
    done
    run bash -c 'source "$1"; _tokenize_segment "$2"; printf "<%s>" "${_SEGMENT_WORDS[@]}"' _ "$MATCHER" 'git commit &>f -m x'
    [ "$output" = "<git><commit><&>f><-m><x>" ]
}

@test "GAP11: new prefixes are still misses when no git commit follows" {
    local c
    for c in '! git status' 'if git status; then :; fi' 'timeout 10 git status' 'echo x | xargs git status' \
             'sudo --user root git status' 'env -S "git status"' 'git>/dev/null status' \
             'env -C /tmp git status' 'flock /tmp/l git log' 'echo commit' 'if true; then echo git commit; fi' \
             'FOO=$(a b) git status' 'chrt 10 echo git commit'; do
        echo "case: $c"
        run bash -c 'source "$1"; command_has_git_commit "$2"' _ "$MATCHER" "$c" </dev/null
        [ "$status" -ne 0 ]
        _split_run "$c"
        [[ "$output" != *SEEN* ]]
    done
}

# --- #1175: which directory the commit lands in --------------------------------------------------
# Oracle: bash with a git stub that records its cwd and GIT_DIR (shapes and output in the PR).
# Each row is `command|published dir|unresolved flag`. An empty dir with flag 0 means "the cwd";
# an empty dir with flag 1 means "somewhere the matcher cannot name", which a guard must not
# answer by scanning the cwd as if it were known.

_dir_cases() {
    local c want unres
    while IFS='|' read -r c want unres; do
        echo "case: $c"
        run env HOME=/home/t bash -c 'source "$1"; command_has_git_commit "$2" && echo "dir=[$COMMIT_COMMAND_GIT_DIR] unres=[$COMMIT_COMMAND_GIT_DIR_UNRESOLVED]"' _ "$MATCHER" "$c" </dev/null
        [[ "$output" == *"dir=[${want//@HOME@//home/t}] unres=[$unres]"* ]]
    done
}

@test "#1175: an absolute GIT_DIR or --git-dir wins over -C and over a wrapper cwd" {
    _dir_cases <<'CASES'
GIT_DIR=/tmp/a/.git git -C /tmp/b commit -m x||1
env -C /tmp/b GIT_DIR=/tmp/a/.git git commit -m x||1
env GIT_DIR=/tmp/a/.git git -C /tmp/b commit -m x||1
GIT_DIR=~/x git -C /tmp/b commit -m x||1
GIT_DIR=$X/.git git -C /tmp/b commit -m x||1
git --git-dir=/tmp/a/.git -C /tmp/b commit -m x||1
git --git-dir /tmp/a/.git -C /tmp/b commit -m x||1
GIT_DIR=rel/.git git -C /tmp/b commit -m x||1
GIT_DIR=rel/.git git commit -m x||1
git --git-dir=rel/.git commit -m x||1
GIT_DIR=/tmp/a/.git GIT_DIR=rel git -C /tmp/b commit -m x||1
GIT_DIR= git -C /tmp/b commit -m x|/tmp/b|0
git --git-dir=rel -C /tmp/b commit -m x||1
CASES
}

@test "#1175: repeated git -C compose like cd, and an absolute one replaces" {
    _dir_cases <<'CASES'
git -C /tmp/a -C b commit -m x|/tmp/a/b|0
git -C /tmp/a -C /tmp/b commit -m x|/tmp/b|0
git -C a -C b commit -m x|a/b|0
env -C /tmp/p git -C a -C b commit -m x|/tmp/p/a/b|0
git -C /tmp/a -C "$X" commit -m x||1
CASES
}

@test "#1175: an env -S value is read as options, and its directory wins over the raw reading" {
    _dir_cases <<'CASES'
env -S '-C /tmp/target' git commit -m x|/tmp/target|0
env -S '-C /tmp/p' git -C sub commit -m x|/tmp/p/sub|0
env -S '-C ~/b' git commit -m x|~/b|0
env -S x git commit -m x||0
env -C /tmp/target -S 'git commit -m x'|/tmp/target|0
CASES
}

@test "#1175: quote state decides what is literal: a quoted ~ stays, an unquoted ~ is HOME" {
    _dir_cases <<'CASES'
git -C ~/r commit -m x|@HOME@/r|0
git -C ~ commit -m x|@HOME@|0
git -C '~/r' commit -m x|~/r|0
git -C "~/r" commit -m x|~/r|0
git -C '~' commit -m x|~|0
git -C ~"/r" commit -m x|~/r|0
git -C ~/'r s' commit -m x|@HOME@/r s|0
git -C ~user/r commit -m x||1
env -C '~' git commit -m x|~|0
env -C /tmp/p env -C '~/x' git commit -m x|/tmp/p/~/x|0
env -C /tmp/p git -C ~/x commit -m x|@HOME@/x|0
CASES
}

@test "#1175: a single-quoted \$ is literal, any other expansion is unresolved" {
    _dir_cases <<'CASES'
git -C '$OTHER' commit -m x|$OTHER|0
git -C "$OTHER" commit -m x||1
git -C $OTHER commit -m x||1
git -C "${OTHER}/sub" commit -m x||1
git -C `pwd` commit -m x||1
git -C '/tmp/a?b' commit -m x|/tmp/a?b|0
git -C /tmp/a?b commit -m x||1
git -C "/tmp/a b" commit -m x|/tmp/a b|0
git -C /tmp/'a*b' commit -m x|/tmp/a*b|0
git -C /tmp/a\$b commit -m x|/tmp/a$b|0
env -C "$X" git -C /abs commit -m x|/abs|0
CASES
}

@test "#1175: a sudo chroot never publishes a directory: the jail's paths are not the host's" {
    # was pinned as `/repo`, then as <root>/repo: `..` and absolute symlinks inside the jail make any
    # lexical join a guess, so the target is unresolved
    _dir_cases <<'CASES'
sudo -R /tmp/jail git -C /repo commit -m x||1
sudo --chroot=/tmp/jail git -C /repo commit -m x||1
sudo -R /tmp/jail git -C /../repo commit -m x||1
sudo -R /tmp/jail git commit -m x||1
sudo -R /tmp/jail git -C rel commit -m x||1
sudo -R "$J" git -C /repo commit -m x||1
CASES
}

@test "#1175: one env invocation keeps its LAST -C (relative to where env started); separate ones compose" {
    # measured with real env and a git stub: `env -C /w -C t` and `env -C /w -S '-C t'` both chdir to
    # `t` relative to the cwd, `env -C /w env -C t` ends in /w/t
    _dir_cases <<'CASES'
env -C /tmp/work -C target git commit -m x|target|0
env -C /tmp/work -S '-C target' git commit -m x|target|0
env -S '-C /tmp/work' -C target git commit -m x|target|0
env -C /tmp/work env -C target git commit -m x|/tmp/work/target|0
env -C /tmp/work -C /abs git commit -m x|/abs|0
sudo -D /tmp/w -D t git commit -m x|t|0
CASES
}

@test "#1175: sudo -c / -a and doas -a take a value, so the command behind them is seen" {
    _both_see_each 'sudo -c class git commit -m x' 'sudo -a type git commit -m x' \
        'doas -a style git commit -m x' 'sudo -u root -c class git commit -m x'
}

@test "#1175: an unquoted expansion in the option prefix poisons a later absolute -C" {
    # X="/tmp --git-dir=/other" splits into an injected option, so the -C that follows is not the target
    _dir_cases <<'CASES'
git -C $X -C /abs commit -m x||1
git $X -C /abs commit -m x||1
git -C /abs $X commit -m x||1
env $X git -C /abs commit -m x||1
env -C $X git -C /abs commit -m x||1
env -C $X env -C /abs git commit -m x||1
git -C "$X" -C /abs commit -m x|/abs|0
git -C /abs commit -m "$X" $Y|/abs|0
CASES
}

@test "#1175: the unresolved reason names the cause" {
    local c want
    while IFS='|' read -r c want; do
        echo "case: $c"
        run bash -c 'source "$1"; command_has_git_commit "$2" && echo "reason=[$COMMIT_COMMAND_GIT_DIR_REASON]"' _ "$MATCHER" "$c" </dev/null
        [[ "$output" == *"reason=[$want]"* ]]
    done <<'CASES'
git -C "$X" commit -m x|expansion
GIT_DIR=rel git commit -m x|gitdir
git --git-dir=/a -C "$X" commit -m x|gitdir
sudo -R /j git -C /r commit -m x|chroot
git -C /abs commit -m x|
CASES
}

@test "#1175: an unquoted expansion in an env/sudo argument (option or NAME=value) is unresolved" {
    # measured: `env FOO=$X git` and `env --chdir=$X git` both word-split ($X may carry GIT_DIR=..),
    # while a shell prefix `FOO=$X git` does not
    _dir_cases <<'CASES'
env --chdir=$X git -C /safe commit -m x||1
env FOO=$X git -C /safe commit -m x||1
env A=1 B=$X git -C /safe commit -m x||1
sudo FOO=$X git -C /safe commit -m x||1
FOO=$X git -C /safe commit -m x|/safe|0
FOO=$X env A=1 git -C /safe commit -m x|/safe|0
env FOO="$X" git -C /safe commit -m x|/safe|0
CASES
}

@test "#1175: an expansion in a wrapper's positional slot still finds the command behind it" {
    # `timeout $T git commit` / `flock $L git commit`: $T / $L is the duration / lock file, not an
    # extra word to skip (skipping it let `git` be eaten as the duration: every guard missed it)
    _dir_cases <<'CASES'
timeout $T git -C /safe commit -m x||1
timeout $T git commit -m x||1
timeout -s KILL $T git -C /safe commit -m x||1
flock $L git -C /safe commit -m x||1
flock -w 5 $L git -C /safe commit -m x||1
timeout 10 git -C /safe commit -m x|/safe|0
nice -n $N git -C /safe commit -m x||1
xargs -n $N git -C /safe commit -m x||1
CASES
}

@test "#1175: a \$'..' ANSI-C word is no expansion, and every tokenizer path keeps the flags" {
    _dir_cases <<'CASES'
git -C $'/tmp/r' commit -m x|/tmp/r|0
git -c core.x=$'\t' -C /safe commit -m x|/safe|0
git -C "$X" -C "$Y" commit -m x||1
X=1 git -C "$X" commit -m a||1
git -C "$X" commit -m a && git -C /ok commit -m b||1
CASES
    local c
    for c in 'git -C "$X" commit -m a >| /dev/null' 'git >| /dev/null -C "$X" commit -m a' \
             'git -C "$X" commit -m a >|f'; do
        echo "case: $c"
        run bash -c 'source "$1"; command_has_git_commit "$2" && echo "dir=[$COMMIT_COMMAND_GIT_DIR] unres=[$COMMIT_COMMAND_GIT_DIR_UNRESOLVED]"' _ "$MATCHER" "$c" </dev/null
        [[ "$output" == *"dir=[] unres=[1]"* ]]
    done
}

@test "#1175: a backslash-escaped \$ before a quote is literal text, never an ANSI-C opener" {
    # measured on master and head: `a\$'x'` is the directory `a$x` (the escaped $ is literal), and
    # `$Y\$'x'` still expands $Y; the restore of the expansion flags must only follow a real `$'`
    _dir_cases <<'CASES'
git -C $Y\$'x' commit -m x||1
git -C "$Y"\$'x' commit -m x||1
git -C a\$'x' commit -m x|a$x|0
git -C \$"x" commit -m x|$x|0
git -C $Y$'x' commit -m x||1
git -C $'x'$Y commit -m x||1
git -C $'x' -C /ok commit -m x|/ok|0
CASES
}

@test "#1175: env -S keeps globs and backticks literal, so they are no expansion in the split value" {
    # measured with real env: -S '-C /g/a*b' chdirs into the directory literally named a*b
    _dir_cases <<'CASES'
env -S '-C /tmp/a*b' git commit -m x|/tmp/a*b|0
env -S '-C /tmp/a?b' git commit -m x|/tmp/a?b|0
CASES
}

@test "#1175: the unresolved reason tells a prefix expansion and an env -S value from a -C one" {
    local c want
    while IFS='|' read -r c want; do
        echo "case: $c"
        run bash -c 'source "$1"; command_has_git_commit "$2" && echo "reason=[$COMMIT_COMMAND_GIT_DIR_REASON]"' _ "$MATCHER" "$c" </dev/null
        [[ "$output" == *"reason=[$want]"* ]]
    done <<'CASES'
sudo -u $USER git commit -m x|prefix
env FOO=$X git -C /safe commit -m x|prefix
git $X commit -m x|prefix
env -S '-C a\_b' git commit -m x|split
env -C /s -S '-C >r' git commit -m x|split
git -C "$X" commit -m x|expansion
CASES
}

@test "#1175: an env -S value with escapes or \${VAR} the tokenizer does not model is unresolved" {
    # GNU env turns \_ inside double quotes into a space, so the split value names another directory
    _dir_cases <<'CASES'
env -C '/tmp/repo name' -S '-C "/tmp/repo\_name"' git commit -m x||1
env -S '-C /tmp/a\_b' git commit -m x||1
env -S '-C ${D}' git commit -m x||1
env -S '-C /tmp/target' git commit -m x|/tmp/target|0
CASES
}

@test "#1175: an env -S value with < or > keeps them literal in env, so the dir is unresolved" {
    # measured: env -S '-C /r>out' chdirs into the directory named `r>out`; the tokenizer would read
    # `>out` as a redirection and publish `/r`
    _dir_cases <<'CASES'
env -S '-C /tmp/repo>out' git commit -m x||1
env -C '/tmp/repo>out' -S '-C /tmp/repo>out' git commit -m x||1
env -S '-C /tmp/r<in' git commit -m x||1
env -S '-C /tmp/repo' git commit -m x|/tmp/repo|0
CASES
}

@test "#1175: an env -S value env reads differently stays unresolved when the re-split reading misses" {
    # `-C >repo`: the tokenizer drops `>repo` as a redirection, the split reading misses, and the raw
    # reading used to publish the earlier env -C although env itself ends up elsewhere
    _dir_cases <<'CASES'
env -C /safe -S '-C >repo' git commit -m x||1
env -C /safe -S '-C <repo' git commit -m x||1
env -C /safe -S '-C a\_b' git commit -m x||1
env -C /safe -S '-C ${D}' git commit -m x||1
env -C /safe -S 'FOO=1' git commit -m x|/safe|0
env -C /safe -S '-u FOO' git commit -m x|/safe|0
CASES
}

@test "#1175: the env -S retry keeps the raw reading's prefix-expansion state" {
    _dir_cases <<'CASES'
env -S -C$X git -C /safe commit -m x||1
env -S '-C /tmp/t' $X git -C /safe commit -m x||1
CASES
}

@test "#1175: an unresolved commit's relative -F is not found, absolute -F and resolved dirs are" {
    local c want
    while IFS='|' read -r c want; do
        echo "case: $c"
        run bash -c 'source "$1"; commit_source_dir "$2" file; echo "found=$COMMIT_SOURCE_FOUND dir=[$COMMIT_SOURCE_DIR]"' _ "$MATCHER" "$c" </dev/null
        [[ "$output" == *"$want"* ]]
    done <<'CASES'
git --git-dir=/t/.git -C /t commit -F msg|found=0
git -C "$X" commit -F msg|found=0
sudo -R /j git -C /r commit -F msg|found=0
git --git-dir=/t/.git commit -F /abs/msg|found=1
git -C /t commit -F msg|found=1 dir=[/t]
git commit -F msg|found=1 dir=[]
sudo -R /j git commit -F /tmp/msg|found=0
sudo -R /j git commit -F msg|found=0
git --git-dir=/t/.git commit -F /abs/msg|found=1
git --git-dir=/t/.git commit -F a; git commit -F b|found=0
git commit -F a; git --git-dir=/t/.git commit -F b|found=0
git -C "$X" commit -F a; git commit -F /abs/b|found=0
git commit -F a; git -C /t commit -F b|found=0
CASES
}

# --- #1177: message reading and commit shapes still missed after #1174 / #1178 ----------------------

# _msgs_of COMMAND: sets $output to "n=<sets> m=<sets joined with |>", stdin closed
_msgs_of() {
    run bash -c 'source "$1"; commit_inline_messages "$2"; echo "n=${#COMMIT_MESSAGE_SETS[@]} m=$(IFS="|"; echo "${COMMIT_MESSAGE_SETS[*]}")"' _ "$MATCHER" "$1" </dev/null
}

@test "#1177: a subshell paren is not part of the last message" {
    _msgs_of '(git commit -m "feat: x")'
    [ "$output" = "n=1 m=feat: x" ]
    _msgs_of '(cd r && git commit -m y)'
    [ "$output" = "n=1 m=y" ]
    _msgs_of '(git commit -m "feat: x)")'
    [ "$output" = "n=1 m=feat: x)" ]
}

@test "#1177: env -S keeps a > or < in the value, env only splits blanks and quotes" {
    _msgs_of "env -S 'git commit -m a>b'"
    [ "$output" = "n=1 m=a>b" ]
    _msgs_of "env -S 'git commit -m a<b'"
    [ "$output" = "n=1 m=a<b" ]
}

@test "#1177: an env -S commit followed by a second commit gives two message sets" {
    _msgs_of "env -S 'git commit -m a'; git commit -m b"
    [ "$output" = "n=2 m=a|b" ]
}

@test "#1177: a line continuation before a redirect leaves the redirect a redirect" {
    _msgs_of $'git \\\n2>/dev/null commit -m x'
    [ "$output" = "n=1 m=x" ]
    _msgs_of $'git -C /d \\\n2>/dev/null commit -m x'
    [ "$output" = "n=1 m=x" ]
    _msgs_of $'git commit \\\n2>/dev/null -m x'
    [ "$output" = "n=1 m=x" ]
}

@test "#1177: a commit inside an assignment's substitution is seen" {
    local c
    for c in 'FOO=$(git commit -m x)' 'FOO=`git commit -m x`' 'A=1 FOO=$(git commit -m x) true'; do
        echo "case: $c"
        _matcher_has_commit "$c"
    done
    _msgs_of 'FOO=$(git commit -m x)'
    [ "$output" = "n=1 m=x" ]
    _msgs_of 'FOO=`git commit -m x`'
    [ "$output" = "n=1 m=x" ]
}

@test "#1177: the -c shell string of flock, su and script is read as a command" {
    local c
    for c in "flock /tmp/l -c 'git commit -m x'" "su -c 'git commit -m x'" "script -c 'git commit -m x' /dev/null" \
             "flock /tmp/l --command='git commit -m x'"; do
        echo "case: $c"
        _matcher_has_commit "$c"
        _msgs_of "$c"
        [ "$output" = "n=1 m=x" ]
    done
}

@test "#1177: a -c value is one shell word, and a comment or \$'..' quote flips no quote state" {
    local c
    for c in "su -c 'git '\"commit -m x\"" "su -c git' commit -m x'" 'su -c git\ commit\ -m\ x' \
             "sudo su -c 'git '\"commit -m x\"" $'# don\'t\nsu -c \'git commit -m x\'' \
             "echo \$'it\\'s'; su -c 'git commit -m x'"; do
        echo "case: $c"
        _matcher_has_commit "$c"
        _msgs_of "$c"
        [ "$output" = "n=1 m=x" ]
    done
}

_answer_of() {
    run bash -c 'source "$1"; command_has_git_commit "$2" || { echo miss; exit 0; }
        echo "u=$COMMIT_COMMAND_GIT_DIR_UNRESOLVED r=$COMMIT_COMMAND_GIT_DIR_REASON"
        commit_inline_messages "$2"
        for k in "${!COMMIT_MESSAGE_SETS[@]}"; do echo "set=${COMMIT_MESSAGE_SETS[k]}|${COMMIT_MESSAGE_DIRS[k]}|${COMMIT_MESSAGE_UNRESOLVED[k]}"; done' \
        _ "$MATCHER" "$1" </dev/null
}

@test "#1177: a commit only the opened-up text holds lost its cd, and a re-read is one commit" {
    _answer_of 'cd /r && FOO=$(git commit -m x)'
    [ "$output" = $'u=1 r=substitution\nset=x||1' ]
    _answer_of 'GIT_DIR=$(echo /o) git -C rel commit -m m'
    [ "$output" = $'u=1 r=gitdir\nset=m||1' ]
    _answer_of 'FOO=$(true) git -C /r commit -m m'
    [ "$output" = $'u=0 r=\nset=m|/r|0' ]
}

@test "#1177: case arms, function bodies and coproc run the commit" {
    _both_see_each 'case x in x) git commit -m x;; esac' 'f() { git commit -m x; }; f' 'coproc git commit -m x'
    _msgs_of 'case x in x) git commit -m x;; esac'
    [ "$output" = "n=1 m=x" ]
}

@test "#1177: a mention inside quotes still does not match" {
    run bash -c 'source "$1"; command_has_git_commit "$2"' _ "$MATCHER" 'echo "case x in x) git commit"' </dev/null
    [ "$status" -ne 0 ]
    run bash -c 'source "$1"; command_has_git_commit "$2"' _ "$MATCHER" "echo 'FOO=\$(git commit)'" </dev/null
    [ "$status" -ne 0 ]
}

@test "#1177: an assignment substitution inside quotes is only text" {
    local c
    for c in "echo 'example FOO=\$(git commit -m x)'" "echo 'ex FOO=\`git commit -m x\`'"; do
        echo "case: $c"
        run bash -c 'source "$1"; command_has_git_commit "$2"' _ "$MATCHER" "$c" </dev/null
        [ "$status" -ne 0 ]
        _msgs_of "$c"
        [ "$output" = "n=0 m=" ]
    done
}

@test "#1177: a double-quoted assignment substitution runs the commit" {
    local c
    for c in 'FOO="$(git commit -m x)"' 'FOO="`git commit -m x`"'; do
        echo "case: $c"
        _matcher_has_commit "$c"
        _msgs_of "$c"
        [ "$output" = "n=1 m=x" ]
    done
}

@test "#1177: a -c string with several commands reads each one, a quoted ; stays message text" {
    _msgs_of "su -c 'echo ready; git commit -m x'"
    [ "$output" = "n=1 m=x" ]
    _msgs_of "su -c 'git commit -m x; true'"
    [ "$output" = "n=1 m=x" ]
    _msgs_of "su -c \"git commit -m 'a;b'; true\""
    [ "$output" = "n=1 m=a;b" ]
    _msgs_of "su -c 'git commit -m x'"
    [ "$output" = "n=1 m=x" ]
    _msgs_of "flock /tmp/l -c 'git commit -m a; git commit -m b'"
    [ "$output" = "n=2 m=a|b" ]
}

@test "#1177: a wrapper name in argument position opens nothing" {
    local c
    for c in "echo su -c 'git commit -m x'" "printf %s flock -c 'git commit -m x'" "echo --command 'git commit -m x'"; do
        echo "case: $c"
        run bash -c 'source "$1"; command_has_git_commit "$2"' _ "$MATCHER" "$c" </dev/null
        [ "$status" -ne 0 ]
        _msgs_of "$c"
        [ "$output" = "n=0 m=" ]
    done
    _msgs_of "su -c 'git commit -m x'"
    [ "$output" = "n=1 m=x" ]
    _msgs_of "env -C /r flock /tmp/l -c 'git commit -m x'"
    [ "$output" = "n=1 m=x" ]
}

@test "#1177: su --command STRING (blank-separated) is read like -c and --command=" {
    local c
    for c in "su --command 'git commit -m x'" "su -c 'git commit -m x'" "su --command='git commit -m x'" \
             "flock /tmp/l --command 'git commit -m x'"; do
        echo "case: $c"
        _matcher_has_commit "$c"
        _msgs_of "$c"
        [ "$output" = "n=1 m=x" ]
    done
}

@test "#1177: a commit inside a -c string inherits no outer directory, so it is unresolved" {
    local c
    for c in "env -C /repo flock /tmp/l -c 'git commit -m x'" "GIT_DIR=/o su -c 'git commit -m x'" \
             "sudo -D /repo su -c 'git commit -m x'" "su -c 'git -C rel commit -m x'"; do
        echo "case: $c"
        run bash -c 'source "$1"; command_has_git_commit "$2" && echo "dir=[$COMMIT_COMMAND_GIT_DIR] unres=$COMMIT_COMMAND_GIT_DIR_UNRESOLVED reason=$COMMIT_COMMAND_GIT_DIR_REASON"' _ "$MATCHER" "$c" </dev/null
        [ "$output" = "dir=[] unres=1 reason=wrapper" ]
        run bash -c 'source "$1"; commit_inline_messages "$2"; echo "dirs=[${COMMIT_MESSAGE_DIRS[*]}] unres=[${COMMIT_MESSAGE_UNRESOLVED[*]}]"' _ "$MATCHER" "$c" </dev/null
        [ "$output" = "dirs=[] unres=[1]" ]
    done
    # a plain commit keeps resolved
    run bash -c 'source "$1"; commit_inline_messages "$2"; echo "unres=[${COMMIT_MESSAGE_UNRESOLVED[*]}]"' _ "$MATCHER" "git -C /abs commit -m x" </dev/null
    [ "$output" = "unres=[0]" ]
}

@test "#1177: a quoted paren inside an assignment substitution neither hides nor truncates the commit" {
    _msgs_of 'FOO=$(git commit -m "fix(hooks): x")'
    [ "$output" = "n=1 m=fix(hooks): x" ]
    _msgs_of 'FOO=$(git commit -m "a)b")'
    [ "$output" = "n=1 m=a)b" ]
    _matcher_has_commit 'FOO=$(git commit -m "fix(hooks): x")'
}

@test "#1177: a wrapper after a redirect, an escape or a quote opens its -c string, nested ones too" {
    local c
    for c in ">/dev/null su -c 'git commit -m x'" "2>&1 flock /l -c 'git commit -m x'" "> /dev/null su -c 'git commit -m x'" \
             "\\su -c 'git commit -m x'" "\"su\" -c 'git commit -m x'" "'su' -c 'git commit -m x'" \
             "FOO=\$(su -c 'git commit -m x')" "FOO=\"\$(flock /l -c 'git commit -m x')\""; do
        echo "case: $c"
        _matcher_has_commit "$c"
        _msgs_of "$c"
        [ "$output" = "n=1 m=x" ]
    done
}

@test "#1177: any -c commit makes the whole answer unresolved, an absolute commit before it included" {
    local c
    for c in "git -C /abs commit -m a; su -c 'git commit -m b'" "su -c 'git -C /abs commit -m x'"; do
        echo "case: $c"
        run bash -c 'source "$1"; command_has_git_commit "$2" && echo "dir=[$COMMIT_COMMAND_GIT_DIR] unres=$COMMIT_COMMAND_GIT_DIR_UNRESOLVED reason=$COMMIT_COMMAND_GIT_DIR_REASON"' _ "$MATCHER" "$c" </dev/null
        [ "$output" = "dir=[] unres=1 reason=wrapper" ]
    done
}

@test "#1177: a -c that holds no commit leaves the answer alone, so does git's own -c" {
    local c
    for c in "git commit -m x; su -c 'true'" "flock /l git -c 'user.name=A B' commit -m x" "env -C /r echo su -c 'true'; git commit -m x"; do
        echo "case: $c"
        run bash -c 'source "$1"; command_has_git_commit "$2" && echo "dir=[$COMMIT_COMMAND_GIT_DIR] unres=$COMMIT_COMMAND_GIT_DIR_UNRESOLVED"' _ "$MATCHER" "$c" </dev/null
        [ "$output" = "dir=[] unres=0" ]
        run bash -c 'source "$1"; commit_inline_messages "$2"; echo "unres=[${COMMIT_MESSAGE_UNRESOLVED[*]}]"' _ "$MATCHER" "$c" </dev/null
        [ "$output" = "unres=[0]" ]
    done
}

@test "#1177: the matcher never reads stdin, which carries the hook payload" {
    run bash -c 'source "$1"; command_has_git_commit "su -c '"'"'git commit -m x'"'"'; git commit -m y"; commit_inline_messages "FOO=\$(git commit -m x); git commit -m y"; cat' _ "$MATCHER" < <(printf PAYLOAD)
    [ "$output" = "PAYLOAD" ]
}

# Size, not speed: a ~4 KB command with many words and a `-c` string is still read in full. Wall-clock
# is not asserted ($SECONDS has 1 s granularity and CI load varies). Measured when written: this
# command took ~1 s to read, master ~0.4 s; the per-character bash scan is the cost, and a command
# with no `$(`, backtick or `-c` skips it.
@test "#1177: a ~4 KB command with assignments and a -c string is read in full" {
    local big="" i
    for i in $(seq 1 110); do big+="echo word$i FOO$i=\$(true) BAR$i=bar; "; done
    big+="su -c 'git commit -m x'"
    [ "${#big}" -gt 3000 ]
    _matcher_has_commit "$big"
    _msgs_of "$big"
    [ "$output" = "n=1 m=x" ]
}

@test "#1177: a nested rewrite does not move the scan past the closing quote" {
    local c="su -c 'A=\$(true)' \"x\"; su -c 'git commit -m y'"
    _matcher_has_commit "$c"
    _msgs_of "$c"
    [ "$output" = "n=1 m=y" ]
}

@test "#1177: a commit inside an assignment inside a -c string makes the answer unresolved" {
    local c="env -C /repo su -c 'X=\$(git commit -m x)'"
    run bash -c 'source "$1"; command_has_git_commit "$2" && echo "dir=[$COMMIT_COMMAND_GIT_DIR] unres=$COMMIT_COMMAND_GIT_DIR_UNRESOLVED reason=$COMMIT_COMMAND_GIT_DIR_REASON"' _ "$MATCHER" "$c" </dev/null
    [ "$output" = "dir=[] unres=1 reason=wrapper" ]
    run bash -c 'source "$1"; commit_inline_messages "$2"; echo "n=${#COMMIT_MESSAGE_SETS[@]} unres=[${COMMIT_MESSAGE_UNRESOLVED[*]}]"' _ "$MATCHER" "$c" </dev/null
    [ "$output" = "n=1 unres=[1]" ]
}

@test "#1177: text after a quoted substitution in the same quotes keeps the quote state" {
    local c
    for c in 'DIR="$(pwd)/sub"; su -c '"'git commit -m x'" 'DIR="a$(pwd)b$(date)c" su -c '"'git commit -m x'"; do
        echo "case: $c"
        _matcher_has_commit "$c"
        _msgs_of "$c"
        [ "$output" = "n=1 m=x" ]
    done
}

@test "#1177: a -c commit with the same message as a plain one stays unresolved" {
    _msgs_of "git commit -m x; su -c 'git commit -m x'"
    [ "$output" = "n=2 m=x|x" ]
    run bash -c 'source "$1"; commit_inline_messages "$2"; echo "unres=[${COMMIT_MESSAGE_UNRESOLVED[*]}]"' _ "$MATCHER" "git commit -m x; su -c 'git commit -m x'" </dev/null
    [ "$output" = "unres=[0 1]" ]
}

@test "#1177: both APIs fail closed on an absolute -C inside a -c string" {
    local c
    for c in "su -c 'git -C /abs commit -m x'" "GIT_DIR=/o su -c 'git -C /abs commit -m x'"; do
        echo "case: $c"
        run bash -c 'source "$1"; commit_inline_messages "$2"; echo "dirs=[${COMMIT_MESSAGE_DIRS[*]}] unres=[${COMMIT_MESSAGE_UNRESOLVED[*]}]"' _ "$MATCHER" "$c" </dev/null
        [ "$output" = "dirs=[] unres=[1]" ]
        run bash -c 'source "$1"; command_has_git_commit "$2" && echo "dir=[$COMMIT_COMMAND_GIT_DIR] unres=$COMMIT_COMMAND_GIT_DIR_UNRESOLVED"' _ "$MATCHER" "$c" </dev/null
        [ "$output" = "dir=[] unres=1" ]
    done
}

@test "#1177: an assignment-looking argument is not an assignment" {
    _msgs_of 'git commit -m FOO=$(cmd)'
    [ "$output" = "n=1 m=" ]
}

@test "#1177: a command word closes the wrapper scope, an option value or operand does not" {
    local c
    for c in "sudo echo su -c 'git commit -m x'" "if echo su -c 'git commit -m x'; then :; fi"; do
        echo "case: $c"
        run bash -c 'source "$1"; command_has_git_commit "$2"' _ "$MATCHER" "$c" </dev/null
        [ "$status" -ne 0 ]
    done
    for c in "sudo -u root su -c 'git commit -m x'" "env -u X su -c 'git commit -m x'" "su root -c 'git commit -m x'" \
             "nice -n 5 su -c 'git commit -m x'" "env -C /r FOO=1 flock /l -c 'git commit -m x'"; do
        echo "case: $c"
        _matcher_has_commit "$c"
        _msgs_of "$c"
        [ "$output" = "n=1 m=x" ]
    done
}

@test "#1177: an escaped quote inside a double-quoted -c string is unescaped, not a cut" {
    _msgs_of 'su -c "git commit -m \"a b\""'
    [ "$output" = "n=1 m=a b" ]
}

@test "#1177: the positional of su and script is a user and a file, never the command" {
    local c
    for c in "script git commit -m x" "su git commit -m x"; do
        echo "case: $c"
        run bash -c 'source "$1"; command_has_git_commit "$2"' _ "$MATCHER" "$c" </dev/null
        [ "$status" -ne 0 ]
    done
}

@test "#1177: bundled, glued and long spellings of the -c option, blanks of any kind" {
    local c
    for c in "su -lc 'git commit -m x'" "su -c'git commit -m x'" "su --session-command 'git commit -m x'" \
             "script -qc 'git commit -m x' /dev/null" $'flock\t/l\t-c \'git commit -m x\''; do
        echo "case: $c"
        _matcher_has_commit "$c"
        _msgs_of "$c"
        [ "$output" = "n=1 m=x" ]
    done
}

@test "#1177: a ) boundary leaves no expansion or redirect state behind" {
    run bash -c 'source "$1"; command_has_git_commit "$2" && echo "dir=[$COMMIT_COMMAND_GIT_DIR] unres=$COMMIT_COMMAND_GIT_DIR_UNRESOLVED"' _ "$MATCHER" '(echo $X *) && git -C /d commit -m ok' </dev/null
    [ "$output" = "dir=[/d] unres=0" ]
    _msgs_of '(echo $X > f) && git commit -m ok'
    [ "$output" = "n=1 m=ok" ]
}

@test "#1177: env -S with a spaced redirect character passes it as an argument" {
    _msgs_of "env -S 'git commit -m a > b'"
    [ "$output" = "n=1 m=a" ]
    _msgs_of "env -S 'git commit -m \"a > b\"'"
    [ "$output" = "n=1 m=a > b" ]
}

@test "#1177: commit_source_dir never reads stdin either" {
    run bash -c 'source "$1"; commit_source_dir "git -C /d commit -F x" file; cat' _ "$MATCHER" < <(printf PAYLOAD)
    [[ "$output" == *PAYLOAD ]]
}

@test "#1177: an unquoted \$(..) / \$((..)) inside a word is no command boundary" {
    local sep=$'\x1f'
    _msgs_of 'git commit -m x$((1+2)) -m z'
    [ "$output" = "n=1 m=${sep}z" ]
    _msgs_of 'git commit -m a -m $(echo b) -m c'
    [ "$output" = "n=1 m=a${sep}${sep}c" ]
}

@test "#1177: only the sets of a -c string are marked unresolved, plain commits are not repeated" {
    local c
    _msgs_of "git -C /a commit -m a; su -c 'git commit -m b'"
    [ "$output" = "n=2 m=a|b" ]
    run bash -c 'source "$1"; commit_inline_messages "$2"; echo "dirs=[${COMMIT_MESSAGE_DIRS[*]}] unres=[${COMMIT_MESSAGE_UNRESOLVED[*]}]"' _ "$MATCHER" "git -C /a commit -m a; su -c 'git commit -m b'" </dev/null
    [ "$output" = "dirs=[/a ] unres=[0 1]" ]
    _msgs_of "git commit -m x; su -c 'git commit -m y; git commit -m z'"
    [ "$output" = "n=3 m=x|y|z" ]
    run bash -c 'source "$1"; commit_inline_messages "$2"; echo "unres=[${COMMIT_MESSAGE_UNRESOLVED[*]}]"' _ "$MATCHER" "git commit -m x; su -c 'git commit -m y; git commit -m z'" </dev/null
    [ "$output" = "unres=[0 1 1]" ]
}

@test "#1177: two equal commits stay two sets inside a -c string, as they do outside" {
    _msgs_of "git commit -m x; git commit -m x"
    [ "$output" = "n=2 m=x|x" ]
    _msgs_of "su -c 'git commit -m x; git commit -m x'"
    [ "$output" = "n=2 m=x|x" ]
}

@test "#1177: a cd inside a subshell substitution or -c string moves nothing outside it" {
    run bash -c 'source "$1"; c="$2"; command_has_git_commit "$c" && echo "dir=[$COMMIT_COMMAND_GIT_DIR] unres=$COMMIT_COMMAND_GIT_DIR_UNRESOLVED"; commit_inline_messages "$c"; echo "n=${#COMMIT_MESSAGE_SETS[@]} dirs=[${COMMIT_MESSAGE_DIRS[*]}] unres=[${COMMIT_MESSAGE_UNRESOLVED[*]}]"' _ "$MATCHER" 'FOO=$(cd /x) BAR=$(git commit -m m) true' </dev/null
    # The commit is seen only inside a substitution, so it fails closed (round 10): the matcher does not
    # track subshell scope, and `cd /r && BAR=$(git commit ..)` reads the same.
    [ "${lines[0]}" = "dir=[] unres=1" ]
    [ "${lines[1]}" = "n=1 dirs=[] unres=[1]" ]
    run bash -c 'source "$1"; c="$2"; commit_inline_messages "$c"; echo "n=${#COMMIT_MESSAGE_SETS[@]} dirs=[${COMMIT_MESSAGE_DIRS[*]}] unres=[${COMMIT_MESSAGE_UNRESOLVED[*]}]"' _ "$MATCHER" "su -c 'cd /x'; git commit -m y" </dev/null
    [ "$output" = "n=1 dirs=[] unres=[0]" ]
}

@test "#1177: runuser, --session-command=, export FOO=\$(..) and a timeout / taskset operand open their string" {
    local c
    for c in "su --session-command='git commit -m x'" "runuser -c 'git commit -m x' root" 'export FOO=$(git commit -m x)' \
             "timeout 5s su -c 'git commit -m x'" "taskset 0x3 su -c 'git commit -m x'"; do
        echo "case: $c"
        _matcher_has_commit "$c"
        _msgs_of "$c"
        [ "$output" = "n=1 m=x" ]
    done
}

@test "#1177: a su -c line inside a heredoc body is data, the commit stays resolved" {
    local c
    c=$'git commit -F - <<\'EOF\'\nfix: x\n\nsu -c \'git commit -m x\'\nEOF'
    run bash -c 'source "$1"; command_has_git_commit "$2"; echo "rc=$? unres=$COMMIT_COMMAND_GIT_DIR_UNRESOLVED reason=$COMMIT_COMMAND_GIT_DIR_REASON"' _ "$MATCHER" "$c" </dev/null
    [ "$output" = "rc=0 unres=0 reason=" ]
}

@test "#1177: commit_inline_messages keeps the wrapper answer of command_has_git_commit" {
    run bash -c 'source "$1"; command_has_git_commit "$2"; commit_inline_messages "$2"; echo "unres=$COMMIT_COMMAND_GIT_DIR_UNRESOLVED reason=$COMMIT_COMMAND_GIT_DIR_REASON"' _ "$MATCHER" "su -c 'git commit -m x'" </dev/null
    [ "$output" = "unres=1 reason=wrapper" ]
}

@test "#1177: text with no commit word skips the unwrap scan" {
    run bash -c 'source "$1"; _unwrap_exec "$2"; [ "$_CCM_UNWRAPPED" = "$2" ] && echo same' _ "$MATCHER" "FOO=\$(date) bash -c 'echo hi'" </dev/null
    [ "$output" = "same" ]
}

@test "#1177: the matcher is safe under set -u, and a wrapper answer does not leak into the next call" {
    run bash -uc 'source "$1"; command_has_git_commit "su -c '"'"'git commit -m x'"'"'; FOO=\$(git commit -m y)"; echo "a=$COMMIT_COMMAND_GIT_DIR_UNRESOLVED/$COMMIT_COMMAND_GIT_DIR_REASON"; commit_inline_messages "su -c '"'"'git commit -m x'"'"'"; command_has_git_commit "git commit -m z"; echo "b=$COMMIT_COMMAND_GIT_DIR_UNRESOLVED/$COMMIT_COMMAND_GIT_DIR_REASON"' _ "$MATCHER" </dev/null
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "a=1/wrapper" ]
    [ "${lines[1]}" = "b=0/" ]
}

@test "#1177: a line continuation before a wrapper keeps its -c string open" {
    local c
    for c in $'sudo \\\n  su -c \'git commit -m x\'' $'nice -n 5 \\\nsu -c \'git commit -m x\'' \
             $'env -C /r \\\n  flock /l -c \'git commit -m x\''; do
        echo "case: $c"
        run bash -c 'source "$1"; command_has_git_commit "$2" && echo "unres=$COMMIT_COMMAND_GIT_DIR_UNRESOLVED reason=$COMMIT_COMMAND_GIT_DIR_REASON"' _ "$MATCHER" "$c" </dev/null
        [ "$output" = "unres=1 reason=wrapper" ]
        _msgs_of "$c"
        [ "$output" = "n=1 m=x" ]
    done
}

@test "#1177: the command after flock's lock file, or after a no-value option, closes the wrapper" {
    local c
    for c in "flock /tmp/l grep -c 'git commit' log" "flock /l wc -c 'git commit'" \
             "flock /l python3 -c 'print(\"git commit\")'" "env -i echo su -c 'git commit -m x'"; do
        echo "case: $c"
        run bash -c 'source "$1"; command_has_git_commit "$2"' _ "$MATCHER" "$c" </dev/null
        [ "$status" -ne 0 ]
        _msgs_of "$c"
        [ "$output" = "n=0 m=" ]
    done
    # flock's own options and lock file still lead to its -c
    for c in "flock -w 5 /l -c 'git commit -m x'" "flock -n /l -c 'git commit -m x'" "env -i su -c 'git commit -m x'"; do
        echo "case: $c"
        _msgs_of "$c"
        [ "$output" = "n=1 m=x" ]
    done
}

@test "#1177: a commit only the quote-aware reader sees inside a -c string is still a commit" {
    run bash -c 'source "$1"; command_has_git_commit "$2" && echo "u=$COMMIT_COMMAND_GIT_DIR_UNRESOLVED r=$COMMIT_COMMAND_GIT_DIR_REASON"' _ "$MATCHER" "su -c 'case x in x) git commit -m x;; esac'" </dev/null
    [ "$status" -eq 0 ]
    [ "$output" = "u=1 r=wrapper" ]
    # A function body was already caught (an unquoted `}` reads as a prefix word): unresolved either way.
    run bash -c 'source "$1"; command_has_git_commit "$2" && echo "u=$COMMIT_COMMAND_GIT_DIR_UNRESOLVED"' _ "$MATCHER" "su -c 'f() { git commit -m x; }; f'" </dev/null
    [ "$output" = "u=1" ]
    run bash -c 'source "$1"; command_has_git_commit "$2"' _ "$MATCHER" "su -c 'case x in x) echo commit;; esac'" </dev/null
    [ "$status" -ne 0 ]
}

# --- #1179: cd, subshells, GIT_WORK_TREE / GIT_INDEX_FILE, chroot, several commits ------------------

_where() {
    run bash -c 'source "$1"; command_has_git_commit "$2" && echo "dir=[$COMMIT_COMMAND_GIT_DIR] unres=$COMMIT_COMMAND_GIT_DIR_UNRESOLVED reason=${COMMIT_COMMAND_GIT_DIR_REASON:-}"' _ "$MATCHER" "$1" </dev/null
}

@test "#1179: a literal absolute cd before the commit names its directory" {
    _where 'cd /r && git commit -m y'
    [ "$output" = "dir=[/r] unres=0 reason=" ]
    _where '(cd /r && git commit -m y)'
    [ "$output" = "dir=[/r] unres=0 reason=" ]
    # `cd /r; git commit` was asserted as /r here at first. That expectation was wrong (thread 4 of
    # the review): a failed cd still runs the commit where the shell was, so `;` makes it unresolved.
    _where 'cd /r; git commit -m y'
    [ "$output" = "dir=[] unres=1 reason=cd" ]
}

@test "#1179: cd composes: relative steps join, -C applies under the cd" {
    _where 'cd /a && cd b && git commit -m y'
    [ "$output" = "dir=[/a/b] unres=0 reason=" ]
    _where 'cd /a && git -C b commit -m y'
    [ "$output" = "dir=[/a/b] unres=0 reason=" ]
    _where 'cd /a && git -C /b commit -m y'
    [ "$output" = "dir=[/b] unres=0 reason=" ]
}

@test "#1179: a cd inside a finished subshell does not leak out" {
    _where '(cd /x) && git commit -m y'
    [ "$output" = "dir=[] unres=0 reason=" ]
    _where '(cd /x); git commit -m y'
    [ "$output" = "dir=[] unres=0 reason=" ]
    _where '( cd /x ) && git commit -m y'
    [ "$output" = "dir=[] unres=0 reason=" ]
    _where '(cd /x && true) && git commit -m y'
    [ "$output" = "dir=[] unres=0 reason=" ]
}

@test "#1179: a cd after the commit, or none, leaves the directory alone" {
    _where 'git commit -m y; cd /a'
    [ "$output" = "dir=[] unres=0 reason=" ]
    _where 'git commit -m y'
    [ "$output" = "dir=[] unres=0 reason=" ]
}

@test "#1179: a cd that cannot be read statically makes the commit unresolved" {
    local c
    for c in 'cd - && git commit -m y' 'cd $X && git commit -m y' 'cd && git commit -m y' \
             'cd -P /a && git commit -m y' 'pushd /a && git commit -m y' \
             'cd /a || true; git commit -m y' 'cd /a | cat; git commit -m y' 'cd /a & git commit -m y' \
             'true || cd /a; git commit -m y' \
             'if true; then cd /a; git commit -m y; fi' 'f() { cd /a; }; f; git commit -m y'; do
        _where "$c"
        [ "$output" = "dir=[] unres=1 reason=cd" ] || { echo "$c -> $output"; return 1; }
    done
}

@test "#1179: GIT_WORK_TREE, --work-tree and core.worktree are unresolved" {
    local c
    for c in 'GIT_WORK_TREE=/w git commit -m y' 'git --work-tree=/w commit -m y' \
             'git --work-tree /w commit -m y' 'git -c core.worktree=/w commit -m y' \
             'env GIT_WORK_TREE=/w git commit -m y'; do
        _where "$c"
        [ "$output" = "dir=[] unres=1 reason=worktree" ] || { echo "$c -> $output"; return 1; }
    done
}

@test "#1179: GIT_INDEX_FILE is unresolved" {
    _where 'GIT_INDEX_FILE=/i git commit -m y'
    [ "$output" = "dir=[] unres=1 reason=index" ]
    _where 'git -C /r commit -m y && GIT_INDEX_FILE=/i git commit -m z'
    [ "$output" = "dir=[] unres=1 reason=index" ]
}

@test "#1179: an exported GIT_* variable taints the commits after it" {
    _where 'export GIT_INDEX_FILE=/i && git commit -m y'
    [ "$output" = "dir=[] unres=1 reason=env" ]
    _where 'export -n GIT_WORK_TREE=/w; git commit -m y'
    [ "$output" = "dir=[] unres=1 reason=env" ]
    _where 'GIT_DIR=/o; export GIT_DIR; git commit -m y'
    [ "$output" = "dir=[] unres=1 reason=env" ]
    _where 'export FOO=1 && git commit -m y'
    [ "$output" = "dir=[] unres=0 reason=" ]
}

@test "#1179: chroot is unresolved, like sudo -R" {
    _where 'chroot /jail git commit -m y'
    [ "$output" = "dir=[] unres=1 reason=chroot" ]
    _where 'chroot --userspec=u:g /jail git commit -m y'
    [ "$output" = "dir=[] unres=1 reason=chroot" ]
    _where 'chroot --userspec u:g /jail /usr/bin/git commit -m y'
    [ "$output" = "dir=[] unres=1 reason=chroot" ]
}

@test "#1179: every commit is read, and disagreeing ones publish no directory" {
    _where 'git commit -m a && GIT_DIR=/o/.git git commit -m b'
    [ "$output" = "dir=[] unres=1 reason=gitdir" ]
    _where 'git commit -m a && git -C /o commit -m b'
    [ "$output" = "dir=[] unres=1 reason=multiple" ]
    _where 'git -C /a commit -m a && git -C /b commit -m b'
    [ "$output" = "dir=[] unres=1 reason=multiple" ]
    _where 'git -C /a commit -m a && git -C /a commit -m b'
    [ "$output" = "dir=[/a] unres=0 reason=" ]
    _where 'git commit -m a && git commit -m b'
    [ "$output" = "dir=[] unres=0 reason=" ]
}

@test "#1179: a cd inside a message is data" {
    _where 'git commit -m "cd /elsewhere && done"'
    [ "$output" = "dir=[] unres=0 reason=" ]
}

@test "#1179: a pipe AFTER the commit does not make an earlier cd unresolved" {
    _where 'cd /r && git commit -m y | cat'
    [ "$output" = "dir=[/r] unres=0 reason=" ]
}

# --- #1179 review round: conditional cd, CDPATH, `..`, failed cd, hidden second commit ---------------

_unres_cd() {
    local c
    for c in "$@"; do
        _where "$c"
        [ "$output" = "dir=[] unres=1 reason=cd" ] || { echo "$c -> $output"; return 1; }
    done
}

@test "#1179 thread 1: a cd an earlier && / || of its list can skip is unresolved" {
    _unres_cd 'false && cd /clean; git commit -m x' \
              'test -d /a && cd /a; git commit -m y' \
              'false && { cd /a; }; git commit -m y' \
              'true && cd /a && git commit -m y' \
              'false || cd /a && git commit -m y'
}

@test "#1179 thread 1: a cd that leads into the commit through && stays resolved" {
    _where 'cd /r && git commit -m x'
    [ "$output" = "dir=[/r] unres=0 reason=" ]
    _where 'cd /r && git add . && git commit -m x'
    [ "$output" = "dir=[/r] unres=0 reason=" ]
}

@test "#1179 thread 2: CDPATH makes a relative cd operand unresolved, an absolute one stays" {
    _unres_cd 'CDPATH=/x; cd app && git commit -m x' \
              'CDPATH=/x cd app && git commit -m x' \
              'export CDPATH=/x && cd app && git commit -m x'
    _where 'CDPATH=/x; cd /r && git commit -m x'
    [ "$output" = "dir=[/r] unres=0 reason=" ]
}

@test "#1179 thread 2: a CDPATH in the hook environment makes a relative cd unresolved" {
    run env CDPATH=/x bash -c 'source "$1"; command_has_git_commit "$2" && echo "dir=[$COMMIT_COMMAND_GIT_DIR] unres=$COMMIT_COMMAND_GIT_DIR_UNRESOLVED reason=${COMMIT_COMMAND_GIT_DIR_REASON:-}"' _ "$MATCHER" 'cd app && git commit -m x' </dev/null
    [ "$output" = "dir=[] unres=1 reason=cd" ]
    run env CDPATH=/x bash -c 'source "$1"; command_has_git_commit "$2" && echo "dir=[$COMMIT_COMMAND_GIT_DIR] unres=$COMMIT_COMMAND_GIT_DIR_UNRESOLVED"' _ "$MATCHER" 'cd /r && git commit -m x' </dev/null
    [ "$output" = "dir=[/r] unres=0" ]
}

@test "#1179 thread 3: cd folds . and .. lexically, as bash -L does" {
    _where 'cd /safe/link/.. && git commit -m x'
    [ "$output" = "dir=[/safe] unres=0 reason=" ]
    _where 'cd /a/./b/../c && git commit -m x'
    [ "$output" = "dir=[/a/c] unres=0 reason=" ]
    _where 'cd /a && cd .. && git commit -m x'
    [ "$output" = "dir=[/] unres=0 reason=" ]
}

@test "#1179 thread 3: a .. with no known base, or under set -P, is unresolved" {
    _unres_cd 'cd a/../b && git commit -m x' \
              'set -P; cd /a/.. && git commit -m x' \
              'set -o physical; cd /a/.. && git commit -m x'
}

@test "#1179 thread 4: a cd joined to the commit by ; or a newline is unresolved" {
    _unres_cd 'cd /missing; git commit -m x' \
              $'cd /missing\ngit commit -m x' \
              'cd /missing && true; git commit -m x' \
              'cd /missing || echo no; git commit -m x'
}

@test "#1179 thread 4: cd X || exit leaves the commit resolved" {
    _where 'cd /r || exit 1; git commit -m x'
    [ "$output" = "dir=[/r] unres=0 reason=" ]
    # `|| return` was asserted as resolved here at first. That was wrong (round 2 of the review): at
    # the top level of `bash -c`, return only prints an error and the commit still runs in the old cwd.
    _where 'cd /r || return; git commit -m x'
    [ "$output" = "dir=[] unres=1 reason=cd" ]
}

@test "#1179 thread 5: a second commit spelled with quotes or a backslash is still walked" {
    _where 'git -C /a commit -m x && git -C /b co""mmit -m y'
    [ "$output" = "dir=[] unres=1 reason=multiple" ]
    _where 'git -C /a commit -m x && git -C /b co\mmit -m y'
    [ "$output" = "dir=[] unres=1 reason=multiple" ]
}

@test "#1179 review: a { } group in a pipeline or the background is a subshell" {
    _where '{ cd /a; } | cat; git commit -m y'
    [ "$output" = "dir=[] unres=0 reason=" ]
    _where '{ cd /a; } & git commit -m y'
    [ "$output" = "dir=[] unres=0 reason=" ]
    _where 'true | { cd /a; }; git commit -m y'
    [ "$output" = "dir=[] unres=0 reason=" ]
    _unres_cd '{ cd /a; }; git commit -m y'
}

@test "#1179 review: builtin, command and time before cd are a cd" {
    local w
    for w in builtin command time 'command --' 'time -p'; do
        _where "$w cd /a && git commit -m y"
        [ "$output" = "dir=[/a] unres=0 reason=" ] || { echo "$w -> $output"; return 1; }
    done
}

@test "#1179 review: a case pattern ) does not pop the subshell stack" {
    _unres_cd '(cd /a; case x in p) git commit -m y;; esac)'
}

@test "#1179 review: nested and empty groups keep the stack straight" {
    _where '(cd /a; (cd b)) && git commit -m y'
    [ "$output" = "dir=[] unres=0 reason=" ]
    _where '((true)); cd /a && git commit -m y'
    [ "$output" = "dir=[/a] unres=0 reason=" ]
    _where '(cd /a && (cd b && git commit -m y))'
    [ "$output" = "dir=[/a/b] unres=0 reason=" ]
}

@test "#1179 review: a tab in the directory is kept" {
    local c
    printf -v c "cd '/a\tb' && git commit -m y"
    _where "$c"
    [ "$output" = "$(printf 'dir=[/a\tb] unres=0 reason=')" ]
}

@test "#1179 review: the false positives that were cheap to avoid stay resolved" {
    _where 'sleep 1 & cd /a && git commit -m y'
    [ "$output" = "dir=[/a] unres=0 reason=" ]
    _where 'if x; then :; fi; cd /a && git commit -m y'
    [ "$output" = "dir=[/a] unres=0 reason=" ]
    _where 'cd /a || exit 1; git commit -m y'
    [ "$output" = "dir=[/a] unres=0 reason=" ]
}

@test "#1179 review: an absolute -C does not care about an unreadable cd" {
    _where 'cd $X && git -C /abs commit -m y'
    [ "$output" = "dir=[/abs] unres=0 reason=" ]
}

@test "#1179 review: an unresolved answer of the matcher survives the walk" {
    _where 'cd /a && GIT_DIR=/o git commit -m y'
    [ "$output" = "dir=[] unres=1 reason=gitdir" ]
}

@test "#1179 review: no-commit walk reports env, not cd, for an exported variable" {
    _where 'echo x >|f; export GIT_INDEX_FILE=/i; git commit -m y'
    [ "$output" = "dir=[] unres=1 reason=env" ]
}

@test "#1179 review: boundary flags never collide with a word's own flag bits" {
    run bash -c 'source "$1"; _tokenize_segment "$2" split; for i in "${!_SEGMENT_WORDS[@]}"; do if [[ "${_SEGMENT_WORDS[i]}" == "$_BOUNDARY" ]]; then echo "b${_SEGMENT_QLEAD[i]}"; else echo "w$(( ${_SEGMENT_QLEAD[i]} & ~15 ))"; fi; done' _ "$MATCHER" '$a "$b" ~/w c; d && e || f | g & h )' </dev/null
    [ "$status" -eq 0 ]
    # every word flag stays inside bits 1-8, every boundary flag is one of the six documented values
    local flags="$output"
    run grep -q '^w[1-9]' <<< "$flags"
    [ "$status" -ne 0 ]
    run bash -c 'source "$1"; _tokenize_segment "$2" split; for i in "${!_SEGMENT_WORDS[@]}"; do [[ "${_SEGMENT_WORDS[i]}" == "$_BOUNDARY" ]] && echo "${_SEGMENT_QLEAD[i]}"; done | sort -n | uniq | tr "\n" " "' _ "$MATCHER" 'c; d && e || f | g & h )' </dev/null
    [ "$output" = "0 16 32 64 128 256 " ]
}

# --- #1179 review round 2: deferred bodies, `! cd`, `|| return`, fold, function reset, eval/source ---

@test "#1179 round 2: a commit in a function or loop body runs after a later cd" {
    _unres_cd 'f() { git commit -m x; }; cd /other && f' \
              'function f() { git commit -m x; }; cd /other && f' \
              'for i in 1 2; do git commit -m x; cd /other; done' \
              'while true; do git commit -m x; cd /other; done'
}

@test "#1179 round 2: a function or loop body without any cd stays resolved" {
    _where 'f() { git commit -m x; }; f'
    [ "$output" = "dir=[] unres=0 reason=" ]
    _where 'for i in 1 2; do git -C /a commit -m x; done'
    [ "$output" = "dir=[/a] unres=0 reason=" ]
}

@test "#1179 round 2: only a bare exit ends the list after cd X ||" {
    _unres_cd 'cd /r || return; git commit -m x' \
              'cd /r || (exit 1); git commit -m x' \
              'cd /r || { echo no; exit 1; }; git commit -m x'
    _where 'cd /r || exit; git commit -m x'
    [ "$output" = "dir=[/r] unres=0 reason=" ]
    _where 'cd /r || exit 1; git commit -m x'
    [ "$output" = "dir=[/r] unres=0 reason=" ]
}

@test "#1179 round 2: ! in front of cd inverts it" {
    _unres_cd '! cd /r && git commit -m x' \
              'if ! cd /r; then git commit -m x; fi'
}

@test "#1179 round 2: a quoted operand holding a newline folds as bash does" {
    local c
    printf -v c "cd '/a\nb/../c' && git commit -m y"
    _where "$c"
    [ "$output" = "dir=[/c] unres=0 reason=" ]
}

@test "#1179 round 2: a finished function definition does not taint a later cd" {
    _where 'f() { :; }; cd /a && git commit -m y'
    [ "$output" = "dir=[/a] unres=0 reason=" ]
}

@test "#1179 round 2: |& and a final command with no trailing boundary" {
    _unres_cd 'cd /a |& cat; git commit -m y' \
              'cd /m && true; git commit -m y'
}

@test "#1179 round 2: eval, source and . are unreadable, local -x is an export" {
    local c
    # eval, source and . moved to the round 4 test below: they stay unresolved but report `sourced`,
    # not `env` (round 4, item 5: the env message told the user an export they never wrote)
    for c in 'f() { local -x GIT_INDEX_FILE=/i; git commit -m y; }; f'; do
        _where "$c"
        [ "$output" = "dir=[] unres=1 reason=env" ] || { echo "$c -> $output"; return 1; }
    done
}

@test "#1179 round 2: cdable_vars makes a relative cd unresolved like CDPATH" {
    _unres_cd 'shopt -s cdable_vars; cd app && git commit -m x'
}

# --- #1179 review round 3: `|| exit` in a background list, parenless function body, stray commit word --

@test "#1179 round 3: cd X || exit in a background job or a pipeline is no guard" {
    _unres_cd 'cd /clean || exit & git commit -m x' \
              'cd /clean || exit | cat; git commit -m x' \
              'cd /clean || exit |& cat; git commit -m x'
}

@test "#1179 round 3: a parenless function body is a function frame" {
    _unres_cd 'function f { git commit -m b; }; f; cd /clean && git commit -m a'
}

@test "#1179 round 3: a commit word the walk could not place makes the answer unresolved" {
    # still unresolved; the reason is `stray` since round 4 (item 4): `multiple` told the user several
    # commits target different repositories, which a stray word does not mean
    _where 'echo commit; cd /clean && git commit -m a'
    [ "$output" = "dir=[] unres=1 reason=stray" ]
    _where 'git -C /a commit -m a && echo commit'
    [ "$output" = "dir=[] unres=1 reason=stray" ]
}

@test "#1179 round 3: a commit word inside a message is not a stray commit" {
    _where 'cd /r && git commit -m "commit the thing"'
    [ "$output" = "dir=[/r] unres=0 reason=" ]
}

# --- #1179 review round 4: redefined cd/exit, trailing newline in a fold, honest reasons -------------

@test "#1179 round 4: a function or alias named cd, pushd, popd or exit makes the cd unreadable" {
    _unres_cd 'cd() { :; }; cd /clean && git commit -m x' \
              'function cd { :; }; cd /clean && git commit -m x' \
              'function cd() { :; }; cd /clean && git commit -m x' \
              'cd () { :; }; cd /clean && git commit -m x' \
              'pushd() { :; }; pushd /clean && git commit -m x' \
              'alias cd=true; cd /clean && git commit -m x' \
              'exit() { :; }; cd /r || exit; git commit -m x' \
              'function exit { :; }; cd /r || exit; git commit -m x'
}

@test "#1179 round 4: an unrelated function definition leaves cd readable" {
    _where 'f() { :; }; cd /a && git commit -m y'
    [ "$output" = "dir=[/a] unres=0 reason=" ]
}

@test "#1179 round 4: a trailing newline in a folded operand is kept" {
    local c
    printf -v c "cd '/r/./x\n' && git commit -m y"
    _where "$c"
    [ "$output" = "$(printf 'dir=[/r/x\n] unres=0 reason=')" ]
}

@test "#1179 round 4: a stray commit word reports its own reason" {
    _where 'git help commit && git commit -m x'
    [ "$output" = "dir=[] unres=1 reason=stray" ]
}

@test "#1179 round 4: eval, source and . report their own reason" {
    local c
    for c in 'eval "cd /a"; git commit -m y' 'source ./e && git commit -m y' '. ./e; git commit -m y'; do
        _where "$c"
        [ "$output" = "dir=[] unres=1 reason=sourced" ] || { echo "$c -> $output"; return 1; }
    done
}

# --- #1179 review round 5: || after a tentative cd, enable -n, redirects after a cd operand ----------

@test "#1179 round 5: a || continuation after a tentative cd in the same list is unresolved" {
    _unres_cd 'cd /r && false || git commit -m x' \
              'cd /r && true || git commit -m x'
}

@test "#1179 round 5: enable -n makes cd a binary that runs in a child process" {
    _unres_cd 'enable -n cd; cd /clean && git commit -m x' \
              'enable -n pushd popd; pushd /clean && git commit -m x'
}

@test "#1179 round 5: a plain redirection after the cd operand does not make it unreadable" {
    local r
    for r in '>/dev/null' '2>&1' '2>/dev/null' '&>/dev/null' '>&2' '> /dev/null'; do
        _where "cd /r $r && git commit -m x"
        [ "$output" = "dir=[/r] unres=0 reason=" ] || { echo "$r -> $output"; return 1; }
    done
}

@test "#1179 round 5: command -v cd is a lookup, not a cd" {
    _where 'command -v cd && git commit -m x'
    [ "$output" = "dir=[] unres=0 reason=" ]
}

# --- #1179 review round 6: |&, sticky function-body cd, array parens, redefinition text -------------

@test "#1179 round 6: the & of |& is part of a pipe" {
    _unres_cd 'true |& cd /a && git commit -m x' \
              'cd /a |& cat && git commit -m x'
}

@test "#1179 round 6: a cd inside a function body taints the commits after a later absolute cd" {
    _unres_cd 'f() { cd /x; }; cd /r && f && git commit -m y' \
              'f() { pushd /x; }; cd /r && f && git commit -m y'
    # eval is the more specific reason: the user is told to look at the eval, not at a cd
    _where 'f() { eval "cd /x"; }; cd /r && f && git commit -m y'
    [ "$output" = "dir=[] unres=1 reason=sourced" ]
    _where 'f() { cd /x; }; cd /r && f && git -C /abs commit -m y'
    [ "$output" = "dir=[/abs] unres=0 reason=" ]
}

@test "#1179 round 6: an array assignment paren does not pop a subshell frame" {
    _unres_cd '(arr=( 1 ); cd /b) && git commit -m y' \
              '(arr=(); cd /b) && git commit -m y'
}

@test "#1179 round 6: a definition paren with words between, or an unconsumed definition, is a desync" {
    _unres_cd 'f() echo hi; cd /a && git commit -m y' \
              'f() ; cd /a && git commit -m y'
}

@test "#1179 round 6: cd() inside a quoted message is no redefinition" {
    _where 'cd /r && git commit -m "handle cd() edge"'
    [ "$output" = "dir=[/r] unres=0 reason=" ]
    _where "cd /r && git commit -m 'function cd { x; } and alias cd=y and enable -n cd'"
    [ "$output" = "dir=[/r] unres=0 reason=" ]
}

@test "#1179 round 6: an apostrophe in a double-quoted string cannot hide a redefinition of cd" {
    local c
    c="echo \"it's\"; cd() { :; }; cd /clean && git commit -m 'x'"
    _where "$c"
    [ "$output" = "dir=[] unres=1 reason=cd" ]
    c="echo 'say \"hi'; function cd { :; }; cd /clean && git commit -m 'x'"
    _where "$c"
    [ "$output" = "dir=[] unres=1 reason=cd" ]
    c="echo \"it's\"; enable -n cd; cd /clean && git commit -m 'x'"
    _where "$c"
    [ "$output" = "dir=[] unres=1 reason=cd" ]
    c="echo \"it's\"; alias cd=true; cd /clean && git commit -m 'x'"
    _where "$c"
    [ "$output" = "dir=[] unres=1 reason=cd" ]
}

@test "#1179 round 7: an escaped neighbour does not make && or || of the next character" {
    _unres_cd 'cd /r >log\&& git commit -m x' \
              'cd /r >log\|| git commit -m x' \
              'cd /r >log\|& git commit -m x'
    _where 'cd /r && git commit -m x'
    [ "$output" = "dir=[/r] unres=0 reason=" ]
    _where 'cd /r >log\\&& git commit -m x'
    [ "$output" = "dir=[/r] unres=0 reason=" ]
}

@test "#1179 round 8: a redefinition behind a prefix word is still a redefinition" {
    _unres_cd 'command enable -n cd; cd /clean && git commit -m x' \
              'builtin enable -n cd; cd /clean && git commit -m x' \
              'FOO=1 enable -n cd; cd /clean && git commit -m x' \
              'command alias cd=true; cd /clean && git commit -m x' \
              'time command alias cd=true; cd /clean && git commit -m x' \
              'enable -f lib.so cd; cd /clean && git commit -m x'
}

@test "#1179 round 8: a plain enable with no flag redefines nothing" {
    _where 'enable cd; cd /clean && git commit -m x'
    [ "$output" = "dir=[/clean] unres=0 reason=" ]
}

@test "#1179 round 8: += on a GIT_* variable is a set, like =" {
    _where 'export GIT_INDEX_FILE+=/i; git commit -m x'
    [ "$output" = "dir=[] unres=1 reason=env" ]
    _where 'GIT_INDEX_FILE+=/i; git commit -m x'
    [ "$output" = "dir=[] unres=1 reason=env" ]
    _where 'GIT_INDEX_FILE+=/i git commit -m x'
    [ "$output" = "dir=[] unres=1 reason=index" ]
    _where 'GIT_WORK_TREE+=/w git commit -m x'
    [ "$output" = "dir=[] unres=1 reason=worktree" ]
    _where 'GIT_DIR+=/o/.git git commit -m x'
    [ "$output" = "dir=[] unres=1 reason=gitdir" ]
}

@test "#1179 round 9: a paren the walk cannot account for makes a later commit unresolved" {
    _unres_cd 'cd /r || exit; (cd /a || exit; x=(1 2); git commit -m y)' \
              'cd /r || exit; (cd /a || exit; ! (:); git commit -m y)' \
              'cd /r || exit; (cd /a || exit; time (:); git commit -m y)' \
              '(cd /a || exit; x=(1 2); git commit -m y)' \
              '(cd /a || exit; if (:); then git commit -m y; fi)' \
              '(cd /a || exit; while (:); do git commit -m y; done)'
}

@test "#1179 round 9: the plain subshell and cd forms keep resolving" {
    _where '(cd /a || exit; git commit -m y)'
    [ "$output" = "dir=[/a] unres=0 reason=" ]
    _where 'cd /r || exit; git commit -m y'
    [ "$output" = "dir=[/r] unres=0 reason=" ]
    _where 'cd /r && git commit -m x'
    [ "$output" = "dir=[/r] unres=0 reason=" ]
}

@test "#1179 round 9: a paren in a word with no cd in the command blocks nothing" {
    _where 'x=(1 2); git commit -m y'
    [ "$output" = "dir=[] unres=0 reason=" ]
    _where 'git commit -m "fix foo(bar)"'
    [ "$output" = "dir=[] unres=0 reason=" ]
}

@test "#1179 round 9: a command substitution or process substitution word is no stray paren" {
    _where 'cd /r && echo $(date) && git commit -m y'
    [ "$output" = "dir=[/r] unres=0 reason=" ]
}

@test "#1179 round 9: a frame left open at the end of the walk makes the commits unresolved" {
    _unres_cd '(cd /a; git commit -m y'
}

# --- #1186: shapes the matcher cannot read reliably fail closed (unresolved) --------------------------
# Each family is one rule, not one parser per shape. Every case below was a miss on origin/master
# (rc=1, or rc=0 with unres=0); a guard must now see the commit and treat its directory as unknown.

_unres() {
    _where "$1"
    [ "$status" -eq 0 ] || { echo "not seen: $1"; return 1; }
    [[ "$output" == "dir=[] unres=1 reason="?* ]] || { echo "$1 -> $output"; return 1; }
}

@test "#1186: a commit behind an expansion in the git or wrapper words is unresolved" {
    local c
    for c in 'env $OPT /tmp git commit -m x' "git \$'a' -C \$Y commit -m x"; do _unres "$c"; done
}

@test "#1186: a commit inside a double-quoted or argument-position substitution is unresolved" {
    local c
    for c in 'echo "$(git commit -m x)"' '[ -n "$(git commit -m x)" ]' 'FOO=a$(git commit -m x)' \
             'FOO=$(true)$(git commit -m x)' 'A=( $(git commit -m x) )'; do _unres "$c"; done
}

@test "#1186: a commit inside a shell -c string, however quoted, is unresolved" {
    local c
    for c in "bash -c 'git commit -m x'" "sh -c 'git commit -m x'" "sg GROUP -c 'git commit -m x'" \
             "su \"-c\" 'git commit -m x'" 'su -cgit\ commit' "bash -c \$'git commit -m x'" 'eval "git commit -m x"'; do _unres "$c"; done
}

@test "#1186: a commit inside coproc or function bodies is unresolved" {
    local c
    for c in 'coproc NAME { git commit -m x; }' 'function f { su -c "git commit -m x"; }; f' 'function f { git commit -m x; }; f'; do _unres "$c"; done
}

@test "#1186: git config injected by env, -c, --config-env or git config is unresolved" {
    local c
    for c in 'GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.worktree GIT_CONFIG_VALUE_0=/w git commit -m x' \
             'GIT_CONFIG_PARAMETERS="core.worktree=/w" git commit -m x' 'git --config-env=core.worktree=WT commit -m x' \
             'GIT_COMMON_DIR=/o git commit -m x' 'GIT_OBJECT_DIRECTORY=/o git commit -m x' \
             'git -ccore.worktree=/w commit -m x' 'GIT_CONFIG_GLOBAL=/g git commit -m x' \
             'git -c include.path=/x commit -m x' 'git config core.worktree /w && git commit -m x'; do _unres "$c"; done
}

@test "#1186: trap, mapfile, a lastpipe group and a sourced dot after a newline or paren are unresolved" {
    local c
    for c in 'shopt -s lastpipe; true | { cd /clean; }; git commit -m x' "trap 'cd /clean' DEBUG; git commit -m x" \
             $'true\n. ./env.sh\ngit commit -m x' '(. ./env.sh; git commit -m wip)' \
             "mapfile -C 'cd /o' -c 1 a < f; git commit -m x"; do _unres "$c"; done
}

@test "#1186: a cd through a variable, export names from an expansion, a redefined git are unresolved" {
    local c
    for c in 'C=cd; $C /other && git commit -m x' 'X=c; ${X}d /other && git commit -m x' \
             'export $(grep -v x .env | xargs); git commit -m x' 'declare -x $N=1; git commit -m x' \
             'git() { command git -C /other "$@"; }; git commit -m x' 'GIT_DIR=/o FOO=1; git commit -m x'; do _unres "$c"; done
}

@test "#1186 review: ordinary commits stay resolved next to config words, paths and expanded tools" {
    local c
    for c in 'git add src/include.c && git commit -m x' 'git add hooksPath.md && git commit -m x' \
             'git commit -m x; git config core.hooksPath y' 'git commit -m x; export GIT_CONFIG_COUNT=1' \
             '$PYTHON -m pytest && git commit -m x' '$EDITOR file && git commit -m x' \
             '"$VENV/bin/python" x.py && git commit -m x' 'git config user.name x && git commit -m y' \
             'git log --oneline -- include.path.md && git commit -m x'; do
        _where "$c"
        [ "$output" = "dir=[] unres=0 reason=" ] || { echo "$c -> $output"; return 1; }
    done
}

@test "#1186 review: the narrowed config and expansion rules still catch their shapes" {
    local c
    for c in 'git -c core.worktree=/w commit -m x' 'git -c core.hooksPath=/h commit -m x' 'git -c includeIf.x.path=/y commit -m x' \
             'export GIT_CONFIG_COUNT=1; git commit -m x' 'git config core.hooksPath /h && git commit -m x' \
             'C=pushd; $C /other && git commit -m x' '"$C" /other && git commit -m x' '$C ../other && git commit -m x'; do
        _unres "$c"
    done
}

@test "#1186 review 2: quoted operands inside a substitution are kept, so the inner -C is read" {
    local c
    for c in "echo \"\$(git -C '/other' commit -m x)\"" 'echo "`git -C '"'"'/other'"'"' commit -m x`"' \
             "x=\"\$(git -C \"/other\" commit -m x)\""; do _unres "$c"; done
    _where "echo '\$(git commit -m x)'"
    [ "$status" -ne 0 ]
}

@test "#1186 review 2: a wrapper -c string with a commit taints a commit that already matched" {
    _unres "git -C /a commit -m x; bash -c 'git -C /b commit -m y'"
    _where "git -C /a commit -m x; bash -c 'make all'"
    [ "$output" = "dir=[/a] unres=0 reason=" ]
}

@test "#1186 review 2: an expanded word with one plain argument, or a variable set to cd, is unresolved" {
    local c
    for c in '$C repo && git commit -m x' 'export C=cd; $C repo && git commit -m x' \
             'declare C=cd; $C repo && git commit -m x' 'printf -v C cd; $C repo && git commit -m x' \
             'read C <<< cd; $C repo && git commit -m x'; do _unres "$c"; done
    for c in '$PYTHON -m pytest && git commit -m x' '$EDITOR file && git commit -m x' \
             '"$VENV/bin/python" x.py && git commit -m x' '$PYTHON x.py && git commit -m x'; do
        _where "$c"
        [ "$output" = "dir=[] unres=0 reason=" ] || { echo "$c -> $output"; return 1; }
    done
}

@test "#1186: plain commits, mentions and a heredoc message with a paren stay as they were" {
    local c hd
    _where 'git commit -m x'
    [ "$output" = "dir=[] unres=0 reason=" ]
    _where 'cd /r && git commit -m x'
    [ "$output" = "dir=[/r] unres=0 reason=" ]
    printf -v hd '%s\n' 'cd /r && git commit -m "$(cat <<EOF' 't (x' 'EOF' ')"'
    _where "$hd"
    [ "$output" = "dir=[/r] unres=0 reason=" ]
    _where '(cd /a || exit; f() { :; }; git commit -m x)'
    [ "$output" = "dir=[/a] unres=0 reason=" ]
    for c in 'echo "run git commit first"' 'git log --oneline' 'gh pr create --body "then git commit"' \
             "flock /l wc -c 'git commit'" "env -i echo su -c 'git commit -m x'"; do
        run bash -c 'source "$1"; command_has_git_commit "$2"' _ "$MATCHER" "$c" </dev/null
        [ "$status" -ne 0 ] || { echo "false hit: $c"; return 1; }
    done
}

# --- #1196: commit_expand_script resolves a script through the tracked directory ---------------

# _expand COMMAND [DIR [DIR_OK]]: run commit_expand_script in $BATS_TEST_TMPDIR and print its text.
# A script path that cannot be resolved ends the text in a \036 byte, which gate_bypass_guard refuses.
_expand() {
    (cd "$BATS_TEST_TMPDIR" && bash -c 'source "$1"; commit_expand_script "${@:2}"' _ "$MATCHER" "$@")
}

_expand_tree() {
    mkdir -p "$BATS_TEST_TMPDIR/sub"
    printf '%s\n' 'echo MARK-SUB' > "$BATS_TEST_TMPDIR/sub/s.sh"
    printf '%s\n' 'echo MARK-TOP' > "$BATS_TEST_TMPDIR/t.sh"
    chmod +x "$BATS_TEST_TMPDIR/t.sh"
}

@test "commit_expand_script: a script after a cd is read from the tracked directory" {
    _expand_tree
    run _expand 'cd sub; bash s.sh'
    [[ "$output" == *MARK-SUB* && "$output" != *$'\036'* ]]
    run _expand "cd $BATS_TEST_TMPDIR/sub && sh s.sh"
    [[ "$output" == *MARK-SUB* && "$output" != *$'\036'* ]]
    run _expand 'cd sub; cd ..; bash t.sh' "$BATS_TEST_TMPDIR"
    [[ "$output" == *MARK-TOP* && "$output" != *$'\036'* ]]
    run _expand 'bash s.sh' sub
    [[ "$output" == *MARK-SUB* && "$output" != *$'\036'* ]]
}

@test "commit_expand_script: a substitution after a cd runs in the directory the cd left" {
    _expand_tree
    for c in 'cd sub; b=$(bash s.sh)' 'cd sub; echo `bash s.sh`'; do
        run _expand "$c"
        [[ "$output" == *MARK-SUB* && "$output" != *$'\036'* ]] || { echo "not expanded: $c"; return 1; }
    done
    run _expand 'cd sub; b=$(bash t.sh)'
    [[ "$output" == *$'\036'* ]]
}

@test "commit_expand_script: a script behind a reserved or prefix word is read (#1202)" {
    _expand_tree
    for c in 'if true; then bash t.sh; fi' '{ bash t.sh; }' '! bash t.sh' 'command bash t.sh' \
        'env -u X FOO=1 bash t.sh' "env -S 'bash t.sh'" 'time -p bash t.sh' 'exec bash t.sh' \
        'timeout -s KILL 5 bash t.sh' 'sudo -u root -E -- bash t.sh' 'nohup bash t.sh' 'builtin . t.sh'; do
        run _expand "$c" "$BATS_TEST_TMPDIR"
        [[ "$output" == *MARK-TOP* ]] || { echo "not read: $c"; return 1; }
    done
    run _expand 'command -v bash t.sh' "$BATS_TEST_TMPDIR"
    [[ "$output" != *MARK-TOP* ]]
}

@test "commit_expand_script: every substitution of one command after a cd is expanded" {
    _expand_tree
    printf '%s\n' 'echo MARK-U' > "$BATS_TEST_TMPDIR/sub/u.sh"
    for c in 'cd sub; echo $(bash s.sh) `bash u.sh`' 'cd sub; echo `bash s.sh` $(bash u.sh)' \
             'cd sub; echo $(bash s.sh) $(bash u.sh)' 'cd sub; echo $(echo $(bash s.sh)) `bash u.sh`'; do
        run _expand "$c"
        [[ "$output" == *MARK-SUB* && "$output" == *MARK-U* ]] || { echo "dropped a body: $c"; return 1; }
    done
}

@test "commit_expand_script: a cd folds .. lexically and a relative base with .. is unresolved" {
    _expand_tree
    mkdir -p "$BATS_TEST_TMPDIR/other/deep"
    printf '%s\n' 'echo MARK-OTHER' > "$BATS_TEST_TMPDIR/other/t.sh"
    ln -s "$BATS_TEST_TMPDIR/other/deep" "$BATS_TEST_TMPDIR/lnk"
    run _expand 'cd lnk; cd ..; bash t.sh' "$BATS_TEST_TMPDIR"
    [[ "$output" == *MARK-TOP* && "$output" != *MARK-OTHER* && "$output" != *$'\036'* ]]
    run _expand 'cd lnk; cd ..; bash t.sh' rel
    [[ "$output" == *$'\036'* ]]
    run _expand 'cd sub; cd .; bash s.sh' rel
    [[ "$output" == *$'\036'* ]]
}

@test "commit_expand_script: with no DIR the base is the working directory, so cd .. resolves" {
    _expand_tree
    run _expand 'cd sub; cd ..; bash t.sh'
    [[ "$output" == *MARK-TOP* && "$output" != *$'\036'* ]]
    run _expand 'cd sub; cd .; bash s.sh'
    [[ "$output" == *MARK-SUB* && "$output" != *$'\036'* ]]
}

@test "commit_expand_script: a missing direct path is refused after a cd or when it is a .sh" {
    _expand_tree
    for c in 'make && ./build/app' 'cmake --build b && b/bin/tool' 'npm i && node_modules/.bin/x'; do
        run _expand "$c"
        [ "$output" = "$c" ] || { echo "refused a build-then-run: $c"; return 1; }
    done
    for c in './gone.sh' 'cd sub; ./gone.sh'; do
        run _expand "$c"
        [[ "$output" == *$'\036' ]] || { echo "not refused: $c"; return 1; }
    done
    for c in 'cd build && make && ./app' 'cd sub; ./gone'; do
        run _expand "$c"
        [ "$output" = "$c" ] || { echo "refused a build-then-run after a cd: $c"; return 1; }
    done
}

@test "commit_expand_script: a script in a directory that does not exist yet is no refusal" {
    _expand_tree
    for c in 'cd nowhere; bash s.sh' 'fetch u r && cd r && bash install.sh' 'mkdir r && cd r && bash install.sh'; do
        run _expand "$c"
        [ "$output" = "$c" ] || { echo "refused: $c"; return 1; }
    done
    run _expand 'cd sub; bash gone.sh'
    [[ "$output" == *$'\036' ]]
}

@test "commit_expand_script: a failed cd is no move unless && follows, and a quoted target is the same dir" {
    _expand_tree
    for c in 'cd nowhere; bash t.sh' 'cd nowhere || bash t.sh' 'cd t.sh; bash t.sh'; do
        run _expand "$c"
        [[ "$output" == *MARK-TOP* && "$output" != *$'\036'* ]] || { echo "moved on a failed cd: $c"; return 1; }
    done
    run _expand 'cd nowhere && bash t.sh'
    [ "$output" = 'cd nowhere && bash t.sh' ]
    run _expand 'cd "sub"; bash s.sh'
    [[ "$output" == *MARK-SUB* ]]
    run _expand "cd 'sub'; bash s.sh"
    [[ "$output" == *MARK-SUB* ]]
}

@test "commit_expand_script: lastpipe and CDPATH make the directory unknown" {
    _expand_tree
    for c in 'shopt -s lastpipe; echo | cd sub; bash s.sh' 'CDPATH=/x; cd sub; bash s.sh' \
             'export CDPATH=/x; cd sub; bash s.sh' 'CDPATH=/x cd sub; bash s.sh'; do
        run _expand "$c"
        [[ "$output" == *$'\036' ]] || { echo "not refused: $c"; return 1; }
    done
}

@test "commit_expand_script: a NUL in the first line skips only what bash runs" {
    _expand_tree
    printf '#!/bin/sh\0\n%s\n' 'echo MARK-DASH' > "$BATS_TEST_TMPDIR/nulsh"
    printf '#!/bin/bash\0\n%s\n' 'echo MARK-BASH' > "$BATS_TEST_TMPDIR/nulbash"
    chmod +x "$BATS_TEST_TMPDIR/nulsh" "$BATS_TEST_TMPDIR/nulbash"
    run _expand './nulsh'
    [[ "$output" == *MARK-DASH* ]]
    run _expand './nulbash'
    [[ "$output" != *MARK-BASH* ]]
    printf '#!/bin/sh\0\n%s\n' 'echo MARK-DASH2' > "$BATS_TEST_TMPDIR/d.sh"
    run _expand 'sh d.sh'
    [[ "$output" == *MARK-DASH2* ]]
}

@test "commit_expand_script: an oversized non-.sh text path is unresolved (#1199)" {
    _expand_tree
    { printf '#!/bin/sh\n'; head -c 300000 /dev/zero | tr '\0' '#'; echo; } > "$BATS_TEST_TMPDIR/configure"
    chmod +x "$BATS_TEST_TMPDIR/configure"
    run _expand './configure'
    [[ "$output" == *$'\036' ]]
}

@test "commit_expand_script: a file bash would still run is never skipped as binary or as too big" {
    _expand_tree
    printf '%s\n\0' 'echo MARK-NUL' > "$BATS_TEST_TMPDIR/nul.sh"
    { echo 'echo MARK-BIG'; head -c 300000 /dev/zero | tr '\0' '#'; echo; } > "$BATS_TEST_TMPDIR/big.sh"
    chmod +x "$BATS_TEST_TMPDIR/nul.sh" "$BATS_TEST_TMPDIR/big.sh"
    for c in './nul.sh' '. ./nul.sh' 'bash nul.sh'; do
        run _expand "$c"
        [[ "$output" == *MARK-NUL* && "$output" != *$'\036'* ]] || { echo "NUL file skipped: $c"; return 1; }
    done
    for c in './big.sh' '. ./big.sh' 'bash big.sh'; do
        run _expand "$c"
        [[ "$output" == *$'\036' && "$output" != *MARK-BIG* ]] || { echo "oversized not refused: $c"; return 1; }
    done
    printf '\0abc\n' > "$BATS_TEST_TMPDIR/bin.dat"
    chmod +x "$BATS_TEST_TMPDIR/bin.dat"
    run _expand './bin.dat'
    [ "$output" = './bin.dat' ]
}

@test "commit_expand_script: a cd in a pipeline or in the background does not move the shell" {
    _expand_tree
    for c in 'cd sub | cat; bash t.sh' 'cd sub & bash t.sh' 'echo x | cd sub; bash t.sh'; do
        run _expand "$c"
        [[ "$output" == *MARK-TOP* && "$output" != *$'\036'* ]] || { echo "cd moved the shell: $c"; return 1; }
    done
    run _expand 'cd sub && bash s.sh'
    [[ "$output" == *MARK-SUB* ]]
    run _expand 'cd sub || exit; bash s.sh'
    [[ "$output" == *MARK-SUB* ]]
}

@test "commit_expand_script: dot, source and a direct path are expanded" {
    _expand_tree
    for c in '. ./t.sh' 'source t.sh' './t.sh' 'cd sub; ../t.sh'; do
        run _expand "$c"
        [[ "$output" == *MARK-TOP* && "$output" != *$'\036'* ]] || { echo "not expanded: $c"; return 1; }
    done
}

@test "commit_expand_script: an unknown directory or an unreadable file ends in a separator byte" {
    _expand_tree
    for c in 'cd "$X"; bash s.sh' 'cd; bash t.sh' 'cd -; bash t.sh' \
             'cd sub; bash gone.sh' '. ./gone.sh' './gone.sh' 'source gone.sh'; do
        run _expand "$c"
        [[ "$output" == *$'\036' ]] || { echo "not refused: $c"; return 1; }
    done
    run _expand 'bash s.sh' sub 0
    [[ "$output" == *$'\036' ]]
    run _expand 'bash t.sh' '' 0
    [[ "$output" == *$'\036' ]]
    run _expand "bash $BATS_TEST_TMPDIR/t.sh" '' 0
    [[ "$output" == *MARK-TOP* && "$output" != *$'\036'* ]]
}

# --- #1199: wrappers around cd, a failed cd && chain, set -P, the sourcepath lookup -------------

@test "commit_expand_script: builtin cd and command cd leave the directory unknown" {
    _expand_tree
    for c in 'builtin cd sub; bash t.sh' 'command cd sub; bash t.sh' 'command -p cd sub; bash t.sh'; do
        run _expand "$c"
        [[ "$output" == *$'\036'* ]] || { echo "dir still known: $c"; return 1; }
    done
    run _expand 'command -v cd; bash t.sh'
    [[ "$output" == *MARK-TOP* && "$output" != *$'\036'* ]]
}

@test "commit_expand_script: eval cd and a function body with cd leave the directory unknown" {
    _expand_tree
    for c in 'eval cd sub; bash t.sh' 'f() { cd sub; }; f; bash t.sh' 'function f { echo; cd sub; }; f; bash t.sh'; do
        run _expand "$c"
        [[ "$output" == *$'\036'* ]] || { echo "dir still known: $c"; return 1; }
    done
    run _expand 'f() { cd sub; }; bash t.sh'
    [[ "$output" == *MARK-TOP* && "$output" != *$'\036'* ]]
}

@test "commit_expand_script: a move past a failed cd && is undone where the chain ends" {
    _expand_tree
    for c in 'cd nowhere && true; bash t.sh' 'cd nowhere && x || bash t.sh' 'cd nowhere && a | b; bash t.sh'; do
        run _expand "$c"
        [[ "$output" == *MARK-TOP* ]] || { echo "leaked: $c"; return 1; }
    done
    run _expand 'cd nowhere && true && bash t.sh'
    [ "$output" = 'cd nowhere && true && bash t.sh' ]
}

@test "commit_expand_script: after set -P cd .. follows the physical parent of a link" {
    _expand_tree
    mkdir -p "$BATS_TEST_TMPDIR/other/deep"
    printf '%s\n' 'echo MARK-OTHER' > "$BATS_TEST_TMPDIR/other/t.sh"
    ln -s "$BATS_TEST_TMPDIR/other/deep" "$BATS_TEST_TMPDIR/lnk"
    run _expand 'set -P; cd lnk; cd ..; bash t.sh' "$BATS_TEST_TMPDIR"
    [[ "$output" == *MARK-OTHER* && "$output" != *MARK-TOP* ]]
    run _expand 'set -o physical; cd lnk; cd ..; bash t.sh' "$BATS_TEST_TMPDIR"
    [[ "$output" == *MARK-OTHER* && "$output" != *MARK-TOP* ]]
    run _expand 'set -e; cd lnk; cd ..; bash t.sh' "$BATS_TEST_TMPDIR"
    [[ "$output" == *MARK-TOP* && "$output" != *MARK-OTHER* ]]
}

@test "commit_expand_script: a slash-less source name is read from PATH before the tracked directory" {
    _expand_tree
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    printf '%s\n' 'echo MARK-PATH' > "$BATS_TEST_TMPDIR/bin/t.sh"
    PATH="$BATS_TEST_TMPDIR/bin:$PATH" run _expand 'source t.sh'
    [[ "$output" == *MARK-PATH* && "$output" != *MARK-TOP* ]]
    PATH="$BATS_TEST_TMPDIR/bin:$PATH" run _expand 'source ./t.sh'
    [[ "$output" == *MARK-TOP* && "$output" != *MARK-PATH* ]]
    PATH="$BATS_TEST_TMPDIR/bin:$PATH" run _expand 'shopt -u sourcepath; source t.sh'
    [[ "$output" == *MARK-TOP* && "$output" != *MARK-PATH* ]]
}

@test "commit_expand_script: what is no readable script is returned unchanged" {
    _expand_tree
    for c in 'bash gone.sh' 'bash -n t.sh' '/usr/bin/true' 'source ~/x' '. "$f"' 'echo cd sub'; do
        run _expand "$c"
        [ "$output" = "$c" ] || { echo "changed: $c"; return 1; }
    done
}
