#!/usr/bin/env bats
#
# Unit tests for ai_clients/claude/hooks/lib/dispatch_claims.sh — the agent-vs-agent claims
# registry (dotfiles-linux-dev#405 scope 1).
#
# Strategy: the lib is SOURCED (it is a library, not a hook), against a throwaway real git repo
# so `git rev-parse --git-common-dir` has a real answer and the registry lands in a real, shared
# directory. `claim_files` makes no API call on the normal path (scope 5); the only read it ever
# makes is the live confirmation of a cache-nominated open-PR holder (#1091), served by the
# `pr_stub` gh stub below. `refresh_pr_held_paths` takes the gate via `declare -F
# gate_free_surface`, so a plain shell function stands in for it.
#
# The race test is the load-bearing one and it is a REAL race: N background subshells, each a
# separate process calling claim_files on the same path, joined with `wait`. A sequential
# "claim twice" test would pass against a check-then-append implementation with no lock at all.
#
# Run locally:  bats tests/dispatch_claims.bats

setup() {
    LIB="$(cd "$BATS_TEST_DIRNAME/.." && pwd)/ai_clients/claude/hooks/lib/dispatch_claims.sh"
    TEST_TMP="$(mktemp -d)"
    cd "$TEST_TMP" || return 1
    git init -q -b main .
    git config user.email t@t && git config user.name t
    git commit -q --allow-empty -m init
    # shellcheck source=/dev/null
    source "$LIB"
}

teardown() {
    rm -rf "$TEST_TMP"
}

@test "a graphql call that falls back from gh to curl logs two requests (#922)" {
    export GH_BUDGET_SPEND_LOG="$TEST_TMP/spend.tsv" GH_TOKEN=t
    gh() { return 1; }
    curl() { echo '{}'; }
    run _dispatch_forge_call graphql '{x}'
    [ "$status" -eq 0 ]
    [ "$(wc -l <"$GH_BUDGET_SPEND_LOG")" -eq 2 ]
}

refute() {
    run "$@"
    [ "$status" -ne 0 ]
}

# --- the registry's happy path -------------------------------------------------------------

@test "a free path is CLAIMED and recorded in the shared git common dir" {
    run claim_files 405 "a/b.sh"
    [ "$status" -eq 0 ]
    [ "$output" = "CLAIMED" ]
    [ -s "$TEST_TMP/.git/dispatch-claims.tsv" ]
    run cut -f2,3 "$TEST_TMP/.git/dispatch-claims.tsv"
    [ "$output" = "405	a/b.sh" ]
}

@test "the registry is shared by every worktree of the repo, not per worktree" {
    claim_files 405 "a/b.sh"
    git worktree add -q "$TEST_TMP/wt" -b other main
    cd "$TEST_TMP/wt" || return 1
    # A second worktree resolves the same common dir, so it sees the first agent's claim.
    run dispatch_claimed_issues
    [ "$output" = "405" ]
    run claim_files 406 "a/b.sh"
    [ "$status" -ne 0 ]
    [ "$output" = "HELD:#405:a/b.sh" ]
}

@test "re-claiming a path this same issue already holds is idempotent" {
    claim_files 405 "a/b.sh"
    run claim_files 405 "a/b.sh" "a/c.sh"
    [ "$status" -eq 0 ]
    [ "$output" = "CLAIMED" ]
    run cut -f2,3 "$TEST_TMP/.git/dispatch-claims.tsv"
    [ "${#lines[@]}" -eq 2 ]
}

@test "release_claims frees the path for another issue" {
    claim_files 405 "a/b.sh"
    release_claims 405
    run dispatch_claimed_issues
    [ -z "$output" ]
    run claim_files 406 "a/b.sh"
    [ "$status" -eq 0 ]
    [ "$output" = "CLAIMED" ]
}

@test "release_claims leaves every other issue's claims alone" {
    claim_files 405 "a/b.sh"
    claim_files 406 "c/d.sh"
    release_claims 405
    run dispatch_claimed_issues
    [ "$output" = "406" ]
}

# --- the race: exactly one winner ----------------------------------------------------------

@test "a two-agent race on one path produces exactly one CLAIMED" {
    # Two real processes, started together, both claiming the same path.
    ( claim_files 405 "a/b.sh" >"$TEST_TMP/out.405" 2>&1 ) &
    ( claim_files 406 "a/b.sh" >"$TEST_TMP/out.406" 2>&1 ) &
    wait

    run grep -lx CLAIMED "$TEST_TMP/out.405" "$TEST_TMP/out.406"
    [ "${#lines[@]}" -eq 1 ]
    run grep -h '^HELD:' "$TEST_TMP/out.405" "$TEST_TMP/out.406"
    [ "${#lines[@]}" -eq 1 ]
    # And the registry holds the winner only — never both.
    run cut -f2 "$TEST_TMP/.git/dispatch-claims.tsv"
    [ "${#lines[@]}" -eq 1 ]
}

@test "an eight-agent race on one path still produces exactly one CLAIMED" {
    # The measured batch size (dotfiles-linux-dev#405 scope 1: 8 agents in one blueprintx round).
    local i
    for i in 1 2 3 4 5 6 7 8; do
        ( claim_files "50$i" "a/b.sh" >"$TEST_TMP/out.$i" 2>&1 ) &
    done
    wait
    run grep -lx CLAIMED "$TEST_TMP"/out.*
    [ "${#lines[@]}" -eq 1 ]
    run cut -f2 "$TEST_TMP/.git/dispatch-claims.tsv"
    [ "${#lines[@]}" -eq 1 ]
}

@test "a racer that loses on the SECOND path claims nothing at all" {
    # All-or-nothing: a partial claim would leave the loser holding one path of a surface it
    # was refused, which is a deadlock nobody releases.
    claim_files 405 "second.sh"
    run claim_files 406 "first.sh" "second.sh"
    [ "$status" -ne 0 ]
    [ "$output" = "HELD:#405:second.sh" ]
    # Status 1 only: a grep error (exit 2) must not pass as "not found".
    run grep -qF $'\t406\t' "$TEST_TMP/.git/dispatch-claims.tsv"
    [ "$status" -eq 1 ]
}

# --- a path an open PR already holds -------------------------------------------------------

# `gh` is a stub on PATH driven by files in $PRSTUB (#1091): open-prs.json (the open-PR list),
# files-<N>.json (that PR's files) and a fail-gh switch. GH_TOKEN is unset so a failing `gh` can
# never fall through to a real `curl` against GitHub, and DISPATCH_PR_REPO names the repo because
# the throwaway git repo has no `origin`.
pr_stub() {
    PRSTUB="$TEST_TMP/prstub"
    mkdir -p "$PRSTUB/bin"
    cat >"$PRSTUB/bin/gh" <<'SH'
#!/bin/bash
echo "$*" >>"$PRSTUB/gh-calls"
[ -e "$PRSTUB/fail-gh" ] && exit 1
case "$*" in
*pulls/*/files*) cat "$PRSTUB/files-$(sed -E 's#.*pulls/([0-9]+)/files.*#\1#' <<<"$*").json" ;;
*pulls*) cat "$PRSTUB/open-prs.json" ;;
esac
SH
    chmod +x "$PRSTUB/bin/gh"
    export PRSTUB PATH="$PRSTUB/bin:$PATH" DISPATCH_PR_REPO=o/r
    unset GH_TOKEN GITHUB_TOKEN
    echo '[]' >"$PRSTUB/open-prs.json"
}

open_pr_holds() {
    printf '[{"number":%s}]' "$1" >"$PRSTUB/open-prs.json"
    printf '[{"filename":"%s"}]' "$2" >"$PRSTUB/files-$1.json"
}

@test "a path held by an open PR is refused, naming the holder" {
    pr_stub
    open_pr_holds 9 "a/b.sh"
    printf 'open-pr\t%s\n' "a/b.sh" >"$TEST_TMP/.git/pr-held-paths.tsv"
    run claim_files 405 "a/b.sh"
    [ "$status" -ne 0 ]
    [ "$output" = "HELD:open-pr:a/b.sh" ]
}

@test "a stale cache whose holder PR already merged is CLAIMED (#1091)" {
    # The cache still names the path, but the live read shows no open PR at all.
    pr_stub
    printf 'open-pr\t%s\n' "a/b.sh" >"$TEST_TMP/.git/pr-held-paths.tsv"
    run claim_files 405 "a/b.sh"
    [ "$status" -eq 0 ]
    [ "$output" = "CLAIMED" ]
    grep -q 'pulls?state=open' "$PRSTUB/gh-calls"
}

@test "a stale cache is CLAIMED when open PRs exist but none touches the path (#1091)" {
    pr_stub
    open_pr_holds 9 "other/file.sh"
    printf 'open-pr\t%s\n' "a/b.sh" >"$TEST_TMP/.git/pr-held-paths.tsv"
    run claim_files 405 "a/b.sh"
    [ "$status" -eq 0 ]
    [ "$output" = "CLAIMED" ]
}

@test "a stale cache with a failing live read is UNKNOWN, never CLAIMED or HELD (#1091)" {
    pr_stub
    touch "$PRSTUB/fail-gh"
    printf 'open-pr\t%s\n' "a/b.sh" >"$TEST_TMP/.git/pr-held-paths.tsv"
    run claim_files 405 "a/b.sh"
    [ "$status" -ne 0 ]
    [ "$output" = "UNKNOWN" ]
    # Nothing was recorded: an undecided claim must not leave a half-granted one behind.
    [ ! -s "$TEST_TMP/.git/dispatch-claims.tsv" ]
}

@test "an empty live read is UNKNOWN, not read as no open PRs (#1091)" {
    pr_stub
    : >"$PRSTUB/open-prs.json"
    printf 'open-pr\t%s\n' "a/b.sh" >"$TEST_TMP/.git/pr-held-paths.tsv"
    run claim_files 405 "a/b.sh"
    [ "$status" -ne 0 ]
    [ "$output" = "UNKNOWN" ]
}

@test "a cache nomination with no repo to read live is UNKNOWN (#1091)" {
    pr_stub
    unset DISPATCH_PR_REPO
    printf 'open-pr\t%s\n' "a/b.sh" >"$TEST_TMP/.git/pr-held-paths.tsv"
    run claim_files 405 "a/b.sh"
    [ "$status" -ne 0 ]
    [ "$output" = "UNKNOWN" ]
}

@test "the repo to read live comes from origin when DISPATCH_PR_REPO is unset (#1091)" {
    pr_stub
    unset DISPATCH_PR_REPO
    git remote add origin git@github.com:acme/widgets.git
    run _dispatch_pr_slug
    [ "$output" = "acme/widgets" ]
    git remote set-url origin https://github.com/acme/widgets.git
    run _dispatch_pr_slug
    [ "$output" = "acme/widgets" ]
}

@test "a path the cache does not nominate costs no API call at all (#1091)" {
    pr_stub
    printf 'open-pr\t%s\n' "x/y.sh" >"$TEST_TMP/.git/pr-held-paths.tsv"
    run claim_files 405 "a/b.sh"
    [ "$status" -eq 0 ]
    [ "$output" = "CLAIMED" ]
    [ ! -e "$PRSTUB/gh-calls" ]
}

@test "the PR held-paths read is exact-path, never a prefix match" {
    # Same rule free_classify_files enforces (dotfiles-linux-dev#340): a directory-level match
    # reported 9 of 11 candidates as colliding when the exact recount said 97% free.
    pr_stub
    printf 'open-pr\t%s\n' "a/b.sh" >"$TEST_TMP/.git/pr-held-paths.tsv"
    run claim_files 405 "a/b.sh.orig"
    [ "$status" -eq 0 ]
    [ "$output" = "CLAIMED" ]
}

@test "refresh_pr_held_paths writes the gate's held union once, with no per-agent gh call" {
    gate_free_surface() {
        FREE_STATUS=ok
        FREE_HELD_PATHS="$(printf 'x/y.sh\nz/w.py\n')"
        GATE_CALLS=$((${GATE_CALLS:-0} + 1))
    }
    GATE_CALLS=0
    refresh_pr_held_paths acme widgets
    [ "$GATE_CALLS" -eq 1 ]
    run cut -f2 "$TEST_TMP/.git/pr-held-paths.tsv"
    [ "${#lines[@]}" -eq 2 ]
    # Every subsequent claim reads that file and never the gate again (the open PR is confirmed
    # live, #1091, which is a REST read of its own, not the gate).
    pr_stub
    open_pr_holds 9 "x/y.sh"
    run claim_files 405 "x/y.sh"
    [ "$output" = "HELD:open-pr:x/y.sh" ]
}

@test "refresh_pr_held_paths fails closed when the gate itself fails" {
    gate_free_surface() {
        FREE_STATUS=unknown
        FREE_HELD_PATHS=""
        return 1
    }
    refute refresh_pr_held_paths acme widgets
    # Never a written-but-empty file, which every later claim would read as "nothing is held".
    [ ! -e "$TEST_TMP/.git/pr-held-paths.tsv" ]
}

# --- fail-closed and self-healing ----------------------------------------------------------

@test "a claim with no paths is UNKNOWN, never a granted empty claim" {
    run claim_files 405
    [ "$status" -ne 0 ]
    [ "$output" = "UNKNOWN" ]
}

@test "an undecidable claim (no flock on PATH) is UNKNOWN, never CLAIMED" {
    # Fail CLOSED: a claim that cannot be proven exclusive must not read as granted — that is
    # the input that puts two agents in one file. PATH is emptied for the CALL only, in a child
    # process: emptying it in the test body itself takes mkdir/rm down with it, including
    # teardown's.
    mkdir -p "$TEST_TMP/emptybin"
    run env PATH="$TEST_TMP/emptybin" /bin/bash -c \
        'cd "$2" || exit 9; . "$1"; claim_files 405 a/b.sh' _ "$LIB" "$TEST_TMP"
    [ "$status" -ne 0 ]
    [ "$output" = "UNKNOWN" ]
}

@test "a claim outside a git repo is UNKNOWN, never CLAIMED" {
    # A directory under $TEST_TMP would resolve upward to its repo, so this one is a sibling
    # temp dir with no repo above it at all.
    NOREPO="$(mktemp -d)"
    cd "$NOREPO" || return 1
    run claim_files 405 "a/b.sh"
    rm -rf "$NOREPO"
    [ "$status" -ne 0 ]
    [ "$output" = "UNKNOWN" ]
}

@test "a claim past its TTL stops holding its paths" {
    # A killed agent never calls release_claims. Without expiry the registry reads
    # "everything is in flight" forever, and a guard that never fires is dotfiles-linux-dev#404
    # with a different cause.
    claim_files 405 "a/b.sh"
    DISPATCH_CLAIM_TTL=0
    run dispatch_claimed_issues
    [ -z "$output" ]
    run claim_files 406 "a/b.sh"
    [ "$status" -eq 0 ]
    [ "$output" = "CLAIMED" ]
}

@test "a live claim is not expired by a generous TTL" {
    claim_files 405 "a/b.sh"
    DISPATCH_CLAIM_TTL=7200
    run dispatch_claimed_issues
    [ "$output" = "405" ]
}

@test "the concurrency cap default is the measured 8, and is overridable" {
    # Sourced with the variable explicitly unset, so an ambient DISPATCH_MAX_CONCURRENT in the
    # runner's own environment cannot make this assert something other than the default.
    run /bin/bash -c 'unset DISPATCH_MAX_CONCURRENT; . "$1"; echo "$DISPATCH_MAX_CONCURRENT"' _ "$LIB"
    [ "$output" = "8" ]
    run /bin/bash -c 'DISPATCH_MAX_CONCURRENT=3; . "$1"; echo "$DISPATCH_MAX_CONCURRENT"' _ "$LIB"
    [ "$output" = "3" ]
}

# --- the shared review-ask budget (dotfiles-linux-dev#548) --------------------------------------

@test "the first review ask is GRANTED and recorded in the shared git common dir" {
    run claim_review_ask
    [ "$status" -eq 0 ]
    [ "$output" = "GRANTED" ]
    [ -s "$TEST_TMP/.git/dispatch-review-ask.tsv" ]
}

@test "a second ask inside the TTL window is BUSY, from any reader" {
    claim_review_ask
    run claim_review_ask
    [ "$status" -ne 0 ]
    [ "$output" = "BUSY" ]
}

@test "the ask budget is shared by every worktree of the repo, not per worktree" {
    claim_review_ask
    git worktree add -q "$TEST_TMP/wt-ask" -b other-ask main
    cd "$TEST_TMP/wt-ask" || return 1
    # A subagent in its own worktree sees the orchestrator's ask and is refused too.
    run claim_review_ask
    [ "$status" -ne 0 ]
    [ "$output" = "BUSY" ]
}

@test "an ask past DISPATCH_REVIEW_ASK_TTL is GRANTED again" {
    claim_review_ask
    DISPATCH_REVIEW_ASK_TTL=0
    run claim_review_ask
    [ "$status" -eq 0 ]
    [ "$output" = "GRANTED" ]
}

@test "an undecidable ask (no flock on PATH) is UNKNOWN, never GRANTED" {
    mkdir -p "$TEST_TMP/emptybin"
    run env PATH="$TEST_TMP/emptybin" /bin/bash -c \
        'cd "$2" || exit 9; . "$1"; claim_review_ask' _ "$LIB" "$TEST_TMP"
    [ "$status" -ne 0 ]
    [ "$output" = "UNKNOWN" ]
}

@test "the review-ask TTL default is the tick cadence, and is overridable" {
    run /bin/bash -c 'unset DISPATCH_REVIEW_ASK_TTL; . "$1"; echo "$DISPATCH_REVIEW_ASK_TTL"' _ "$LIB"
    [ "$output" = "1200" ]
    run /bin/bash -c 'DISPATCH_REVIEW_ASK_TTL=60; . "$1"; echo "$DISPATCH_REVIEW_ASK_TTL"' _ "$LIB"
    [ "$output" = "60" ]
    run /bin/bash -c 'DISPATCH_REVIEW_ASK_TTL=10m; . "$1"; echo "$DISPATCH_REVIEW_ASK_TTL"' _ "$LIB"
    [ "$output" = "1200" ]
    run /bin/bash -c 'DISPATCH_REVIEW_ASK_TTL=abc; . "$1"; echo "$DISPATCH_REVIEW_ASK_TTL"' _ "$LIB"
    [ "$output" = "1200" ]
}

@test "the UNDECLARED token matches the one dispatch_plan.py emits" {
    # One word, two languages: the planner emits it in its exclusion reason and the guard greps
    # for it. Pinning both sides to the same literal here is what keeps them from drifting.
    [ "$DISPATCH_UNDECLARED_TOKEN" = "UNDECLARED" ]
    run grep -c "^UNDECLARED_TOKEN = \"$DISPATCH_UNDECLARED_TOKEN\"$" \
        "$(cd "$BATS_TEST_DIRNAME/.." && pwd)/ai_clients/claude/hooks/lib/dispatch_plan.py"
    [ "$output" = "1" ]
}

# --- forge-aware HELD (dotfiles-linux-dev#715) ---------------------------------------------
# `gh` and `curl` are stubs on PATH driven by files in $STUB: graphql.json (cards), branches.json,
# issue-<N>.json (REST issue body), and fail-gh / fail-curl switches. Calls are counted.

forge_stub() {
    STUB="$TEST_TMP/stub"
    mkdir -p "$STUB/bin"
    cat >"$STUB/bin/gh" <<'SH'
#!/bin/bash
echo x >>"$STUB/gh-calls"
[ -e "$STUB/fail-gh" ] && exit 1
case "$*" in
*graphql*) cat "$STUB/graphql.json" ;;
*branches*) cat "$STUB/branches.json" ;;
*issues/*) cat "$STUB/issue-$(sed -E 's#.*issues/([0-9]+).*#\1#' <<<"$*").json" ;;
esac
SH
    cat >"$STUB/bin/curl" <<'SH'
#!/bin/bash
echo x >>"$STUB/curl-calls"
[ -e "$STUB/fail-curl" ] && exit 1
args="$*"
case "$args" in
*graphql*) cat "$STUB/graphql.json" ;;
*branches*) cat "$STUB/branches.json" ;;
*issues/*) cat "$STUB/issue-$(sed -E 's#.*issues/([0-9]+).*#\1#' <<<"$args").json" ;;
esac
SH
    chmod +x "$STUB/bin/gh" "$STUB/bin/curl"
    export STUB PATH="$STUB/bin:$PATH" GH_TOKEN=t
    echo '{"data":{"repository":{"issues":{"nodes":[]}}}}' >"$STUB/graphql.json"
    echo '[]' >"$STUB/branches.json"
}

card_in_progress() {
    printf '{"data":{"repository":{"issues":{"nodes":[{"number":%s,"projectItems":{"nodes":[{"fieldValueByName":{"name":"In progress"}}]}}]}}}}' \
        "$1" >"$STUB/graphql.json"
}

issue_surface() {
    # shellcheck disable=SC2016
    jq -n --arg b "$(printf '## s\n\n```surface\n%s\n```\n' "$2")" '{body:$b}' >"$STUB/issue-$1.json"
}

@test "a path in the surface of an In-progress card with no local worktree is HELD" {
    forge_stub
    card_in_progress 77
    issue_surface 77 "a/b.sh"
    run refresh_elsewhere_held_paths o r
    [ "$status" -eq 0 ]
    run claim_files 5 "a/b.sh"
    [ "$status" -ne 0 ]
    [ "$output" = "HELD:elsewhere#77:a/b.sh" ]
}

@test "a pushed branch named for an issue, with no local worktree, holds that issue's surface" {
    forge_stub
    echo '[{"name":"main"},{"name":"feat/x-78"}]' >"$STUB/branches.json"
    issue_surface 78 "c/d.sh"
    refresh_elsewhere_held_paths o r
    run claim_files 5 "c/d.sh"
    [ "$output" = "HELD:elsewhere#78:c/d.sh" ]
}

@test "an issue with a LOCAL worktree is not held as elsewhere" {
    forge_stub
    card_in_progress 79
    issue_surface 79 "e/f.sh"
    git worktree add -q -b feat/y-79 "$TEST_TMP/wt79"
    refresh_elsewhere_held_paths o r
    run claim_files 5 "e/f.sh"
    [ "$status" -eq 0 ]
    [ "$output" = "CLAIMED" ]
}

@test "the issue's own claim is never HELD by its own forge marker" {
    forge_stub
    card_in_progress 80
    issue_surface 80 "g/h.sh"
    refresh_elsewhere_held_paths o r
    run claim_files 80 "g/h.sh"
    [ "$output" = "CLAIMED" ]
}

@test "gh failing falls back to the REST API" {
    forge_stub
    card_in_progress 81
    issue_surface 81 "i/j.sh"
    touch "$STUB/fail-gh"
    run refresh_elsewhere_held_paths o r
    [ "$status" -eq 0 ]
    [ -s "$STUB/curl-calls" ]
    run claim_files 5 "i/j.sh"
    [ "$output" = "HELD:elsewhere#81:i/j.sh" ]
}

@test "both transports failing never blocks: local claim works and a pending marker is left" {
    forge_stub
    touch "$STUB/fail-gh" "$STUB/fail-curl"
    run refresh_elsewhere_held_paths o r
    [ "$status" -ne 0 ]
    [ -s "$TEST_TMP/.git/forge-pending" ]
    run claim_files 5 "k/l.sh"
    [ "$status" -eq 0 ]
    [ "$output" = "CLAIMED" ]
}

@test "a retry inside the backoff window makes no forge call; once due it reconciles" {
    forge_stub
    touch "$STUB/fail-gh" "$STUB/fail-curl"
    refresh_elsewhere_held_paths o r || true
    rm -f "$STUB/gh-calls" "$STUB/curl-calls"
    run refresh_elsewhere_held_paths o r
    [ "$output" = "BACKOFF" ]
    [ ! -e "$STUB/gh-calls" ]
    rm "$STUB/fail-gh" "$STUB/fail-curl"
    printf '1\t%s\n' "$(($(date +%s) - 3600))" >"$TEST_TMP/.git/forge-pending"
    card_in_progress 82
    issue_surface 82 "m/n.sh"
    run refresh_elsewhere_held_paths o r
    [ "$status" -eq 0 ]
    [ ! -e "$TEST_TMP/.git/forge-pending" ]
}

@test "backoff grows 1, 2, 5, 10 minutes and then holds at 10" {
    run bash -c '. "$1"; for n in 1 2 3 4 9; do _dispatch_forge_backoff "$n"; done | paste -sd" "' _ "$LIB"
    [ "$output" = "60 120 300 600 600" ]
}

@test "a cross-machine conflict is reported and the local claim is left alone" {
    forge_stub
    claim_files 5 "o/p.sh"
    card_in_progress 83
    issue_surface 83 "o/p.sh"
    run refresh_elsewhere_held_paths o r
    [[ "$output" == *"CONFLICT:#5:#83:o/p.sh"* ]]
    grep -q "$(printf '\t5\to/p.sh')" "$TEST_TMP/.git/dispatch-claims.tsv"
}

@test "no hostname is written into any registry file" {
    forge_stub
    card_in_progress 84
    issue_surface 84 "q/r.sh"
    refresh_elsewhere_held_paths o r
    claim_files 5 "s/t.sh"
    run grep -rlF "$(hostname)" "$TEST_TMP/.git/dispatch-claims.tsv" "$TEST_TMP/.git/elsewhere-held-paths.tsv"
    [ "$status" -ne 0 ]
}

# --- review findings on #718 ---------------------------------------------------------------

@test "a surface pattern held elsewhere blocks a concrete path it covers" {
    forge_stub
    card_in_progress 85
    issue_surface 85 "  docs/*  "
    refresh_elsewhere_held_paths o r
    run claim_files 5 "docs/readme.md"
    [ "$status" -ne 0 ]
    [ "$output" = "HELD:elsewhere#85:docs/readme.md" ]
    run claim_files 5 "src/readme.md"
    [ "$output" = "CLAIMED" ]
}

@test "a malformed forge read keeps the previous file and leaves the pending marker" {
    forge_stub
    card_in_progress 86
    issue_surface 86 "u/v.sh"
    refresh_elsewhere_held_paths o r
    : >"$STUB/issue-86.json"
    rm -f "$TEST_TMP/.git/forge-pending"
    run refresh_elsewhere_held_paths o r
    [ "$status" -ne 0 ]
    [ -s "$TEST_TMP/.git/forge-pending" ]
    run claim_files 5 "u/v.sh"
    [ "$output" = "HELD:elsewhere#86:u/v.sh" ]
}

@test "an empty branch read is a failure, not an empty hold list" {
    forge_stub
    : >"$STUB/branches.json"
    run refresh_elsewhere_held_paths o r
    [ "$status" -ne 0 ]
    [ -s "$TEST_TMP/.git/forge-pending" ]
}

@test "later GraphQL pages are followed, and a card with more project items fails closed" {
    forge_stub
    cat >"$STUB/bin/gh" <<'SH'
#!/bin/bash
case "$*" in
*graphql*after*) cat "$STUB/graphql-2.json" ;;
*graphql*) cat "$STUB/graphql-1.json" ;;
*branches*) echo '[]' ;;
*issues/*) cat "$STUB/issue-$(sed -E 's#.*issues/([0-9]+).*#\1#' <<<"$*").json" ;;
esac
SH
    page() {
        printf '{"data":{"repository":{"issues":{"pageInfo":{"hasNextPage":%s,"endCursor":"c1"},"nodes":[{"number":%s,"projectItems":{"pageInfo":{"hasNextPage":%s},"nodes":[{"fieldValueByName":{"name":"In progress"}}]}}]}}}}' "$1" "$2" "$3"
    }
    page true 87 false >"$STUB/graphql-1.json"
    page false 88 false >"$STUB/graphql-2.json"
    issue_surface 87 "w/x.sh"
    issue_surface 88 "y/z.sh"
    run refresh_elsewhere_held_paths o r
    [ "$status" -eq 0 ]
    run claim_files 5 "y/z.sh"
    [ "$output" = "HELD:elsewhere#88:y/z.sh" ]
    page false 89 true >"$STUB/graphql-1.json"
    rm -f "$TEST_TMP/.git/elsewhere-held-paths.tsv"
    run refresh_elsewhere_held_paths o r
    [ "$status" -ne 0 ]
}

@test "concurrent refreshes each publish a complete file" {
    forge_stub
    card_in_progress 90
    issue_surface 90 "p/q.sh"
    for _ in 1 2 3 4; do refresh_elsewhere_held_paths o r & done
    wait
    [ "$(wc -l <"$TEST_TMP/.git/elsewhere-held-paths.tsv")" -eq 1 ]
    run ls "$TEST_TMP/.git"
    [[ "$output" != *tsv.* ]]
}

@test "every remote holder of a path is reported, and an expired local claim is not" {
    forge_stub
    claim_files 5 "o/p.sh"
    printf '1\t6\told/gone.sh\n' >>"$TEST_TMP/.git/dispatch-claims.tsv"
    printf '{"data":{"repository":{"issues":{"nodes":[%s,%s]}}}}' \
        '{"number":77,"projectItems":{"nodes":[{"fieldValueByName":{"name":"In progress"}}]}}' \
        '{"number":83,"projectItems":{"nodes":[{"fieldValueByName":{"name":"In progress"}}]}}' >"$STUB/graphql.json"
    issue_surface 77 "o/p.sh
old/gone.sh"
    issue_surface 83 "o/*"
    run refresh_elsewhere_held_paths o r
    [[ "$output" == *"CONFLICT:#5:#77:o/p.sh"* ]]
    [[ "$output" == *"CONFLICT:#5:#83:o/p.sh"* ]]
    [[ "$output" != *"old/gone.sh"* ]]
}

# --- hardening (dotfiles-linux-dev#725) ----------------------------------------------------

@test "the REST fallback never puts the token on curl's argv but still delivers the header" {
    forge_stub
    touch "$STUB/fail-gh"
    cat >"$STUB/bin/curl" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >>"$STUB/curl-argv"
cat >>"$STUB/curl-stdin"
case "$*" in
*graphql*) cat "$STUB/graphql.json" ;;
*branches*) cat "$STUB/branches.json" ;;
esac
SH
    chmod +x "$STUB/bin/curl"
    export GH_TOKEN=s3cr3t-token-725
    run _dispatch_forge_call get repos/o/r/issues/1
    [ "$status" -eq 0 ]
    run _dispatch_forge_call list repos/o/r/branches
    [ "$status" -eq 0 ]
    run _dispatch_forge_call graphql '{x}'
    [ "$status" -eq 0 ]
    [ -s "$STUB/curl-argv" ]
    # every call must ask curl to read its headers from stdin, or auth is silently lost
    [ "$(grep -c -e '-H @-' "$STUB/curl-argv")" -eq 3 ]
    run grep -c "s3cr3t-token-725" "$STUB/curl-argv"
    [ "$output" = "0" ]
    [ "$(grep -c '^Authorization: Bearer s3cr3t-token-725$' "$STUB/curl-stdin")" -eq 3 ]
}

@test "a surface token with no literal path component holds nothing" {
    forge_stub
    card_in_progress 90
    issue_surface 90 "**"
    run refresh_elsewhere_held_paths o r
    [[ "$output" == *"rejected surface token"* ]]
    run claim_files 5 "any/path.sh" "other/two.sh"
    [ "$output" = "CLAIMED" ]
    card_in_progress 91
    issue_surface 91 "*/?"
    refresh_elsewhere_held_paths o r
    run claim_files 5 "other/path.sh"
    [ "${lines[-1]}" = "CLAIMED" ]
}

@test "a mixed surface keeps the literal token, drops the bare glob and reports it once" {
    forge_stub
    card_in_progress 92
    issue_surface 92 "$(printf "*\nsrc/held.sh")"
    run refresh_elsewhere_held_paths o r
    [ "$(grep -c "rejected surface token" <<<"$output")" -eq 1 ]
    run claim_files 5 "src/held.sh"
    [[ "$output" == "HELD:elsewhere#92:src/held.sh" ]]
    run claim_files 5 "src/free.sh"
    [ "$output" = "CLAIMED" ]
}

@test "a malformed DISPATCH_PR_REPO is UNKNOWN, never put in an API path (#1102)" {
    pr_stub
    export DISPATCH_PR_REPO='o/r/../../x'
    printf 'open-pr\t%s\n' "a/b.sh" >"$TEST_TMP/.git/pr-held-paths.tsv"
    run claim_files 405 "a/b.sh"
    [ "$status" -ne 0 ]
    [ "$output" = "UNKNOWN" ]
    [ ! -e "$PRSTUB/gh-calls" ]
}

@test "a PR file record with no filename is UNKNOWN, not CLAIMED (#1102)" {
    pr_stub
    printf '[{"number":9}]' >"$PRSTUB/open-prs.json"
    printf '[{}]' >"$PRSTUB/files-9.json"
    printf 'open-pr\t%s\n' "a/b.sh" >"$TEST_TMP/.git/pr-held-paths.tsv"
    run claim_files 405 "a/b.sh"
    [ "$status" -ne 0 ]
    [ "$output" = "UNKNOWN" ]
}

@test "a PR file list at GitHub's 3000-file cap is UNKNOWN, not CLAIMED (#1102)" {
    pr_stub
    printf '[{"number":9}]' >"$PRSTUB/open-prs.json"
    jq -nc '[range(3000) | {filename: "f\(.)"}]' >"$PRSTUB/files-9.json"
    printf 'open-pr\t%s\n' "a/b.sh" >"$TEST_TMP/.git/pr-held-paths.tsv"
    run claim_files 405 "a/b.sh"
    [ "$status" -ne 0 ]
    [ "$output" = "UNKNOWN" ]
}

@test "a refresh landing after nomination cannot override a confirmed holder (#1102)" {
    # The cache file no longer names the path, but the nomination was made before the refresh.
    : >"$TEST_TMP/.git/pr-held-paths.tsv"
    run _dispatch_holder $'a/b.sh\n' "" 405 "a/b.sh" $'a/b.sh\n'
    [ "$output" = "open-pr" ]
}

@test "a filename extraction failure after validation is UNKNOWN, not CLAIMED (#1102)" {
    pr_stub
    open_pr_holds 9 "a/b.sh"
    printf 'open-pr\t%s\n' "a/b.sh" >"$TEST_TMP/.git/pr-held-paths.tsv"
    real_jq="$(command -v jq)"
    cat >"$PRSTUB/bin/jq" <<SH
#!/bin/bash
[ "\$*" = "-r .[].filename" ] && exit 1
exec "$real_jq" "\$@"
SH
    chmod +x "$PRSTUB/bin/jq"
    run claim_files 405 "a/b.sh"
    [ "$status" -ne 0 ]
    [ "$output" = "UNKNOWN" ]
}

# --- parked-owner.tsv: work parked behind an owner-only step (#1139) ------------------------
# Line format: kind<TAB>target<TAB>anchor<TAB>reason<TAB>backup<TAB>epoch

@test "park_owner records one six-field line beside the claims registry (#1139)" {
    run park_owner worktree /w/review-1 abc1234 "owner-only commit" /tmp/b.patch
    [ "$status" -eq 0 ]
    [ "$output" = "PARKED" ]
    run awk -F'\t' 'END { print NR, NF, $1, $2, $3, $4, $5, ($6 ~ /^[0-9]+$/) }' \
        "$TEST_TMP/.git/parked-owner.tsv"
    [ "$output" = "1 6 worktree /w/review-1 abc1234 owner-only commit /tmp/b.patch 1" ]
}

@test "parked_owner_lookup matches only while the anchor is unchanged (#1139)" {
    park_owner worktree /w/review-1 abc1234 "why" /tmp/b.patch
    run parked_owner_lookup worktree /w/review-1 abc1234
    [ "$status" -eq 0 ]
    [[ "$output" == *"why"* ]]
    refute parked_owner_lookup worktree /w/review-1 def4567
}

@test "parked_owner_lookup never matches an empty anchor or another target or kind (#1139)" {
    park_owner worktree /w/review-1 abc1234 "why" /tmp/b.patch
    refute parked_owner_lookup worktree /w/review-1 ""
    refute parked_owner_lookup worktree /w/other abc1234
    refute parked_owner_lookup thread /w/review-1 abc1234
}

@test "parked_owner_lookup with a trailing # matches every thread of that PR (#1139)" {
    park_owner thread "1321#PRRT_a" abc1234 "r1" /tmp/b.patch
    park_owner thread "1321#PRRT_b" abc1234 "r2" /tmp/b.patch
    park_owner thread "99#PRRT_c" abc1234 "r3" /tmp/b.patch
    run parked_owner_lookup thread "1321#" abc1234
    [ "$status" -eq 0 ]
    [ "$(printf '%s\n' "$output" | wc -l)" -eq 2 ]
}

@test "re-parking the same target replaces its line instead of duplicating it (#1139)" {
    park_owner worktree /w/review-1 abc1234 "first" /tmp/b.patch
    park_owner worktree /w/review-1 def4567 "second" /tmp/b.patch
    [ "$(wc -l <"$TEST_TMP/.git/parked-owner.tsv")" -eq 1 ]
    run parked_owner_lookup worktree /w/review-1 def4567
    [[ "$output" == *"second"* ]]
}

@test "park_owner flattens tabs and newlines in the reason so the line stays six fields (#1139)" {
    park_owner worktree /w/r abcdef1 "a"$'\t'"b"$'\n'"c" /tmp/b.patch
    run awk -F'\t' '{ print NF }' "$TEST_TMP/.git/parked-owner.tsv"
    [ "$output" = "6" ]
}

@test "park_owner refuses missing fields rather than recording half an entry (#1139)" {
    run park_owner worktree /w/r "" "why" /tmp/b.patch
    [ "$status" -ne 0 ]
    [ "$output" = "UNKNOWN" ]
    [ ! -e "$TEST_TMP/.git/parked-owner.tsv" ]
}

@test "an unreadable parked-owner.tsv is status 2, never a quiet 'not parked' (#1139)" {
    mkdir "$TEST_TMP/.git/parked-owner.tsv"
    run parked_owner_lookup worktree /w/r abcdef1
    [ "$status" -eq 2 ]
}

@test "park_owner keeps earlier entries when the registry cannot be read (#1139 review)" {
    [ "$(id -u)" -ne 0 ] || skip "root reads a chmod 000 file"
    park_owner worktree /w/a abcdef1 "first" /tmp/b.patch
    chmod 000 "$TEST_TMP/.git/parked-owner.tsv"
    run park_owner worktree /w/b abcdef1 "second" /tmp/b.patch
    chmod 600 "$TEST_TMP/.git/parked-owner.tsv"
    [ "$status" -ne 0 ]
    [ "$output" = "UNKNOWN" ]
    [ "$(wc -l <"$TEST_TMP/.git/parked-owner.tsv")" -eq 1 ]
    grep -q first "$TEST_TMP/.git/parked-owner.tsv"
}

@test "a missing parked-owner.tsv is simply not parked (#1139)" {
    run parked_owner_lookup worktree /w/r abcdef1
    [ "$status" -eq 1 ]
}

@test "re-parking a target with a backslash replaces its line, never duplicates it (#1141)" {
    park_owner worktree '/w/a\nb' abcdef1 "first" /tmp/b.patch
    park_owner worktree '/w/a\nb' abcdef1 "second" /tmp/b.patch
    [ "$(wc -l <"$TEST_TMP/.git/parked-owner.tsv")" -eq 1 ]
    grep -q second "$TEST_TMP/.git/parked-owner.tsv"
}

@test "park_owner refuses an anchor that is not a 7-64 char hex sha (#1141)" {
    for bad in "abcdef1"$'\t'"x" "abc" "xyzxyzxyz" "abcdef1"$'\n'"abcdef1"; do
        run park_owner worktree /w/r "$bad" "why" /tmp/b.patch
        [ "$status" -ne 0 ]
        [ "$output" = "UNKNOWN" ]
    done
    [ ! -e "$TEST_TMP/.git/parked-owner.tsv" ]
}

@test "park_owner refuses a registry path that is a directory, writing nothing into it (#1141)" {
    mkdir "$TEST_TMP/.git/parked-owner.tsv"
    run park_owner worktree /w/r abcdef1 "why" /tmp/b.patch
    [ "$status" -ne 0 ]
    [ "$output" = "UNKNOWN" ]
    [ -z "$(ls -A "$TEST_TMP/.git/parked-owner.tsv")" ]
}

@test "a parked worktree records its dirty paths as a seventh field (#1141)" {
    echo x >"$TEST_TMP/dirty.txt"
    run park_owner worktree "$TEST_TMP" abcdef1 "why" /tmp/b.patch
    [ "$output" = "PARKED" ]
    run awk -F'\t' '{ print NF }' "$TEST_TMP/.git/parked-owner.tsv"
    [ "$output" = "7" ]
    run parked_owner_lookup worktree "$TEST_TMP" abcdef1
    [ "$status" -eq 0 ]
}

@test "stale announce markers are swept, a fresh one is kept (#1141)" {
    export TMPDIR="$TEST_TMP/tmp"
    mkdir -p "$TMPDIR"
    touch -d '3 days ago' "$TMPDIR/parked_owner.threads.old.1.announced"
    run parked_owner_announce_once s1 threads "x"
    [ "$status" -eq 0 ]
    [ ! -e "$TMPDIR/parked_owner.threads.old.1.announced" ]
    run parked_owner_announce_once s1 threads "x"
    [ "$status" -eq 1 ]
}

# --- public read helpers: the registry line format stays private to this lib (#1191) ---

@test "dispatch_live_claims prints issue and path of each live claim, never the epoch" {
    claim_files 405 "a/b.sh" "c.sh"
    run dispatch_live_claims
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf '405\ta/b.sh\n405\tc.sh')" ]
}

@test "dispatch_live_claims drops an expired claim" {
    printf '1\t9\told.sh\n%s\t8\tnew.sh\n' "$(date +%s)" >"$(dispatch_claims_file)"
    run dispatch_live_claims
    [ "$output" = "$(printf '8\tnew.sh')" ]
}

@test "dispatch_live_claims takes the repo from its argument and fails outside a repo" {
    claim_files 405 "a/b.sh"
    NOREPO="$(mktemp -d)"
    run dispatch_live_claims "$NOREPO"
    rmdir "$NOREPO"
    [ "$status" -ne 0 ]
    [ -z "$output" ]
    cd / || return 1
    run dispatch_live_claims "$TEST_TMP"
    [ "$output" = "$(printf '405\ta/b.sh')" ]
}

plan_json() {
    printf '%s' '{"dispatchable":[{"issue":20,"surface":["held.sh"]},{"issue":21,"surface":["free.sh"]},{"issue":22,"surface":["own.sh"]}],"excluded":[]}'
}

@test "dispatch_apply_held_claims excludes an issue whose path another issue holds" {
    claim_files 9 "held.sh"
    claim_files 22 "own.sh"
    run dispatch_apply_held_claims "$TEST_TMP" "$(plan_json)"
    [ "$status" -eq 0 ]
    [ "$(jq -r '[.dispatchable[].issue] | join(",")' <<<"$output")" = "21,22" ]
    [ "$(jq -r '.excluded[0].reason' <<<"$output")" = "surface held by #9" ]
    [ "$(jq -r '.excluded[0].issue' <<<"$output")" = "20" ]
}

@test "dispatch_apply_held_claims ignores an expired claim" {
    printf '1\t9\theld.sh\n' >"$(dispatch_claims_file)"
    run dispatch_apply_held_claims "$TEST_TMP" "$(plan_json)"
    [ "$output" = "$(plan_json)" ]
}

@test "dispatch_apply_held_claims returns the plan unchanged outside a repo" {
    NOREPO="$(mktemp -d)"
    run dispatch_apply_held_claims "$NOREPO" "$(plan_json)"
    rmdir "$NOREPO"
    [ "$status" -eq 0 ]
    [ "$output" = "$(plan_json)" ]
}

@test "the two Stop guards no longer carry their own copy of the claims reader (#1191)" {
    hooks="$(dirname "$LIB")/.."
    run grep -nE '^apply_held_claims\(\)|split\("\\t"\)' \
        "$hooks/dispatch_free_surface_guard.sh" "$hooks/round_dispatch_guard.sh"
    [ "$status" -eq 1 ]
}

@test "dispatch_live_claims keeps a claimed path that contains a space" {
    printf '%s\t9\tdocs/my file.md\n' "$(date +%s)" >"$(dispatch_claims_file)"
    run dispatch_live_claims
    [ "$output" = "$(printf '9\tdocs/my file.md')" ]
}

@test "dispatch_live_claims does not let a non-integer epoch such as 1e20 live forever" {
    printf '1e20\t9\tforever.sh\n0x7fffffffff\t8\thex.sh\n' >"$(dispatch_claims_file)"
    run dispatch_live_claims
    [ -z "$output" ]
}
