#!/usr/bin/env bats
#
# Unit tests for ai_clients/claude/hooks/lib/reviewer_ladder.sh (dotfiles-linux-dev#444).
# Fixture-driven only: no network, no real `codex`/`qwen` invocation. Every probe
# and every runtime/post call is stubbed via the lib's own override hooks
# (REVIEWER_LADDER_*_PROBE, REVIEWER_LADDER_RUN_CMD, REVIEWER_LADDER_POST_CMD).

bats_require_minimum_version 1.5.0

setup() {
    source "$BATS_TEST_DIRNAME/../ai_clients/claude/hooks/lib/reviewer_ladder.sh"
    # #818: the ladder writes ladder-last-probe into the cwd's git common dir; never the real repo's.
    git init -q "$BATS_TEST_TMPDIR/probe_repo"
    cd "$BATS_TEST_TMPDIR/probe_repo"
    # #666: resolving the base refreshes origin/<base>; never over the network here.
    export REVIEWER_LADDER_BASE_FETCH_CMD=true
    FIXTURES="$BATS_TEST_DIRNAME/fixtures/reviewer_ladder"

    # dotfiles-linux-dev#555: run_fallback_review now resolves the head's own commit
    # date up front (ladder_already_covered's freshness check needs it, and it
    # has no way to fetch one itself). Stub it to a fixed, ancient date by
    # default so calling run_fallback_review never reaches the network just
    # because a test does not care about freshness -- a test that DOES care
    # overrides this export itself.
    _default_fake_head_date() { echo "1970-01-01T00:00:00Z"; }
    export -f _default_fake_head_date
    export REVIEWER_LADDER_HEAD_DATE_CMD=_default_fake_head_date

    # dotfiles-linux-dev#564: it also resolves the head SHA up front, and a marker is
    # credited only when its "Reviewed head:" line names that SHA. Stubbed to
    # HEAD_SHA (below) for the same no-network reason as the date above.
    _default_fake_head_sha() { echo "$HEAD_SHA"; }
    export -f _default_fake_head_sha
    export HEAD_SHA
    export REVIEWER_LADDER_HEAD_SHA_CMD=_default_fake_head_sha

    # dotfiles-linux-dev#624: coverage also reads the PR's submitted reviews.
    _default_no_reviews() { echo '[]'; }
    export -f _default_no_reviews
    export REVIEWER_LADDER_REVIEWS_CMD=_default_no_reviews

    # dotfiles-linux-dev#626: the kimi/coderabbit/copilot rungs default to
    # unavailable so no test ever reaches a real binary on the host.
    _default_rung_down() { return 1; }
    export REVIEWER_LADDER_KIMI_PROBE=_default_rung_down
    export REVIEWER_LADDER_CODERABBIT_PROBE=_default_rung_down
    export REVIEWER_LADDER_COPILOT_PROBE=_default_rung_down
    export REVIEWER_LADDER_CLAUDE_PROBE=_default_rung_down
}

# The head every already-covered fixture below reviewed (dotfiles-linux-dev#564).
HEAD_SHA='4117bcf7aa00'

# --- codex resolver ----------------------------------------------------------

@test "resolves the review-specialized slug when present and invocable" {
    export REVIEWER_LADDER_CODEX_CACHE="$FIXTURES/codex_full.json"
    fake_probe() { [ "$1" = "codex-auto-review" ]; }
    export REVIEWER_LADDER_CODEX_PROBE=fake_probe

    local rc=0
    resolve_codex_model || rc=$?
    [ "$rc" -eq 0 ]
    [ "$CODEX_MODEL" = "codex-auto-review" ]
    [ "$CODEX_MODEL_SIGNAL" = "review-specialized-slug" ]
}

@test "codex: never selects by priority — reasoning richness wins regardless of priority value" {
    export REVIEWER_LADDER_CODEX_CACHE="$FIXTURES/codex_no_review.json"
    # Every candidate probes usable — priority=99 (gpt-5.5) and priority=3 (luna)
    # both lose to priority=7 (terra), which has the richest reasoning-level set.
    fake_probe() { return 0; }
    export REVIEWER_LADDER_CODEX_PROBE=fake_probe

    local rc=0
    resolve_codex_model || rc=$?
    [ "$rc" -eq 0 ]
    [ "$CODEX_MODEL" = "gpt-5.6-terra" ]
    [ "$CODEX_MODEL_SIGNAL" = "reasoning-levels-richness" ]
}

@test "codex: falls through to reasoning richness when the review slug is not invocable" {
    export REVIEWER_LADDER_CODEX_CACHE="$FIXTURES/codex_full.json"
    # codex-auto-review exists in the cache but the probe refuses it (entitlement
    # gap) — gpt-reserve (richest reasoning set) must win instead.
    fake_probe() { [ "$1" != "codex-auto-review" ]; }
    export REVIEWER_LADDER_CODEX_PROBE=fake_probe

    local rc=0
    resolve_codex_model || rc=$?
    [ "$rc" -eq 0 ]
    [ "$CODEX_MODEL" = "gpt-reserve" ]
    [ "$CODEX_MODEL_SIGNAL" = "reasoning-levels-richness" ]
}

@test "codex: no review model in the cache falls straight to reasoning richness" {
    export REVIEWER_LADDER_CODEX_CACHE="$FIXTURES/codex_no_review.json"
    fake_probe() { return 0; }
    export REVIEWER_LADDER_CODEX_PROBE=fake_probe

    local rc=0
    resolve_codex_model || rc=$?
    [ "$rc" -eq 0 ]
    [ "$CODEX_MODEL" = "gpt-5.6-terra" ]
}

@test "codex: fails closed when nothing probes usable — a rung that resolves nothing" {
    export REVIEWER_LADDER_CODEX_CACHE="$FIXTURES/codex_full.json"
    fake_probe() { return 1; }
    export REVIEWER_LADDER_CODEX_PROBE=fake_probe

    local rc=0
    resolve_codex_model || rc=$?
    [ "$rc" -eq 1 ]
    [ -z "$CODEX_MODEL" ]
    [ -z "$CODEX_MODEL_SIGNAL" ]
}

@test "codex: fails closed on a malformed cache (no models key), never guesses" {
    export REVIEWER_LADDER_CODEX_CACHE="$FIXTURES/codex_malformed.json"
    fake_probe() { return 0; }
    export REVIEWER_LADDER_CODEX_PROBE=fake_probe

    local rc=0
    resolve_codex_model || rc=$?
    [ "$rc" -eq 1 ]
    [ -z "$CODEX_MODEL" ]
}

@test "codex: fails closed on an empty models array" {
    export REVIEWER_LADDER_CODEX_CACHE="$FIXTURES/codex_empty.json"
    fake_probe() { return 0; }
    export REVIEWER_LADDER_CODEX_PROBE=fake_probe

    run resolve_codex_model
    [ "$status" -eq 1 ]
}

@test "codex: fails closed when the cache file is missing" {
    export REVIEWER_LADDER_CODEX_CACHE="$FIXTURES/does_not_exist.json"
    fake_probe() { return 0; }
    export REVIEWER_LADDER_CODEX_PROBE=fake_probe

    run resolve_codex_model
    [ "$status" -eq 1 ]
}

# --- qwen resolver -------------------------------------------------------

@test "qwen: resolves the account's configured default when it probes usable" {
    export REVIEWER_LADDER_QWEN_SETTINGS="$FIXTURES/qwen_settings.json"
    fake_probe() { [ "$1" = "qwen3.5-plus" ]; }
    export REVIEWER_LADDER_QWEN_PROBE=fake_probe

    local rc=0
    resolve_qwen_model || rc=$?
    [ "$rc" -eq 0 ]
    [ "$QWEN_MODEL" = "qwen3.5-plus" ]
    [ "$QWEN_MODEL_SIGNAL" = "configured-default" ]
}

@test "qwen: falls to the next candidate when the default fails entitlement, and fills fallbacks" {
    export REVIEWER_LADDER_QWEN_SETTINGS="$FIXTURES/qwen_settings.json"
    fake_probe() { [ "$1" != "qwen3.5-plus" ]; }
    export REVIEWER_LADDER_QWEN_PROBE=fake_probe

    local rc=0
    resolve_qwen_model || rc=$?
    [ "$rc" -eq 0 ]
    [ "$QWEN_MODEL" = "qwen3.6-plus" ]
    [ "$QWEN_MODEL_SIGNAL" = "reasoning-capable" ]
    # up to 2 runner-up candidates handed to qwen's native --fallback-model,
    # not probed individually
    [ -n "$QWEN_FALLBACK_MODELS" ]
}

@test "qwen: fails closed on malformed settings (no modelProviders key)" {
    export REVIEWER_LADDER_QWEN_SETTINGS="$FIXTURES/qwen_malformed.json"
    fake_probe() { return 0; }
    export REVIEWER_LADDER_QWEN_PROBE=fake_probe

    local rc=0
    resolve_qwen_model || rc=$?
    [ "$rc" -eq 1 ]
    [ -z "$QWEN_MODEL" ]
}

@test "qwen: fails closed when nothing probes usable" {
    export REVIEWER_LADDER_QWEN_SETTINGS="$FIXTURES/qwen_settings.json"
    fake_probe() { return 1; }
    export REVIEWER_LADDER_QWEN_PROBE=fake_probe

    local rc=0
    resolve_qwen_model || rc=$?
    [ "$rc" -eq 1 ]
}

# --- the ladder ------------------------------------------------------------

@test "ladder: qwen resolves first when both rungs are available" {
    export REVIEWER_LADDER_QWEN_SETTINGS="$FIXTURES/qwen_settings.json"
    export REVIEWER_LADDER_CODEX_CACHE="$FIXTURES/codex_full.json"
    fake_qwen_probe() { return 0; }
    fake_codex_probe() { return 0; }
    export REVIEWER_LADDER_QWEN_PROBE=fake_qwen_probe
    export REVIEWER_LADDER_CODEX_PROBE=fake_codex_probe

    local rc=0
    resolve_fallback_reviewer || rc=$?
    [ "$rc" -eq 0 ]
    [ "$LADDER_RUNTIME" = "qwen" ]
}

@test "ladder: falls through to codex when the qwen rung resolves nothing" {
    export REVIEWER_LADDER_QWEN_SETTINGS="$FIXTURES/qwen_malformed.json"
    export REVIEWER_LADDER_CODEX_CACHE="$FIXTURES/codex_full.json"
    fake_codex_probe() { [ "$1" = "codex-auto-review" ]; }
    export REVIEWER_LADDER_CODEX_PROBE=fake_codex_probe

    local rc=0
    resolve_fallback_reviewer || rc=$?
    [ "$rc" -eq 0 ]
    [ "$LADDER_RUNTIME" = "codex" ]
    [ "$LADDER_MODEL" = "codex-auto-review" ]
}

@test "ladder: neither rung resolves — LADDER_RUNTIME stays none, returns 1" {
    export REVIEWER_LADDER_QWEN_SETTINGS="$FIXTURES/qwen_malformed.json"
    export REVIEWER_LADDER_CODEX_CACHE="$FIXTURES/codex_malformed.json"

    local rc=0
    resolve_fallback_reviewer || rc=$?
    [ "$rc" -eq 1 ]
    [ "$LADDER_RUNTIME" = "none" ]
}

# --- attribution, blast radius --------------------------------------------

@test "attribution line names the runtime, model, and selection signal" {
    run ladder_attribution_line "codex" "codex-auto-review" "review-specialized-slug" "$HEAD_SHA"
    [ "${lines[0]}" = "Fallback review — runtime: codex, model: codex-auto-review (selected by: review-specialized-slug)" ]
}

@test "attribution line carries the reviewed head SHA on its own second line (#564)" {
    run ladder_attribution_line "codex" "codex-auto-review" "review-specialized-slug" "$HEAD_SHA"
    [ "${lines[1]}" = "Reviewed head: $HEAD_SHA" ]
}

ATTRIBUTION='Fallback review — runtime: codex, model: codex-auto-review (selected by: review-specialized-slug)'
# What the ladder actually posts: the first line plus the "Reviewed head:" line.
MARKER_BODY="$ATTRIBUTION"$'\nReviewed head: '"$HEAD_SHA"

# HEAD_DATE anchors the freshness tests below to the same measured shape as
# #546 (dotfiles-linux-dev#555): a real PR head's committed date. Tests that are not
# about freshness at all still have to pass SOME head date now that
# ladder_already_covered takes one — they use a marker timestamped after it,
# which is the ordinary "ladder reviewed the current head" shape, not the
# defect under test.
HEAD_DATE='2026-09-27T13:28:42Z'
FRESH_CREATED_AT='2026-09-27T13:40:00Z'   # after HEAD_DATE
STALE_CREATED_AT='2026-09-27T12:43:28Z'   # before HEAD_DATE -- #546's own marker time

@test "already-covered: the ladder's own attribution comment blocks a re-review" {
    export REVIEWER_LADDER_POSTER=ladder-bot
    run ladder_already_covered "$(jq -cn --arg a "$MARKER_BODY" --arg c "$FRESH_CREATED_AT" \
        '[{user:{login:"someone"},body:"some comment"},
          {user:{login:"ladder-bot"},body:$a,created_at:$c}]')" \
        "$HEAD_DATE" "$HEAD_SHA"
    [ "$status" -eq 0 ]
}

@test "already-covered: no attribution line present is not covered" {
    export REVIEWER_LADDER_POSTER=ladder-bot
    run ladder_already_covered '[{"user":{"login":"ladder-bot"},"body":"a normal comment, no marker"}]' \
        "$HEAD_DATE"
    [ "$status" -eq 1 ]
}

@test "already-covered: a forged marker from another commenter does NOT skip the review" {
    export REVIEWER_LADDER_POSTER=ladder-bot
    run ladder_already_covered "$(jq -cn --arg a "$ATTRIBUTION" --arg c "$FRESH_CREATED_AT" \
        '[{user:{login:"drive-by"},body:$a,created_at:$c}]')" \
        "$HEAD_DATE"
    [ "$status" -eq 1 ]
}

@test "already-covered: joined text (the old contract) is not an array — not covered" {
    export REVIEWER_LADDER_POSTER=ladder-bot
    run ladder_already_covered "$ATTRIBUTION" "$HEAD_DATE"
    [ "$status" -eq 1 ]
}

@test "already-covered: an unresolvable poster login fails closed into not covered" {
    export REVIEWER_LADDER_POSTER=""
    gh() { return 1; }
    export -f gh
    run ladder_already_covered \
        "$(jq -cn --arg a "$ATTRIBUTION" --arg c "$FRESH_CREATED_AT" \
            '[{user:{login:"x"},body:$a,created_at:$c}]')" \
        "$HEAD_DATE"
    [ "$status" -eq 1 ]
}

# --- dotfiles-linux-dev#555: a stale marker must not grant credit forever -----------------------------
#
# Measured on #546: marker at 12:43:28Z, head committed 13:28:42Z. The marker predates the head by
# 45 minutes and reviewed a commit the head has since moved past -- `ladder_already_covered` used
# to have no head data at all, so this always read as "covered". These are the tests that fail
# before the fix (the first would report "covered").

@test "already-covered: a marker OLDER than the head is not covered (#555, #546's own shape)" {
    export REVIEWER_LADDER_POSTER=ladder-bot
    run ladder_already_covered \
        "$(jq -cn --arg a "$ATTRIBUTION" --arg c "$STALE_CREATED_AT" \
            '[{user:{login:"ladder-bot"},body:$a,created_at:$c}]')" \
        "$HEAD_DATE"
    [ "$status" -eq 1 ]
}

@test "already-covered: a marker NEWER than the head still blocks a re-review" {
    export REVIEWER_LADDER_POSTER=ladder-bot
    run ladder_already_covered \
        "$(jq -cn --arg a "$MARKER_BODY" --arg c "$FRESH_CREATED_AT" \
            '[{user:{login:"ladder-bot"},body:$a,created_at:$c}]')" \
        "$HEAD_DATE" "$HEAD_SHA"
    [ "$status" -eq 0 ]
}

# --- dotfiles-linux-dev#564: a marker is credited only for the commit it names -------------------------
#
# HEAD_DATE is the commit's own committer.date, which whoever pushes controls, so a backdated push
# can make a new head look OLDER than an existing marker. The SHA clause closes that: a marker
# NEWER than the head is still not credited unless it names this exact head.

@test "already-covered: a NEWER marker naming a DIFFERENT head SHA is not covered (#564)" {
    export REVIEWER_LADDER_POSTER=ladder-bot
    run ladder_already_covered \
        "$(jq -cn --arg a "$ATTRIBUTION"$'\nReviewed head: deadbeef0000' --arg c "$FRESH_CREATED_AT" \
            '[{user:{login:"ladder-bot"},body:$a,created_at:$c}]')" \
        "$HEAD_DATE" "$HEAD_SHA"
    [ "$status" -eq 1 ]
}

@test "already-covered: a NEWER marker with NO head SHA line fails closed (#564)" {
    export REVIEWER_LADDER_POSTER=ladder-bot
    run ladder_already_covered \
        "$(jq -cn --arg a "$ATTRIBUTION" --arg c "$FRESH_CREATED_AT" \
            '[{user:{login:"ladder-bot"},body:$a,created_at:$c}]')" \
        "$HEAD_DATE" "$HEAD_SHA"
    [ "$status" -eq 1 ]
}

@test "already-covered: an unresolvable head SHA fails closed into not covered (#564)" {
    export REVIEWER_LADDER_POSTER=ladder-bot
    run ladder_already_covered \
        "$(jq -cn --arg a "$MARKER_BODY" --arg c "$FRESH_CREATED_AT" \
            '[{user:{login:"ladder-bot"},body:$a,created_at:$c}]')" \
        "$HEAD_DATE" ""
    [ "$status" -eq 1 ]
}

@test "already-covered: an unresolvable head date fails closed into not covered" {
    export REVIEWER_LADDER_POSTER=ladder-bot
    run ladder_already_covered \
        "$(jq -cn --arg a "$ATTRIBUTION" --arg c "$FRESH_CREATED_AT" \
            '[{user:{login:"ladder-bot"},body:$a,created_at:$c}]')" \
        ""
    [ "$status" -eq 1 ]
}

@test "candidate gate: a DIRTY PR is never a candidate" {
    run ladder_candidate_ok "DIRTY" "" 1000
    [ "$status" -eq 1 ]
}

@test "candidate gate: pushed 2 minutes ago is skipped (inside the ~10 minute window)" {
    run ladder_candidate_ok "BLOCKED" 1000 1120
    [ "$status" -eq 1 ]
}

@test "candidate gate: pushed 20 minutes ago, not DIRTY, is a valid candidate" {
    run ladder_candidate_ok "BLOCKED" 1000 2200
    [ "$status" -eq 0 ]
}

# --- run_fallback_review orchestration + dry-run ----------------------------

@test "dry-run resolves and reports, but posts nothing and runs no review" {
    export REVIEWER_LADDER_QWEN_SETTINGS="$FIXTURES/qwen_settings.json"
    fake_probe() { return 0; }
    export REVIEWER_LADDER_QWEN_PROBE=fake_probe
    _run_runtime_review() { echo "SHOULD NOT BE CALLED" >&2; return 1; }
    _post_pr_review() { echo "SHOULD NOT BE CALLED" >&2; return 1; }
    export -f _run_runtime_review _post_pr_review

    run run_fallback_review o r 42 BLOCKED "" 5000 "[]" --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"DRY RUN"* ]]
    [[ "$output" != *"SHOULD NOT BE CALLED"* ]]
}

@test "dry-run never reaches a live probe: no override set, real binaries shadowed" {
    export REVIEWER_LADDER_QWEN_SETTINGS="$FIXTURES/qwen_settings.json"
    export REVIEWER_LADDER_CODEX_CACHE="$FIXTURES/codex_full.json"
    unset REVIEWER_LADDER_QWEN_PROBE REVIEWER_LADDER_CODEX_PROBE
    qwen() { echo "LIVE PROBE" >&2; return 1; }
    codex() { echo "LIVE PROBE" >&2; return 1; }
    export -f qwen codex

    run run_fallback_review o r 42 BLOCKED "" 5000 "[]" --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"DRY RUN"* ]]
    [[ "$output" == *"unprobed"* ]]
    [[ "$output" != *"LIVE PROBE"* ]]
}

@test "already-covered PR is skipped before the resolver ever runs" {
    export REVIEWER_LADDER_POSTER=ladder-bot
    resolve_fallback_reviewer() { echo "SHOULD NOT RESOLVE" >&2; return 1; }
    export -f resolve_fallback_reviewer

    # created_at postdates setup()'s stubbed (ancient) head date -- this is the
    # ordinary "ladder already reviewed the current head" shape, not #555's bug.
    run run_fallback_review o r 42 BLOCKED "" 5000 \
        "$(jq -cn --arg a "$MARKER_BODY" --arg c "$FRESH_CREATED_AT" \
            '[{user:{login:"ladder-bot"},body:$a,created_at:$c}]')"
    [ "$status" -eq 0 ]
    [[ "$output" != *"SHOULD NOT RESOLVE"* ]]
}

@test "already-covered check does not skip a review for a marker predating the CURRENT head (#555)" {
    export REVIEWER_LADDER_POSTER=ladder-bot
    fake_head_date() { echo "2026-09-27T13:28:42Z"; }
    export -f fake_head_date
    export REVIEWER_LADDER_HEAD_DATE_CMD=fake_head_date
    resolve_fallback_reviewer() { echo "RESOLVER WAS CALLED" >&2; return 1; }
    export -f resolve_fallback_reviewer

    # #546's own measured shape: marker at 12:43:28Z, head committed 13:28:42Z.
    run run_fallback_review o r 42 BLOCKED "" 5000 \
        "$(jq -cn --arg a "$ATTRIBUTION" --arg c "$STALE_CREATED_AT" \
            '[{user:{login:"ladder-bot"},body:$a,created_at:$c}]')"
    [[ "$output" == *"RESOLVER WAS CALLED"* ]]
    [[ "$output" != *"already covered by a higher rung"* ]]
}

@test "a DIRTY PR is refused before the resolver ever runs" {
    resolve_fallback_reviewer() { echo "SHOULD NOT RESOLVE" >&2; return 1; }
    export -f resolve_fallback_reviewer

    run run_fallback_review o r 42 DIRTY "" 5000 ""
    [ "$status" -eq 1 ]
    [[ "$output" != *"SHOULD NOT RESOLVE"* ]]
}

@test "no rung resolves — run_fallback_review fails closed, posts nothing" {
    export REVIEWER_LADDER_QWEN_SETTINGS="$FIXTURES/qwen_malformed.json"
    export REVIEWER_LADDER_CODEX_CACHE="$FIXTURES/codex_malformed.json"
    _post_pr_review() { echo "SHOULD NOT BE CALLED" >&2; return 1; }
    export -f _post_pr_review

    run run_fallback_review o r 42 BLOCKED "" 5000 ""
    [ "$status" -eq 1 ]
    [[ "$output" != *"SHOULD NOT BE CALLED"* ]]
}

@test "an unresolved head SHA fails closed before any model call or post (#564)" {
    # A marker posted as "Reviewed head: " is invisible to every coverage reader, so the
    # review would be spent and repeated on every run. Nothing downstream may run.
    _no_sha() { return 1; }
    resolve_fallback_reviewer() { echo "SHOULD NOT RESOLVE" >&2; return 1; }
    _post_pr_review() { echo "SHOULD NOT BE CALLED" >&2; return 1; }
    export -f _no_sha resolve_fallback_reviewer _post_pr_review
    export REVIEWER_LADDER_HEAD_SHA_CMD=_no_sha

    run run_fallback_review o r 42 BLOCKED "" 5000 ""
    [ "$status" -eq 1 ]
    [[ "$output" == *"cannot resolve the head SHA"* ]]
    [[ "$output" != *"SHOULD NOT RESOLVE"* ]]
    [[ "$output" != *"SHOULD NOT BE CALLED"* ]]
}

# --- codex runtime invocation (measured live on #447, 2026-09-21) ------------

@test "codex review: passes --base and never --skip-git-repo-check" {
    codex() { printf 'codex %s\n' "$*"; }
    git() { [ "$1" = rev-parse ] && return 0; command git "$@"; }
    export -f codex git
    export REVIEWER_LADDER_BASE=origin/master
    run _run_runtime_review codex codex-auto-review "" 447
    [ "$status" -eq 0 ]
    [[ "$output" == "codex -m codex-auto-review review --base origin/master --title PR #447" ]]
    [[ "$output" != *"review --base origin/master PR"* ]]
    [[ "$output" != *"skip-git-repo-check"* ]]
}

@test "codex review: fails closed when no base ref resolves, calling no runtime" {
    codex() { echo "RUNTIME CALLED" >&2; return 0; }
    git() { return 1; }
    export -f codex git
    unset REVIEWER_LADDER_BASE
    run _run_runtime_review codex codex-auto-review "" 447
    # #835: 2 = setup failure (was 1). The summary names it from the recorded
    # reason, not from this status; 2 only keeps the two outcomes distinct here.
    [ "$status" -eq 2 ]
    [[ "$output" != *"RUNTIME CALLED"* ]]
}

# A pushed (not cloned) repo: origin has main (its HEAD) and develop, but the
# local clone-less checkout carries no refs/remotes/origin/HEAD (#835).
_repo_without_origin_head() {
    local bare="$BATS_TEST_TMPDIR/origin.git" seed="$BATS_TEST_TMPDIR/seed"
    git init -q --bare -b main "$bare"
    git init -q -b main "$seed"
    git -C "$seed" -c user.name=t -c user.email=t@t commit -q --allow-empty -m one
    git -C "$seed" branch develop
    git -C "$seed" push -q "$bare" main develop
    git remote add origin "$bare"
    # git >= 2.48 creates origin/HEAD on fetch by default (followRemoteHEAD=create).
    git config remote.origin.followRemoteHEAD never
    git fetch -q origin
    [ -z "$(git symbolic-ref -q refs/remotes/origin/HEAD)" ]
}

_fake_gh() {
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    printf '#!/bin/bash\n%s\n' "$1" >"$BATS_TEST_TMPDIR/bin/gh"
    chmod +x "$BATS_TEST_TMPDIR/bin/gh"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

@test "base ref: no origin/HEAD resolves from the PR's own base branch over REST (#835)" {
    _repo_without_origin_head
    _fake_gh 'echo "$*" >>"$BATS_TEST_TMPDIR/gh.argv"; echo develop'
    unset REVIEWER_LADDER_BASE
    LADDER_PR_CTX="o r 42" run _review_base_ref
    [ "$status" -eq 0 ]
    [ "$output" = "origin/develop" ]
    grep -q 'repos/o/r/pulls/42 --jq .base.ref' "$BATS_TEST_TMPDIR/gh.argv"
}

@test "base ref: with no PR context, set-head -a recovers origin/HEAD once (#835)" {
    _repo_without_origin_head
    unset REVIEWER_LADDER_BASE LADDER_PR_CTX
    run _review_base_ref
    [ "$status" -eq 0 ]
    [ "$output" = "origin/main" ]
}

@test "base ref: a PR whose base cannot be read fails closed, never guesses the default" {
    _repo_without_origin_head
    _fake_gh 'exit 1'
    unset REVIEWER_LADDER_BASE
    LADDER_PR_CTX="o r 42" run _review_base_ref
    # Non-vacuity: set-head would resolve origin/main here, which may not be the PR's base.
    [ "$status" -eq 1 ]
    [ -z "$output" ]
}

@test "base ref: an unreachable origin and an unreadable PR base fail closed (#835)" {
    git remote add origin "$BATS_TEST_TMPDIR/nowhere.git"
    _fake_gh 'exit 1'
    unset REVIEWER_LADDER_BASE
    LADDER_PR_CTX="o r 42" run _review_base_ref
    [ "$status" -eq 1 ]
}

@test "base ref: with no PR context, a failing set-head fails closed (#835)" {
    git remote add origin "$BATS_TEST_TMPDIR/nowhere.git"
    unset REVIEWER_LADDER_BASE LADDER_PR_CTX
    run _review_base_ref
    [ "$status" -eq 1 ]
    [ -z "$output" ]
}

@test "base ref: a PR's own base wins over an existing origin/HEAD (#666)" {
    _repo_without_origin_head
    git remote set-head origin -a >/dev/null
    [ "$(git symbolic-ref --short refs/remotes/origin/HEAD)" = "origin/main" ]
    _fake_gh 'echo develop'
    unset REVIEWER_LADDER_BASE
    LADDER_PR_CTX="o r 42" run _review_base_ref
    # Non-vacuity: origin/HEAD resolves to origin/main here, the default, not the PR's base.
    [ "$status" -eq 0 ]
    [ "$output" = "origin/develop" ]
}

@test "base ref: the fallback resolves once per ladder walk, success cached (#835)" {
    _repo_without_origin_head
    _fake_gh 'echo x >>"$BATS_TEST_TMPDIR/gh.calls"; echo develop'
    unset REVIEWER_LADDER_BASE
    export LADDER_SETUP_REASONS="$BATS_TEST_TMPDIR/reasons" LADDER_PR_CTX="o r 42"
    run _review_base_fallback
    [ "$output" = "origin/develop" ]
    run _review_base_fallback
    [ "$status" -eq 0 ]
    [ "$output" = "origin/develop" ]
    [ "$(wc -l <"$BATS_TEST_TMPDIR/gh.calls")" -eq 1 ]
}

@test "base ref: a failed fallback is cached too, no second network wait (#835)" {
    git remote add origin "$BATS_TEST_TMPDIR/nowhere.git"
    _fake_gh 'echo x >>"$BATS_TEST_TMPDIR/gh.calls"; exit 1'
    unset REVIEWER_LADDER_BASE
    export LADDER_SETUP_REASONS="$BATS_TEST_TMPDIR/reasons" LADDER_PR_CTX="o r 42"
    run _review_base_fallback
    [ "$status" -eq 1 ]
    run _review_base_fallback
    [ "$status" -eq 1 ]
    [ "$(wc -l <"$BATS_TEST_TMPDIR/gh.calls")" -eq 1 ]
}

@test "_post_pr_review: gh stderr on success stays on stderr, not stdout (#835)" {
    _ladder_app_token() { echo tok; }
    gh() { cat >/dev/null; echo '{"id":1}'; echo "gh: warning" >&2; }
    export -f _ladder_app_token gh
    unset REVIEWER_LADDER_POST_CMD
    out="$(_post_pr_review o r 1 body sha 2>/dev/null)"
    [ "$out" = '{"id":1}' ]
}

@test "_setup_reasons: a reason containing ';' is kept intact (#835)" {
    LADDER_SETUP_REASONS="$BATS_TEST_TMPDIR/reasons"
    _note_setup_failure "a;b"
    _note_setup_failure "c"
    run _setup_reasons
    [ "$output" = "a;b; c" ]
}

@test "run_fallback_review: a rung that died on setup is named in the summary (#835)" {
    export REVIEWER_LADDER_QWEN_SETTINGS="$FIXTURES/qwen_malformed.json"
    export REVIEWER_LADDER_CODEX_CACHE="$FIXTURES/codex_full.json"
    fake_codex_probe() { [ "$1" = "codex-auto-review" ]; }
    export REVIEWER_LADDER_CODEX_PROBE=fake_codex_probe
    fake_checkout() { echo "$BATS_TEST_TMPDIR"; }
    export -f fake_checkout
    export REVIEWER_LADDER_CHECKOUT_CMD=fake_checkout
    fake_run() { _note_setup_failure "cannot resolve the review base"; return 2; }
    export -f fake_run
    export REVIEWER_LADDER_RUN_CMD=fake_run
    fake_post() { echo "SHOULD NOT POST" >&2; }
    export -f fake_post
    export REVIEWER_LADDER_POST_CMD=fake_post

    run run_fallback_review o r 474 BLOCKED "" 5000 "[]"
    [ "$status" -eq 1 ]
    [[ "$output" == *"no rung available ("*" — setup failed: cannot resolve the review base"* ]]
    [[ "$output" != *"SHOULD NOT POST"* ]]
}

@test "run_fallback_review: a plain review failure keeps the unavailable-rung summary (#835)" {
    export REVIEWER_LADDER_QWEN_SETTINGS="$FIXTURES/qwen_malformed.json"
    export REVIEWER_LADDER_CODEX_CACHE="$FIXTURES/codex_full.json"
    fake_codex_probe() { [ "$1" = "codex-auto-review" ]; }
    export REVIEWER_LADDER_CODEX_PROBE=fake_codex_probe
    fake_checkout() { echo "$BATS_TEST_TMPDIR"; }
    export -f fake_checkout
    export REVIEWER_LADDER_CHECKOUT_CMD=fake_checkout
    fake_run() { return 1; }
    export -f fake_run
    export REVIEWER_LADDER_RUN_CMD=fake_run

    run run_fallback_review o r 474 BLOCKED "" 5000 "[]"
    [ "$status" -eq 1 ]
    [[ "$output" == *"no rung available (qwen"* ]]
    [[ "$output" != *"setup failed"* ]]
}

_ladder_ready_for_codex() {
    export REVIEWER_LADDER_QWEN_SETTINGS="$FIXTURES/qwen_malformed.json"
    export REVIEWER_LADDER_CODEX_CACHE="$FIXTURES/codex_full.json"
    fake_codex_probe() { [ "$1" = "codex-auto-review" ]; }
    export REVIEWER_LADDER_CODEX_PROBE=fake_codex_probe
    # A dedicated dir: the ladder tears the checkout down with rm -rf.
    fake_checkout() { mkdir -p "$BATS_TEST_TMPDIR/wt" && echo "$BATS_TEST_TMPDIR/wt"; }
    export -f fake_checkout
    export REVIEWER_LADDER_CHECKOUT_CMD=fake_checkout
    fake_run() { echo "1 finding"; }
    export -f fake_run
    export REVIEWER_LADDER_RUN_CMD=fake_run
    unset REVIEWER_LADDER_POST_CMD
}

@test "setup reasons are de-duplicated and joined for the summary (#835)" {
    LADDER_SETUP_REASONS="$BATS_TEST_TMPDIR/reasons"
    _note_setup_failure "cannot resolve the review base"
    _note_setup_failure "review App not installed"
    _note_setup_failure "cannot resolve the review base"
    run _setup_reasons
    [ "$output" = "cannot resolve the review base; review App not installed" ]
}

@test "a rung's recorded setup reason reaches the no-rung summary (#835)" {
    _ladder_ready_for_codex
    fake_run() { _note_setup_failure "review App not installed"; return 2; }
    export -f fake_run

    run run_fallback_review o r 474 BLOCKED "" 5000 "[]"
    [ "$status" -eq 1 ]
    [[ "$output" == *"no rung available ("*" — setup failed: review App not installed"* ]]
}

@test "run_fallback_review: an unreadable App installation is named, never guessed as missing (#835)" {
    _ladder_ready_for_codex
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    printf 'x' >"$BATS_TEST_TMPDIR/app.pem"
    printf '{"app_id":"1","pem":"%s/app.pem"}' "$BATS_TEST_TMPDIR" >"$BATS_TEST_TMPDIR/app.json"
    export REVIEWER_LADDER_APP_CONFIG="$BATS_TEST_TMPDIR/app.json"
    printf '#!/bin/bash\nif [ "$1" = dgst ]; then echo sig; else cat; fi\n' >"$BATS_TEST_TMPDIR/bin/openssl"
    printf '#!/bin/bash\nexit 22\n' >"$BATS_TEST_TMPDIR/bin/curl"
    chmod +x "$BATS_TEST_TMPDIR/bin/openssl" "$BATS_TEST_TMPDIR/bin/curl"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"

    run run_fallback_review o r 474 BLOCKED "" 5000 "[]"
    [ "$status" -eq 1 ]
    # curl exit 22 is any HTTP error: the reason must not claim a 404 it cannot see.
    [[ "$output" == *"review not posted — setup failed: review App installation unreadable"* ]]
}

@test "run_fallback_review: a 404 when posting the review is named (#835)" {
    _ladder_ready_for_codex
    _ladder_app_token() { echo tok; }
    gh() { cat >/dev/null; echo "gh: Not Found (HTTP 404)" >&2; return 1; }
    export -f _ladder_app_token gh

    run run_fallback_review o r 474 BLOCKED "" 5000 "[]"
    [ "$status" -eq 1 ]
    [[ "$output" == *"review not posted — setup failed: posting the review returned 404"* ]]
}

@test "run_fallback_review: a non-setup post failure adds no setup summary (#835)" {
    _ladder_ready_for_codex
    _ladder_app_token() { echo tok; }
    gh() { cat >/dev/null; echo "gh: HTTP 500" >&2; return 1; }
    export -f _ladder_app_token gh

    run run_fallback_review o r 474 BLOCKED "" 5000 "[]"
    [ "$status" -eq 1 ]
    [[ "$output" != *"setup failed"* ]]
}

@test "print_status falls back to stderr, never to silence, when common.sh is absent" {
    run bash -c "unset -f print_status; LIB_DIR=/nonexistent; source '$BATS_TEST_DIRNAME/../ai_clients/claude/hooks/lib/reviewer_ladder.sh'; declare -F print_status >/dev/null && print_status warning hello"
    [ "$status" -eq 0 ]
    [ "$output" = "warning: hello" ]
}

@test "codex review: a base that is not a git ref fails closed, calling no runtime" {
    codex() { echo "RUNTIME CALLED" >&2; return 0; }
    export -f codex
    export REVIEWER_LADDER_BASE=origin/no-such-branch-xyz
    run _run_runtime_review codex codex-auto-review "" 447
    [ "$status" -eq 2 ]
    [[ "$output" != *"RUNTIME CALLED"* ]]
}

# --- PR-head resolution & assertion (dotfiles-linux-dev#487) ----------------------
#
# codex review diffs the AMBIENT WORKING TREE, never a PR by number. Measured
# live 2026-09-23: invoked for PR #474 from the repo root on master, it
# posted "No changes are present relative to the specified merge base" as a
# forged clean review — re-run from a detached worktree at #474's real head,
# same function, same args, 3 findings (two P1). These tests prove both
# halves the fix must hold: a checkout AT the PR's head is accepted, and a
# checkout AT the base (the exact measured bug) is refused with nothing
# posted.

_make_two_commit_repo() {
    local dir="$1"
    mkdir -p "$dir"
    git -C "$dir" init --quiet
    git -C "$dir" config user.email t@example.com
    git -C "$dir" config user.name t
    echo base >"$dir/f.txt"
    git -C "$dir" add f.txt
    git -C "$dir" commit --quiet -m base
    BASE_SHA="$(git -C "$dir" rev-parse HEAD)"
    echo pr-change >"$dir/f.txt"
    git -C "$dir" add f.txt
    git -C "$dir" commit --quiet -m "pr change"
    HEAD_SHA="$(git -C "$dir" rev-parse HEAD)"
}

@test "assert_worktree_matches_pr: a checkout AT the PR's head passes" {
    local repo="$BATS_TEST_TMPDIR/repo-match"
    _make_two_commit_repo "$repo"
    fake_head_sha() { printf '%s\n' "$HEAD_SHA"; }
    export -f fake_head_sha
    export REVIEWER_LADDER_HEAD_SHA_CMD=fake_head_sha

    run assert_worktree_matches_pr "$repo" o r 487
    [ "$status" -eq 0 ]
}

@test "assert_worktree_matches_pr: a checkout AT the base — the measured #487 bug — is refused" {
    local repo="$BATS_TEST_TMPDIR/repo-base"
    _make_two_commit_repo "$repo"
    git -C "$repo" checkout --quiet "$BASE_SHA"
    fake_head_sha() { printf '%s\n' "$HEAD_SHA"; }
    export -f fake_head_sha
    export REVIEWER_LADDER_HEAD_SHA_CMD=fake_head_sha

    run assert_worktree_matches_pr "$repo" o r 487
    [ "$status" -eq 1 ]
}

@test "assert_worktree_matches_pr: fails closed when the forge reports no head at all" {
    local repo="$BATS_TEST_TMPDIR/repo-noanswer"
    _make_two_commit_repo "$repo"
    fake_head_sha() { :; }
    export -f fake_head_sha
    export REVIEWER_LADDER_HEAD_SHA_CMD=fake_head_sha

    run assert_worktree_matches_pr "$repo" o r 487
    [ "$status" -eq 1 ]
}

# --- ABSENT vs CONTRADICTED forge answer (dotfiles-linux-dev#543) -----------------
#
# assert_worktree_matches_pr is called directly (not via `run`) in these
# three so ASSERT_WORKTREE_STATUS — a plain global, same pattern as
# CODEX_MODEL/QWEN_MODEL above — survives past the call; `run` forks a
# subshell and would discard it.

@test "assert_worktree_matches_pr: status is unanswerable when the forge gives no head" {
    local repo="$BATS_TEST_TMPDIR/repo-status-unanswerable"
    _make_two_commit_repo "$repo"
    fake_head_sha() { :; }
    export -f fake_head_sha
    export REVIEWER_LADDER_HEAD_SHA_CMD=fake_head_sha

    local rc=0
    assert_worktree_matches_pr "$repo" o r 487 || rc=$?
    [ "$rc" -eq 1 ]
    [ "$ASSERT_WORKTREE_STATUS" = "unanswerable" ]
}

@test "assert_worktree_matches_pr: status is mismatched when the forge answers but differs" {
    local repo="$BATS_TEST_TMPDIR/repo-status-mismatched"
    _make_two_commit_repo "$repo"
    git -C "$repo" checkout --quiet "$BASE_SHA"
    fake_head_sha() { printf '%s\n' "$HEAD_SHA"; }
    export -f fake_head_sha
    export REVIEWER_LADDER_HEAD_SHA_CMD=fake_head_sha

    local rc=0
    assert_worktree_matches_pr "$repo" o r 487 || rc=$?
    [ "$rc" -eq 1 ]
    [ "$ASSERT_WORKTREE_STATUS" = "mismatched" ]
}

@test "assert_worktree_matches_pr: status is matched when HEAD equals the forge's answer" {
    local repo="$BATS_TEST_TMPDIR/repo-status-matched"
    _make_two_commit_repo "$repo"
    fake_head_sha() { printf '%s\n' "$HEAD_SHA"; }
    export -f fake_head_sha
    export REVIEWER_LADDER_HEAD_SHA_CMD=fake_head_sha

    local rc=0
    assert_worktree_matches_pr "$repo" o r 487 || rc=$?
    [ "$rc" -eq 0 ]
    [ "$ASSERT_WORKTREE_STATUS" = "matched" ]
}

@test "assert_worktree_matches_pr: fails closed on an unreadable dir" {
    fake_head_sha() { echo deadbeef; }
    export -f fake_head_sha
    export REVIEWER_LADDER_HEAD_SHA_CMD=fake_head_sha

    run assert_worktree_matches_pr "$BATS_TEST_TMPDIR/does-not-exist" o r 487
    [ "$status" -eq 1 ]
}

@test "_pr_head_sha: override receives owner, repo, and PR number" {
    fake() { printf '%s/%s#%s\n' "$1" "$2" "$3"; }
    export -f fake
    export REVIEWER_LADDER_HEAD_SHA_CMD=fake
    run _pr_head_sha o r 487
    [ "$output" = "o/r#487" ]
}

# --- REST over GraphQL for both injectable seams (dotfiles-linux-dev#543) ---------
#
# Both defaults used to shell out to GraphQL (`gh pr view --json`, `gh pr
# comment`), which is the surface that stays refused during exactly the
# outage the fallback rung exists for. A dry run never invokes either
# default (see the "dry-run never reaches a live probe" test above), so it
# is not evidence here — these stub `gh` itself and assert on its argv.

@test "_pr_head_sha: default command is REST (pulls/{n}.head.sha), never gh pr view --json" {
    unset REVIEWER_LADDER_HEAD_SHA_CMD
    GH_LOG="$BATS_TEST_TMPDIR/gh-head-sha.log"
    : >"$GH_LOG"
    gh() { printf '%s\n' "$*" >>"$GH_LOG"; echo deadbeef; }
    export -f gh
    export GH_LOG

    run _pr_head_sha o r 487
    [ "$status" -eq 0 ]
    [ "$output" = "deadbeef" ]
    run grep -F -- '--json' "$GH_LOG"
    [ "$status" -ne 0 ]
    run grep -F -- 'api repos/o/r/pulls/487' "$GH_LOG"
    [ "$status" -eq 0 ]
}

# --- dotfiles-linux-dev#555: the head-date lookup ladder_already_covered anchors on ---------------------

@test "_pr_head_committed_at: override receives owner, repo, and PR number" {
    fake() { printf '%s/%s#%s\n' "$1" "$2" "$3"; }
    export -f fake
    export REVIEWER_LADDER_HEAD_DATE_CMD=fake
    run _pr_head_committed_at o r 487
    [ "$output" = "o/r#487" ]
}

@test "_pr_head_committed_at: default command is REST, built on _pr_head_sha, never GraphQL" {
    unset REVIEWER_LADDER_HEAD_DATE_CMD REVIEWER_LADDER_HEAD_SHA_CMD
    GH_LOG="$BATS_TEST_TMPDIR/gh-head-date.log"
    : >"$GH_LOG"
    gh() {
        printf '%s\n' "$*" >>"$GH_LOG"
        case "$*" in
        *"pulls/487"*) echo deadbeef ;;
        *"commits/deadbeef"*) echo "2026-09-27T13:28:42Z" ;;
        *) return 1 ;;
        esac
    }
    export -f gh
    export GH_LOG

    run _pr_head_committed_at o r 487
    [ "$status" -eq 0 ]
    [ "$output" = "2026-09-27T13:28:42Z" ]
    run grep -F -- '--json' "$GH_LOG"
    [ "$status" -ne 0 ]
    run grep -F -- 'api repos/o/r/commits/deadbeef' "$GH_LOG"
    [ "$status" -eq 0 ]
}

@test "_pr_head_committed_at: empty when the head sha itself cannot be resolved" {
    unset REVIEWER_LADDER_HEAD_DATE_CMD
    fake_sha() { :; }
    export -f fake_sha
    export REVIEWER_LADDER_HEAD_SHA_CMD=fake_sha

    run _pr_head_committed_at o r 487
    [ "$status" -eq 1 ]
    [ -z "$output" ]
}

@test "_post_pr_review: a COMMENT review on the head commit, as the App token, over REST (#624)" {
    unset REVIEWER_LADDER_POST_CMD
    GH_LOG="$BATS_TEST_TMPDIR/gh-post.log"
    : >"$GH_LOG"
    gh() {
        printf 'token=%s %s\n' "${GH_TOKEN:-}" "$*" >>"$GH_LOG"
        cat >>"$GH_LOG"
    }
    _ladder_app_token() { echo "app-installation-token"; }
    export -f gh _ladder_app_token
    export GH_LOG

    run _post_pr_review o r 487 "hello world" "$HEAD_SHA"
    [ "$status" -eq 0 ]
    run grep -F -- 'token=app-installation-token api --method POST repos/o/r/pulls/487/reviews' "$GH_LOG"
    [ "$status" -eq 0 ]
    run grep -F -- "\"commit_id\":\"$HEAD_SHA\"" "$GH_LOG"
    [ "$status" -eq 0 ]
    run grep -F -- '"event":"COMMENT"' "$GH_LOG"
    [ "$status" -eq 0 ]
    run grep -F -- 'issues/487/comments' "$GH_LOG"
    [ "$status" -ne 0 ]
}

# dotfiles-linux-dev#1016: warn (never block) when the poster is not on the roster.
_roster_stub() {
    unset REVIEWER_LADDER_POST_CMD
    export REVIEWER_LADDER_POSTER="some-ladder[bot]"
    ROSTER_YAML="$1"
    GH_LOG="$BATS_TEST_TMPDIR/gh-roster.log"
    gh() {
        case "$*" in
            *contents/.review-bots.yaml*)
                [ -n "$ROSTER_YAML" ] || { echo "Not Found (HTTP 404)" >&2; return 1; }
                [ "$ROSTER_YAML" = "EMPTY" ] && return 0
                printf '%s' "$ROSTER_YAML" | base64 ;;
            *) printf '%s\n' "$*" >>"$GH_LOG"; cat >/dev/null ;;
        esac
    }
    _ladder_app_token() { echo "app-installation-token"; }
    export -f gh _ladder_app_token
    export ROSTER_YAML GH_LOG
}

@test "_post_pr_review: a readable empty roster warns (#1016)" {
    _roster_stub EMPTY
    run --separate-stderr _post_pr_review o r 487 "hi" "$HEAD_SHA"
    [ "$status" -eq 0 ]
    [[ "$stderr" == *"does not list some-ladder[bot]"* ]]
}

@test "_post_pr_review: roster entry without [bot] counts, as in the gate (#1016)" {
    _roster_stub $'bots:\n  - login: some-ladder\n'
    run --separate-stderr _post_pr_review o r 487 "hi" "$HEAD_SHA"
    [ "$status" -eq 0 ]
    [ -z "$stderr" ]
}

@test "_post_pr_review: quoted roster entry warns, since the gate never counts it (#1016)" {
    _roster_stub $'bots:\n  - login: "some-ladder[bot]"\n'
    run --separate-stderr _post_pr_review o r 487 "hi" "$HEAD_SHA"
    [ "$status" -eq 0 ]
    [[ "$stderr" == *"does not list some-ladder[bot]"* ]]
}

@test "_post_pr_review: roster lists the poster, no warning (#1016)" {
    _roster_stub $'bots:\n  - login: other[bot]\n  - login: some-ladder[bot]\n'
    run --separate-stderr _post_pr_review o r 487 "hi" "$HEAD_SHA"
    [ "$status" -eq 0 ]
    [ -z "$stderr" ]
}

@test "_post_pr_review: roster omits the poster, warning names it, still posts (#1016)" {
    _roster_stub $'bots:\n  - login: other[bot]\n'
    run --separate-stderr _post_pr_review o r 487 "hi" "$HEAD_SHA"
    [ "$status" -eq 0 ]
    [[ "$stderr" == *"o/r"* ]]
    [[ "$stderr" == *"  - login: some-ladder[bot]"* ]]
    run grep -F -- 'pulls/487/reviews' "$GH_LOG"
    [ "$status" -eq 0 ]
}

@test "_post_pr_review: no roster file, no warning (#1016)" {
    _roster_stub ""
    run --separate-stderr _post_pr_review o r 487 "hi" "$HEAD_SHA"
    [ "$status" -eq 0 ]
    [ -z "$stderr" ]
}

@test "_post_pr_review: no App configured fails loudly and never posts as the owner (#624)" {
    unset REVIEWER_LADDER_POST_CMD
    export REVIEWER_LADDER_APP_CONFIG="$BATS_TEST_TMPDIR/absent.json"
    gh() { echo "GH CALLED" >&2; }
    export -f gh

    run _post_pr_review o r 487 "hello world" "$HEAD_SHA"
    [ "$status" -eq 1 ]
    [[ "$output" == *"ladder identity not configured"* ]]
    [[ "$output" != *"GH CALLED"* ]]
}

@test "_post_pr_review: the owner's GH_TOKEN is replaced by the App token, never forwarded (#624)" {
    unset REVIEWER_LADDER_POST_CMD
    export GH_TOKEN="owner-token"
    GH_LOG="$BATS_TEST_TMPDIR/gh-owner.log"
    : >"$GH_LOG"
    gh() { printf 'token=%s\n' "${GH_TOKEN:-}" >>"$GH_LOG"; cat >/dev/null; }
    _ladder_app_token() { echo "app-installation-token"; }
    export -f gh _ladder_app_token
    export GH_LOG

    run _post_pr_review o r 487 "hello" "$HEAD_SHA"
    [ "$status" -eq 0 ]
    run grep -F -- 'owner-token' "$GH_LOG"
    [ "$status" -ne 0 ]
    run grep -F -- 'token=app-installation-token' "$GH_LOG"
    [ "$status" -eq 0 ]
}

@test "_post_pr_review: an unconfigured App never reaches gh even with an owner GH_TOKEN set (#624)" {
    unset REVIEWER_LADDER_POST_CMD
    export GH_TOKEN="owner-token"
    export REVIEWER_LADDER_APP_CONFIG="$BATS_TEST_TMPDIR/absent.json"
    gh() { echo "GH CALLED" >&2; }
    curl() { echo "CURL CALLED" >&2; }
    export -f gh curl

    run _post_pr_review o r 487 "hello" "$HEAD_SHA"
    [ "$status" -eq 1 ]
    [[ "$output" != *"GH CALLED"* ]]
    [[ "$output" != *"CURL CALLED"* ]]
}

@test "ladder_poster_login: the App's <slug>[bot], read from the App config (#624)" {
    unset REVIEWER_LADDER_POSTER
    export REVIEWER_LADDER_APP_CONFIG="$BATS_TEST_TMPDIR/app.json"
    echo '{"app_id":1,"slug":"some-ladder","pem":"/x"}' >"$REVIEWER_LADDER_APP_CONFIG"
    run ladder_poster_login
    [ "$output" = "some-ladder[bot]" ]
}

@test "already-covered: the App's own submitted review on this head blocks a re-review (#624)" {
    export REVIEWER_LADDER_POSTER='some-ladder[bot]'
    resolve_fallback_reviewer() { echo "SHOULD NOT RESOLVE" >&2; return 1; }
    fake_reviews() {
        jq -cn --arg a "$MARKER_BODY" --arg s "$FRESH_CREATED_AT" \
            '[{user:{login:"some-ladder[bot]"},body:$a,submitted_at:$s}]'
    }
    export -f resolve_fallback_reviewer fake_reviews
    export MARKER_BODY FRESH_CREATED_AT REVIEWER_LADDER_REVIEWS_CMD=fake_reviews

    run run_fallback_review o r 42 BLOCKED "" 5000 "[]"
    [ "$status" -eq 0 ]
    [[ "$output" == *"already covered"* ]]
    [[ "$output" != *"SHOULD NOT RESOLVE"* ]]
}

@test "_pr_remote_url: default fetches from the forge's owner/repo, never a local remote name" {
    unset REVIEWER_LADDER_REMOTE_URL_CMD
    run _pr_remote_url someowner somerepo
    [ "$output" = "https://github.com/someowner/somerepo.git" ]
}

@test "_pr_remote_url: override receives owner and repo" {
    fake() { printf '%s@%s\n' "$1" "$2"; }
    export -f fake
    export REVIEWER_LADDER_REMOTE_URL_CMD=fake
    run _pr_remote_url o r
    [ "$output" = "o@r" ]
}

# --- _checkout_pr_worktree: the real (non-overridden) fetch+worktree path ---
#
# CodeRabbit's review of this PR flagged that only the override contract was
# exercised — the real `git fetch`/`worktree add` path could have its
# assertion call deleted and no test would notice. These fetch from a LOCAL
# bare repo (via REVIEWER_LADDER_REMOTE_URL_CMD pointed at a `file://` path,
# never the network) so the real code path runs end to end, deterministically.

_make_bare_remote_with_pr() {
    local bare="$1" pr_number="$2"
    git init --quiet --bare "$bare"
    local work="$BATS_TEST_TMPDIR/seed-$pr_number"
    git clone --quiet "$bare" "$work"
    git -C "$work" config user.email t@example.com
    git -C "$work" config user.name t
    echo base >"$work/f.txt"
    git -C "$work" add f.txt
    git -C "$work" commit --quiet -m base
    git -C "$work" push --quiet origin HEAD:refs/heads/main
    BASE_SHA="$(git -C "$work" rev-parse HEAD)"
    echo change >"$work/f.txt"
    git -C "$work" add f.txt
    git -C "$work" commit --quiet -m "pr change"
    git -C "$work" push --quiet origin "HEAD:refs/pull/$pr_number/head"
    PR_HEAD_SHA="$(git -C "$work" rev-parse HEAD)"
}

@test "_checkout_pr_worktree: real path fetches by explicit URL, verifies, and tears down clean" {
    export TMPDIR="$BATS_TEST_TMPDIR"
    local bare="$BATS_TEST_TMPDIR/remote-555.git"
    _make_bare_remote_with_pr "$bare" 555
    fake_url() { printf 'file://%s\n' "$bare"; }
    export -f fake_url
    export REVIEWER_LADDER_REMOTE_URL_CMD=fake_url
    fake_head_sha() { printf '%s\n' "$PR_HEAD_SHA"; }
    export -f fake_head_sha
    export REVIEWER_LADDER_HEAD_SHA_CMD=fake_head_sha
    unset REVIEWER_LADDER_CHECKOUT_CMD

    local rc=0
    _checkout_pr_worktree o r 555 || rc=$?
    [ "$rc" -eq 0 ]
    [ -d "$PR_WORKTREE_DIR" ]
    [ "$(git -C "$PR_WORKTREE_DIR" rev-parse HEAD)" = "$PR_HEAD_SHA" ]

    local wt="$PR_WORKTREE_DIR"
    _teardown_pr_worktree "$wt"
    [ ! -d "$wt" ]
}

@test "_checkout_pr_worktree: real path refuses and leaks nothing when the fetched ref isn't the forge's head" {
    export TMPDIR="$BATS_TEST_TMPDIR"
    local bare="$BATS_TEST_TMPDIR/remote-556.git"
    _make_bare_remote_with_pr "$bare" 556
    fake_url() { printf 'file://%s\n' "$bare"; }
    export -f fake_url
    export REVIEWER_LADDER_REMOTE_URL_CMD=fake_url
    # the forge claims an unreachable sha is the PR's head, so the fetch by
    # sha fails and the stale pull ref is used — the #487 mismatch shape, now hit through the real fetch/worktree-add code path.
    fake_head_sha() { printf '%s\n' deadbeefdeadbeefdeadbeefdeadbeefdeadbeef; }
    export -f fake_head_sha
    export REVIEWER_LADDER_HEAD_SHA_CMD=fake_head_sha
    unset REVIEWER_LADDER_CHECKOUT_CMD

    local rc=0
    _checkout_pr_worktree o r 556 || rc=$?
    [ "$rc" -eq 1 ]
    [ -z "$PR_WORKTREE_DIR" ]
    run bash -c "compgen -G \"$TMPDIR/reviewer-ladder-pr556-*\""
    [ "$status" -ne 0 ]
}

@test "_checkout_pr_worktree: real path — a mismatch reports 'is not the forge's head', never 'cannot reach the forge'" {
    export TMPDIR="$BATS_TEST_TMPDIR"
    local bare="$BATS_TEST_TMPDIR/remote-556b.git"
    _make_bare_remote_with_pr "$bare" 5561
    fake_url() { printf 'file://%s\n' "$bare"; }
    export -f fake_url
    export REVIEWER_LADDER_REMOTE_URL_CMD=fake_url
    fake_head_sha() { printf '%s\n' deadbeefdeadbeefdeadbeefdeadbeefdeadbeef; }
    export -f fake_head_sha
    export REVIEWER_LADDER_HEAD_SHA_CMD=fake_head_sha
    unset REVIEWER_LADDER_CHECKOUT_CMD

    run _checkout_pr_worktree o r 5561
    [ "$status" -eq 1 ]
    [[ "$output" == *"is not the forge's head"* ]]
    [[ "$output" != *"cannot reach the forge"* ]]
}

@test "_checkout_pr_worktree: real path — an ABSENT forge answer reports 'cannot reach the forge', never 'does not match' (dotfiles-linux-dev#543)" {
    export TMPDIR="$BATS_TEST_TMPDIR"
    local bare="$BATS_TEST_TMPDIR/remote-557.git"
    _make_bare_remote_with_pr "$bare" 557
    fake_url() { printf 'file://%s\n' "$bare"; }
    export -f fake_url
    export REVIEWER_LADDER_REMOTE_URL_CMD=fake_url
    # the forge does not answer at all — e.g. a GraphQL outage — never a
    # real, differing sha. This is the exact #543 bug: it used to be
    # reported identically to the mismatch case above.
    fake_head_sha() { :; }
    export -f fake_head_sha
    export REVIEWER_LADDER_HEAD_SHA_CMD=fake_head_sha
    unset REVIEWER_LADDER_CHECKOUT_CMD

    run _checkout_pr_worktree o r 557
    [ "$status" -eq 1 ]
    [[ "$output" == *"cannot reach the forge to verify the head"* ]]
    [[ "$output" != *"is not the forge's head"* ]]
}

@test "_checkout_pr_worktree: reviews the REST sha when refs/pull/N/head is stale (#1025)" {
    export TMPDIR="$BATS_TEST_TMPDIR"
    local bare="$BATS_TEST_TMPDIR/remote-1025.git"
    _make_bare_remote_with_pr "$bare" 1025
    local work="$BATS_TEST_TMPDIR/seed-1025" stale_sha="$PR_HEAD_SHA"
    echo newer >"$work/f.txt"
    git -C "$work" add f.txt
    git -C "$work" commit --quiet -m "pushed after the pull ref went stale"
    git -C "$work" push --quiet origin HEAD:refs/heads/feat
    export REST_SHA="$(git -C "$work" rev-parse HEAD)"
    [ "$REST_SHA" != "$stale_sha" ]
    [ "$(git -C "$bare" rev-parse refs/pull/1025/head)" = "$stale_sha" ]
    fake_url() { printf 'file://%s\n' "$bare"; }
    export -f fake_url
    export REVIEWER_LADDER_REMOTE_URL_CMD=fake_url
    fake_head_sha() { printf '%s\n' "$REST_SHA"; }
    export -f fake_head_sha
    export REVIEWER_LADDER_HEAD_SHA_CMD=fake_head_sha
    unset REVIEWER_LADDER_CHECKOUT_CMD

    _checkout_pr_worktree o r 1025
    [ "$(git -C "$PR_WORKTREE_DIR" rev-parse HEAD)" = "$REST_SHA" ]
    _teardown_pr_worktree "$PR_WORKTREE_DIR"
}

@test "run_ladder_review.sh: exits non-zero when every rung refused (#1025)" {
    local bin="$BATS_TEST_TMPDIR/bin"
    mkdir -p "$bin"
    cat >"$bin/gh" <<'GH'
#!/bin/bash
case "$*" in
*"/commits/"*) echo "1970-01-01T00:00:00Z" ;;
*"/comments"*) echo '' ;;
*) echo "$HEAD_SHA clean" ;;
esac
GH
    chmod +x "$bin/gh"
    git remote add origin https://github.com/o/r.git
    # qwen is down; codex probes fine but its checkout is refused (the #1025 shape)
    export -f _default_rung_down
    export REVIEWER_LADDER_QWEN_PROBE=_default_rung_down
    export REVIEWER_LADDER_CODEX_PROBE=true
    _refuse_checkout() { :; }
    export -f _refuse_checkout
    export REVIEWER_LADDER_CHECKOUT_CMD=_refuse_checkout
    export REVIEWER_LADDER_CODEX_CACHE="$FIXTURES/codex_full.json"
    PATH="$bin:$PATH" run bash "$BATS_TEST_DIRNAME/../ai_clients/claude/hooks/run_ladder_review.sh" 7
    [ "$status" -ne 0 ]
    [[ "$output" == *"cannot check out a verified head"* ]]
}

# --- dotfiles-linux-dev#857: concurrent checkouts must not race on FETCH_HEAD ---

@test "_checkout_pr_worktree: a fetch for another PR landing mid-checkout cannot swap the head (#857)" {
    export TMPDIR="$BATS_TEST_TMPDIR"
    local bare="$BATS_TEST_TMPDIR/remote-857.git"
    _make_bare_remote_with_pr "$bare" 857
    local pr_a_sha="$PR_HEAD_SHA"
    local work="$BATS_TEST_TMPDIR/seed-857"
    echo other >"$work/f.txt"
    command git -C "$work" commit --quiet -am "other pr"
    command git -C "$work" push --quiet origin "HEAD:refs/pull/858/head"
    local pr_b_sha
    pr_b_sha="$(command git -C "$work" rev-parse HEAD)"
    [ "$pr_a_sha" != "$pr_b_sha" ]

    fake_url() { printf 'file://%s\n' "$bare"; }
    export -f fake_url
    export REVIEWER_LADDER_REMOTE_URL_CMD=fake_url
    export PR_A_SHA="$pr_a_sha" BARE="$bare"
    fake_head_sha() { printf '%s\n' "$PR_A_SHA"; }
    export -f fake_head_sha
    export REVIEWER_LADDER_HEAD_SHA_CMD=fake_head_sha
    unset REVIEWER_LADDER_CHECKOUT_CMD

    # Simulate the race deterministically: right after PR 857's fetch, a
    # "concurrent run" fetches PR 858 into the same repository's FETCH_HEAD.
    # The sentinel file proves the race actually fired, so a refspec respelling
    # cannot turn this into a test that passes without exercising anything.
    export RACE_SENTINEL="$BATS_TEST_TMPDIR/race-fired"
    git() {
        command git "$@"
        local rc=$?
        if [ "$1" = "fetch" ] && [[ "$*" == *"+$PR_A_SHA:"* ]]; then
            command git fetch --quiet "file://$BARE" "pull/858/head" 2>/dev/null
            : >"$RACE_SENTINEL"
        fi
        return $rc
    }

    local rc=0
    _checkout_pr_worktree o r 857 || rc=$?
    # Tear down before asserting so a failing assertion cannot leak the worktree.
    local head_sha=""
    [ "$rc" -eq 0 ] && head_sha="$(command git -C "$PR_WORKTREE_DIR" rev-parse HEAD)"
    [ "$rc" -ne 0 ] || _teardown_pr_worktree "$PR_WORKTREE_DIR"
    [ -e "$RACE_SENTINEL" ]
    [ "$rc" -eq 0 ]
    [ "$head_sha" = "$pr_a_sha" ]
    run command git for-each-ref "refs/ladder/pr857-*"
    [ -z "$output" ]
}

# --- _run_runtime_review: an empty diff is an error, never a finding --------

@test "codex review: an empty diff is an ERROR that posts nothing — never a finding" {
    git() { [ "$1" = rev-parse ] && return 0; command git "$@"; }
    codex() {
        printf 'No changes are present relative to the specified merge base; HEAD is exactly the merge base commit.\n'
    }
    export -f git codex
    export REVIEWER_LADDER_BASE=origin/master
    run _run_runtime_review codex codex-auto-review "" 474
    [ "$status" -eq 1 ]
}

@test "codex review: a literally empty stdout is also an ERROR, never a finding" {
    git() { [ "$1" = rev-parse ] && return 0; command git "$@"; }
    codex() { :; }
    export -f git codex
    export REVIEWER_LADDER_BASE=origin/master
    run _run_runtime_review codex codex-auto-review "" 474
    [ "$status" -eq 1 ]
}

@test "codex review: runs in WORKDIR and strips its absolute path from findings" {
    git() { [ "$1" = rev-parse ] && return 0; command git "$@"; }
    codex() { printf 'issue at %s/ai_clients/claude/hooks/lib/x.sh:12\n' "$PWD"; }
    export -f git codex
    export REVIEWER_LADDER_BASE=origin/master
    local workdir="$BATS_TEST_TMPDIR/wt-474"
    mkdir -p "$workdir"

    run _run_runtime_review codex codex-auto-review "" 474 "$workdir"
    [ "$status" -eq 0 ]
    [ "$output" = "issue at ai_clients/claude/hooks/lib/x.sh:12" ]
}

@test "codex review: strips the CANONICAL worktree path too, not just the logical one given" {
    # CodeRabbit finding: \${TMPDIR:-/tmp} can differ from its realpath (e.g.
    # macOS /tmp -> /private/tmp) — a symlinked workdir reproduces that shape
    # locally: codex resolves its cwd's realpath itself, so the string it
    # emits is the CANONICAL path, never the logical \$workdir handed in.
    local real_dir="$BATS_TEST_TMPDIR/real-475"
    local workdir="$BATS_TEST_TMPDIR/link-475"
    mkdir -p "$real_dir"
    ln -s "$real_dir" "$workdir"
    git() { [ "$1" = rev-parse ] && return 0; command git "$@"; }
    codex() { printf 'issue at %s/x.sh:1\n' "$(pwd -P)"; }
    export -f git codex
    export REVIEWER_LADDER_BASE=origin/master

    run _run_runtime_review codex codex-auto-review "" 475 "$workdir"
    [ "$status" -eq 0 ]
    [ "$output" = "issue at x.sh:1" ]
}

# --- run_fallback_review: end to end, the PR's own worked example -----------

@test "run_fallback_review: codex posts when the resolved checkout is verified" {
    export REVIEWER_LADDER_QWEN_SETTINGS="$FIXTURES/qwen_malformed.json"
    export REVIEWER_LADDER_CODEX_CACHE="$FIXTURES/codex_full.json"
    fake_codex_probe() { [ "$1" = "codex-auto-review" ]; }
    export REVIEWER_LADDER_CODEX_PROBE=fake_codex_probe
    fake_checkout() { echo "$BATS_TEST_TMPDIR"; }
    export -f fake_checkout
    export REVIEWER_LADDER_CHECKOUT_CMD=fake_checkout
    fake_run() { echo "3 findings, two P1"; }
    export -f fake_run
    export REVIEWER_LADDER_RUN_CMD=fake_run
    fake_post() { printf 'POSTED:%s\n' "$4"; }
    export -f fake_post
    export REVIEWER_LADDER_POST_CMD=fake_post

    run run_fallback_review o r 474 BLOCKED "" 5000 "[]"
    [ "$status" -eq 0 ]
    [[ "$output" == *"POSTED:"* ]]
    [[ "$output" == *"3 findings, two P1"* ]]
}

@test "run_fallback_review: refuses and posts nothing when the checkout can't be verified (the base-checkout case)" {
    export REVIEWER_LADDER_QWEN_SETTINGS="$FIXTURES/qwen_malformed.json"
    export REVIEWER_LADDER_CODEX_CACHE="$FIXTURES/codex_full.json"
    fake_codex_probe() { [ "$1" = "codex-auto-review" ]; }
    export REVIEWER_LADDER_CODEX_PROBE=fake_codex_probe
    fake_checkout() { :; } # empty output == assert_worktree_matches_pr failed
    export -f fake_checkout
    export REVIEWER_LADDER_CHECKOUT_CMD=fake_checkout
    fake_run() { echo "SHOULD NOT RUN" >&2; }
    export -f fake_run
    export REVIEWER_LADDER_RUN_CMD=fake_run
    fake_post() { echo "SHOULD NOT POST" >&2; }
    export -f fake_post
    export REVIEWER_LADDER_POST_CMD=fake_post

    run run_fallback_review o r 474 BLOCKED "" 5000 "[]"
    [ "$status" -eq 1 ]
    [[ "$output" != *"SHOULD NOT RUN"* ]]
    [[ "$output" != *"SHOULD NOT POST"* ]]
}

# --- kimi / coderabbit / copilot rungs (dotfiles-linux-dev#626) ----------------

# Fake CLI on PATH. MODE: ok | forbidden (403, exit 1) | quota (exit 1) | hang.
# Every invocation's argv is appended to $BATS_TEST_TMPDIR/<name>.argv.
_fake_cli() {
    local name="$1" mode="$2"
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    cat >"$BATS_TEST_TMPDIR/bin/$name" <<SH
#!/bin/bash
echo "\$*" >>"$BATS_TEST_TMPDIR/$name.argv"
case "$mode" in
ok) echo OK ;;
forbidden) echo "403 subscription does not have access" >&2; exit 1 ;;
quota) echo "quota exhausted" >&2; exit 1 ;;
hang) sleep 30 ;;
esac
SH
    chmod +x "$BATS_TEST_TMPDIR/bin/$name"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

_only_cli_rungs() {
    export REVIEWER_LADDER_QWEN_SETTINGS=/nonexistent
    export REVIEWER_LADDER_CODEX_CACHE=/nonexistent
    unset REVIEWER_LADDER_KIMI_PROBE REVIEWER_LADDER_CODERABBIT_PROBE REVIEWER_LADDER_COPILOT_PROBE REVIEWER_LADDER_CLAUDE_PROBE
    export REVIEWER_LADDER_PROBE_TIMEOUT=1
}

@test "kimi rung is selected when its live probe passes" {
    _only_cli_rungs
    _fake_cli kimi ok
    _fake_cli coderabbit forbidden
    _fake_cli copilot forbidden
    _fake_cli claude ok
    resolve_fallback_reviewer
    [ "$LADDER_RUNTIME" = "kimi" ]
    # a cheaper rung resolved: claude must never have been called
    [ ! -e "$BATS_TEST_TMPDIR/claude.argv" ]
}

@test "coderabbit rung is selected when its probe passes and kimi is down" {
    _only_cli_rungs
    _fake_cli kimi forbidden
    _fake_cli coderabbit ok
    _fake_cli copilot forbidden
    resolve_fallback_reviewer
    [ "$LADDER_RUNTIME" = "coderabbit" ]
}

@test "copilot rung is selected when kimi and coderabbit are down" {
    _only_cli_rungs
    _fake_cli kimi quota
    _fake_cli coderabbit quota
    _fake_cli copilot ok
    resolve_fallback_reviewer
    [ "$LADDER_RUNTIME" = "copilot" ]
}

@test "each new rung is skipped on 403, quota and timeout, one log line each" {
    _only_cli_rungs
    _fake_cli kimi forbidden
    _fake_cli coderabbit quota
    _fake_cli copilot hang
    _fake_cli claude forbidden
    run resolve_fallback_reviewer
    [ "$status" -eq 1 ]
    [ "$(grep -c 'rung kimi skipped' <<<"$output")" -eq 1 ]
    [ "$(grep -c 'rung coderabbit skipped' <<<"$output")" -eq 1 ]
    [ "$(grep -c 'rung copilot skipped' <<<"$output")" -eq 1 ]
}

@test "full ladder falls through all five rungs to no rung available" {
    _only_cli_rungs
    _fake_cli kimi forbidden
    _fake_cli coderabbit forbidden
    _fake_cli copilot forbidden
    _fake_cli claude quota
    export REVIEWER_LADDER_HEAD_SHA_CMD=_default_fake_head_sha
    run run_fallback_review o r 1 CLEAN 0 99999 '[]'
    [ "$status" -ne 0 ]
    [[ "$output" == *"no rung available"* ]]
}

@test "no rung available writes '<epoch> none' to the git common dir's ladder-last-probe (#818)" {
    _only_cli_rungs
    _fake_cli kimi forbidden
    _fake_cli coderabbit forbidden
    _fake_cli copilot forbidden
    _fake_cli claude quota
    export REVIEWER_LADDER_HEAD_SHA_CMD=_default_fake_head_sha
    run run_fallback_review o r 1 CLEAN 0 99999 '[]'
    [ "$status" -ne 0 ]
    [[ "$(cat .git/ladder-last-probe)" =~ ^[0-9]+\ none$ ]]
}

_cli_run_harness() {
    _only_cli_rungs
    # copilot's probe checks for "OK" in the output, so its stub must print it
    probe_ok() { echo OK; }
    export -f probe_ok
    # claude is pinned down: these tests must never reach the real, paid CLI
    export REVIEWER_LADDER_KIMI_PROBE=false REVIEWER_LADDER_CODERABBIT_PROBE=true \
        REVIEWER_LADDER_COPILOT_PROBE=probe_ok REVIEWER_LADDER_CLAUDE_PROBE=false
    # a SUBDIR: the ladder tears down whatever "worktree" it was handed after
    # every attempt, and handing it $BATS_TEST_TMPDIR itself deletes the test's
    # own scratch files mid-run
    fake_checkout() { mkdir -p "$BATS_TEST_TMPDIR/wt" && echo "$BATS_TEST_TMPDIR/wt"; }
    export -f fake_checkout
    export REVIEWER_LADDER_CHECKOUT_CMD=fake_checkout
    fake_post() { printf 'POSTED:%s\n' "$4"; }
    export -f fake_post
    export REVIEWER_LADDER_POST_CMD=fake_post
}

@test "a rung whose probe passes but whose review fails falls through to the next" {
    _cli_run_harness
    fake_run() {
        [ "$1" = "coderabbit" ] && { echo "Review rate limited" >&2; return 1; }
        echo "copilot found 1 P2"
    }
    export -f fake_run
    export REVIEWER_LADDER_RUN_CMD=fake_run

    run run_fallback_review o r 474 BLOCKED "" 5000 "[]"
    [ "$status" -eq 0 ]
    [[ "$output" == *"rung coderabbit skipped: review failed"* ]]
    [[ "$output" == *"POSTED:"*"runtime: copilot"*"copilot found 1 P2"* ]]
}

@test "an empty review is never posted as a clean one" {
    _cli_run_harness
    fake_run() { [ "$1" = "copilot" ] && echo "real finding"; return 0; }
    export -f fake_run
    export REVIEWER_LADDER_RUN_CMD=fake_run

    run run_fallback_review o r 474 BLOCKED "" 5000 "[]"
    [ "$status" -eq 0 ]
    [[ "$output" == *"rung coderabbit skipped: review failed or returned nothing"* ]]
    [[ "$output" == *"runtime: copilot"* ]]
    [[ "$output" != *"runtime: coderabbit"* ]]
}

@test "a failed probe runs once per invocation, never again on a fall-through re-resolve" {
    _cli_run_harness
    mkdir -p "$BATS_TEST_TMPDIR"
    export PROBE_LOG="$BATS_TEST_TMPDIR/kimi.probes"
    kimi_probe_counted() { echo x >>"$PROBE_LOG"; return 1; }
    export -f kimi_probe_counted
    export REVIEWER_LADDER_KIMI_PROBE=kimi_probe_counted
    fake_run() {
        [ "$1" = "coderabbit" ] && return 1
        echo "copilot found 1 P2"
    }
    export -f fake_run
    export REVIEWER_LADDER_RUN_CMD=fake_run

    run run_fallback_review o r 474 BLOCKED "" 5000 "[]"
    [ "$status" -eq 0 ]
    [ "$(wc -l <"$PROBE_LOG")" -eq 1 ]
    [[ "$output" == *"rung kimi excluded earlier this run"* ]]
    [[ "$output" == *"runtime: copilot"* ]]
}

@test "every rung failing its review ends in no rung available, posting nothing" {
    _cli_run_harness
    fake_run() { return 1; }
    export -f fake_run
    export REVIEWER_LADDER_RUN_CMD=fake_run

    run run_fallback_review o r 474 BLOCKED "" 5000 "[]"
    [ "$status" -eq 1 ]
    [[ "$output" == *"no rung available"* ]]
    [[ "$output" != *"POSTED:"* ]]
}

@test "coderabbit invocation never carries --use-credits or an api key" {
    _fake_cli coderabbit ok
    _fake_cli kimi ok
    local wd="$BATS_TEST_TMPDIR/wd"
    git init -q "$wd"
    git -C "$wd" -c user.email=a@b -c user.name=t commit -q --allow-empty -m x
    git -C "$wd" branch -M master
    export REVIEWER_LADDER_BASE=master
    cd "$wd"
    run _run_runtime_review coderabbit default "" 7 "$wd"
    grep -q -- '--agent --base' "$BATS_TEST_TMPDIR/coderabbit.argv"
    run grep -e '--use-credits' -e '--api-key' "$BATS_TEST_TMPDIR/coderabbit.argv"
    [ "$status" -ne 0 ]
    # only comments may mention the flag; no code line of the lib may
    run bash -c "grep -v '^[[:space:]]*#' '$BATS_TEST_DIRNAME/../ai_clients/claude/hooks/lib/reviewer_ladder.sh' | grep -e '--use-credits' -e '--api-key'"
    [ "$status" -ne 0 ]
}

@test "claude is the last-resort rung: selected only when all earlier rungs fail" {
    _only_cli_rungs
    _fake_cli kimi forbidden
    _fake_cli coderabbit forbidden
    _fake_cli copilot quota
    _fake_cli claude ok
    resolve_fallback_reviewer
    [ "$LADDER_RUNTIME" = "claude" ]
    [ "$LADDER_SIGNAL" = "last-resort" ]
    [[ "$(ladder_attribution_line "$LADDER_RUNTIME" "$LADDER_MODEL" "$LADDER_SIGNAL" abc)" == "Fallback review — runtime: claude, model: default (selected by: last-resort)"* ]]
}

@test "claude rung is skipped on a session/usage limit error" {
    _only_cli_rungs
    _fake_cli kimi forbidden
    _fake_cli coderabbit forbidden
    _fake_cli copilot forbidden
    _fake_cli claude quota
    run resolve_fallback_reviewer
    [ "$status" -eq 1 ]
    [[ "$output" == *"rung claude skipped"* ]]
}

@test "claude review gets no tools and no MCP, and runs inside the PR checkout" {
    # The diff in the prompt is untrusted PR content: any tool -- even Read --
    # would let an injected instruction fetch a credential into the posted
    # review (#624 review). So the run gets an EMPTY tool set, not a deny list.
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    cat >"$BATS_TEST_TMPDIR/bin/claude" <<SH
#!/bin/bash
printf '%s\n' "\$PWD" >"$BATS_TEST_TMPDIR/claude.pwd"
printf '[%s]' "\$@" >>"$BATS_TEST_TMPDIR/claude.argv"
printf '1 finding\n## Verdict\nok\n'
SH
    chmod +x "$BATS_TEST_TMPDIR/bin/claude"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
    local wd="$BATS_TEST_TMPDIR/wd"
    git init -q "$wd"
    git -C "$wd" -c user.email=a@b -c user.name=t commit -q --allow-empty -m x
    git -C "$wd" branch -M master
    git -C "$wd" branch base
    echo hi >"$wd/f"
    git -C "$wd" add f
    git -C "$wd" -c user.email=a@b -c user.name=t commit -q -m y
    export REVIEWER_LADDER_BASE=base
    cd "$wd"
    run _run_runtime_review claude default "" 7 "$wd"
    [ "$status" -eq 0 ]
    grep -qF -- '[--tools][]' "$BATS_TEST_TMPDIR/claude.argv"
    grep -qF -- '[--strict-mcp-config]' "$BATS_TEST_TMPDIR/claude.argv"
    grep -qF -- '[--settings][{"disableAllHooks":true}]' "$BATS_TEST_TMPDIR/claude.argv"
    run grep -E -- '--allowedTools|--dangerously|bypassPermissions|--permission-mode' "$BATS_TEST_TMPDIR/claude.argv"
    [ "$status" -ne 0 ]
    # the run happened inside the PR checkout, even when the caller sits elsewhere
    cd "$BATS_TEST_TMPDIR"
    run _run_runtime_review claude default "" 7 "$wd"
    [ "$status" -eq 0 ]
    [ "$(cat "$BATS_TEST_TMPDIR/claude.pwd")" = "$wd" ]
}

@test "the claude probe passes when the caller's stdin is an open pipe (#634)" {
    # A CLI in -p mode reads a non-TTY stdin to EOF; under a background caller
    # that pipe never closes, so the probe used to time out every time.
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    cat >"$BATS_TEST_TMPDIR/bin/claude" <<'SH'
#!/bin/bash
cat >/dev/null
echo OK
SH
    chmod +x "$BATS_TEST_TMPDIR/bin/claude"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
    unset REVIEWER_LADDER_CLAUDE_PROBE
    export REVIEWER_LADDER_PROBE_TIMEOUT=3
    run bash -c "source '$BATS_TEST_DIRNAME/../ai_clients/claude/hooks/lib/reviewer_ladder.sh'; sleep 10 | _claude_entitlement_probe"
    [ "$status" -eq 0 ]
}

@test "a diff larger than MAX_ARG_STRLEN still reaches the CLI rung (#634)" {
    # The prompt is one argv string; the kernel refuses any single argument over
    # 131072 bytes with E2BIG before the CLI starts. Measured on blueprintx#552.
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    cat >"$BATS_TEST_TMPDIR/bin/claude" <<SH
#!/bin/bash
printf '%s\n' "\${#2}" >"$BATS_TEST_TMPDIR/claude.promptlen"
printf '1 finding\n## Verdict\nok\n'
SH
    chmod +x "$BATS_TEST_TMPDIR/bin/claude"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
    local wd="$BATS_TEST_TMPDIR/wd"
    git init -q "$wd"
    git -C "$wd" -c user.email=a@b -c user.name=t commit -q --allow-empty -m x
    git -C "$wd" branch -M master
    git -C "$wd" branch base
    head -c 300000 /dev/zero | tr '\0' 'a' | fold -w 100 >"$wd/big"
    git -C "$wd" add big
    git -C "$wd" -c user.email=a@b -c user.name=t commit -q -m y
    export REVIEWER_LADDER_BASE=base
    cd "$wd"
    run _run_runtime_review claude default "" 7 "$wd"
    [ "$status" -eq 0 ]
    [ "$(cat "$BATS_TEST_TMPDIR/claude.promptlen")" -lt 131072 ]
}

_partial_repo() {
    local wd="$BATS_TEST_TMPDIR/wd"
    git init -q "$wd"
    git -C "$wd" -c user.email=a@b -c user.name=t commit -q --allow-empty -m x
    git -C "$wd" branch -M master
    git -C "$wd" branch base
    if [ "$1" = big ]; then
        head -c 300000 /dev/zero | tr '\0' 'a' | fold -w 100 >"$wd/f"
    else
        echo small >"$wd/f"
    fi
    git -C "$wd" add f
    git -C "$wd" -c user.email=a@b -c user.name=t commit -q -m y
    export REVIEWER_LADDER_BASE=base
    cd "$wd"
}

_fake_claude_review() {
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    cat >"$BATS_TEST_TMPDIR/bin/claude" <<SH
#!/bin/bash
printf '%s\n' "\$2" >"$BATS_TEST_TMPDIR/claude.prompt"
printf '1 finding\n## Verdict\nok\n'
SH
    chmod +x "$BATS_TEST_TMPDIR/bin/claude"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

@test "a truncated diff is flagged partial in the prompt and the posted review (#636)" {
    _fake_claude_review
    _partial_repo big
    run _run_runtime_review claude default "" 7 "$BATS_TEST_TMPDIR/wd"
    [ "$status" -eq 0 ]
    [[ "$output" == *"diff truncated at 120000 of "*"this review covers only the first part"* ]]
    grep -q "diff truncated at 120000 of" "$BATS_TEST_TMPDIR/claude.prompt"
}

@test "the claude rung prompt says it has no tools and ends on the Verdict ask (#916)" {
    _fake_claude_review
    _partial_repo big
    run _run_runtime_review claude default "" 7 "$BATS_TEST_TMPDIR/wd"
    [ "$status" -eq 0 ]
    local prompt
    prompt="$(cat "$BATS_TEST_TMPDIR/claude.prompt")"
    [[ "$prompt" == *"You have no tools and cannot read files"* ]]
    [ "$(grep -o "## Verdict" <<<"$prompt" | wc -l)" -eq 1 ]
    [[ "$prompt" == *"NOTE: diff truncated"*"End with a '## Verdict' section"*"Diff:"* ]]
}

@test "a diff with a latin-1 byte reaches the claude rung as valid UTF-8 (#1351)" {
    _fake_claude_review
    _partial_repo small
    printf 'caf\xe7 \xc3\xa9\n' >"$BATS_TEST_TMPDIR/wd/f"
    git -C "$BATS_TEST_TMPDIR/wd" -c user.email=a@b -c user.name=t commit -q -am z
    run _run_runtime_review claude default "" 7 "$BATS_TEST_TMPDIR/wd"
    [ "$status" -eq 0 ]
    iconv -f UTF-8 -t UTF-8 "$BATS_TEST_TMPDIR/claude.prompt" >/dev/null
    grep -qF 'caf\xe7' "$BATS_TEST_TMPDIR/claude.prompt"
}

@test "a multi-byte malformed sequence is escaped byte by byte (#1351)" {
    run bash -c "source '$BATS_TEST_DIRNAME/../ai_clients/claude/hooks/lib/reviewer_ladder.sh'; printf 'a\xe2\x82b \xc3\xa9 \xf0\x9f' | _utf8_escape_invalid"
    [ "$status" -eq 0 ]
    [ "$output" = 'a\xe2\x82b é \xf0\x9f' ]
}

@test "a byte cap through a multibyte character still yields valid UTF-8 (#1351)" {
    _fake_claude_review
    local pad
    for pad in "" x xx; do
        _partial_repo small
        # 3-byte chars: one of the three paddings puts the 120000 cut mid-character
        head -c 150000 /dev/zero | tr '\0' 'a' | sed 's/aaa/│/g' >"$BATS_TEST_TMPDIR/wd/f$pad"
        git -C "$BATS_TEST_TMPDIR/wd" add .
        git -C "$BATS_TEST_TMPDIR/wd" -c user.email=a@b -c user.name=t commit -q -m z
        run _run_runtime_review claude default "" 7 "$BATS_TEST_TMPDIR/wd"
        [ "$status" -eq 0 ]
        iconv -f UTF-8 -t UTF-8 "$BATS_TEST_TMPDIR/claude.prompt" >/dev/null
        rm -rf "$BATS_TEST_TMPDIR/wd"
    done
}

@test "a missing perl is a named setup failure, not an empty diff (#1351)" {
    _fake_claude_review
    _partial_repo small
    printf '#!/bin/bash\nexit 2\n' >"$BATS_TEST_TMPDIR/bin/perl"
    chmod +x "$BATS_TEST_TMPDIR/bin/perl"
    run _run_runtime_review claude default "" 7 "$BATS_TEST_TMPDIR/wd"
    [ "$status" -eq 2 ]
    [[ "$output" == *"perl with the Encode module is required"* ]]
}

@test "a diff under the cap carries no partial-review notice (#636)" {
    _fake_claude_review
    _partial_repo small
    run _run_runtime_review claude default "" 7 "$BATS_TEST_TMPDIR/wd"
    [ "$status" -eq 0 ]
    [[ "$output" != *"truncated"* ]]
}

@test "coderabbit review is called with stdin closed (#636)" {
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    cat >"$BATS_TEST_TMPDIR/bin/coderabbit" <<'SH'
#!/bin/bash
if [ "$(readlink /proc/self/fd/0)" = /dev/null ]; then echo "stdin closed"; else echo "stdin open"; fi
SH
    chmod +x "$BATS_TEST_TMPDIR/bin/coderabbit"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
    _partial_repo small
    run bash -c "source '$BATS_TEST_DIRNAME/../ai_clients/claude/hooks/lib/reviewer_ladder.sh'; sleep 3 | _run_runtime_review coderabbit default '' 7 '$BATS_TEST_TMPDIR/wd'"
    [ "$status" -eq 0 ]
    [[ "$output" == *"stdin closed"* ]]
}

# --- coderabbit NDJSON extraction (dotfiles-linux-dev#642) ----------------------

_coderabbit_ndjson_run() {
    local wd="$BATS_TEST_TMPDIR/wd"
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    printf '#!/bin/bash\ncat "%s"\n' "$1" >"$BATS_TEST_TMPDIR/bin/coderabbit"
    chmod +x "$BATS_TEST_TMPDIR/bin/coderabbit"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
    git init -q "$wd"
    git -C "$wd" -c user.email=a@b -c user.name=t commit -q --allow-empty -m x
    git -C "$wd" branch -M master
    export REVIEWER_LADDER_BASE=master
    cd "$wd"
    run _run_runtime_review coderabbit default "" 7 "$wd"
}

@test "coderabbit rung posts findings text, never raw NDJSON lines" {
    _coderabbit_ndjson_run "$BATS_TEST_DIRNAME/fixtures/coderabbit_agent.ndjson"
    [ "$status" -eq 0 ]
    [[ "$output" == *'- **major** `bin/a.sh`: Review comment at @bin/a.sh around lines 4 - 9:'* ]]
    [[ "$output" == *"Guard the push"* ]]
    [[ "$output" == *"2 finding(s) across 2 reviewed file(s)."* ]]
    [[ "$output" != *'"type"'* ]]
    [[ "$output" != *"untrusted review data"* ]]
    [[ "$output" != *"heartbeat"* ]]
}

@test "coderabbit rung fails when the stream holds no findings and no complete event" {
    printf '%s\n' '{"type":"heartbeat","status":"reviewing"}' 'not json' >"$BATS_TEST_TMPDIR/empty.ndjson"
    _coderabbit_ndjson_run "$BATS_TEST_TMPDIR/empty.ndjson"
    [ "$status" -ne 0 ]
    [ -z "$output" ]
}

@test "coderabbit rung passes plain-text output through unchanged" {
    printf '%s\n' '- bin/a.sh:4 guard the push' '- bin/b.sh:9 quote the path' >"$BATS_TEST_TMPDIR/plain.txt"
    _coderabbit_ndjson_run "$BATS_TEST_TMPDIR/plain.txt"
    [ "$status" -eq 0 ]
    [ "$output" = "$(cat "$BATS_TEST_TMPDIR/plain.txt")" ]
}

@test "coderabbit rung fails on blank output" {
    printf '\n  \n' >"$BATS_TEST_TMPDIR/blank.txt"
    _coderabbit_ndjson_run "$BATS_TEST_TMPDIR/blank.txt"
    [ "$status" -ne 0 ]
    [ -z "$output" ]
}

# --- stale base and transcript-as-review (dotfiles-linux-dev#666) -----------------

@test "the review base is refreshed from the remote, not left at the last fetch (#666)" {
    unset REVIEWER_LADDER_BASE_FETCH_CMD
    local remote="$BATS_TEST_TMPDIR/remote.git" wd="$BATS_TEST_TMPDIR/wd" other="$BATS_TEST_TMPDIR/other"
    git init -q --bare -b main "$remote"
    git clone -q "$remote" "$wd" 2>/dev/null
    git -C "$wd" -c user.email=a@b -c user.name=t commit -q --allow-empty -m one
    git -C "$wd" push -q origin HEAD:main
    git -C "$wd" fetch -q origin
    git clone -q "$remote" "$other" 2>/dev/null
    git -C "$other" -c user.email=a@b -c user.name=t commit -q --allow-empty -m two
    git -C "$other" push -q origin HEAD:main
    local tip
    tip="$(git -C "$other" rev-parse HEAD)"
    [ "$(git -C "$wd" rev-parse origin/main)" != "$tip" ]
    export REVIEWER_LADDER_BASE=origin/main
    cd "$wd"
    run _review_base_ref
    [ "$status" -eq 0 ]
    [ "$(git -C "$wd" rev-parse origin/main)" = "$tip" ]
}

@test "an unreachable remote keeps the old base instead of failing the rung (#666)" {
    unset REVIEWER_LADDER_BASE_FETCH_CMD
    local wd="$BATS_TEST_TMPDIR/wd"
    git init -q -b main "$wd"
    git -C "$wd" -c user.email=a@b -c user.name=t commit -q --allow-empty -m one
    git -C "$wd" remote add origin "$BATS_TEST_TMPDIR/nowhere.git"
    git -C "$wd" update-ref refs/remotes/origin/main HEAD
    export REVIEWER_LADDER_BASE=origin/main
    cd "$wd"
    run _review_base_ref
    [ "$status" -eq 0 ]
    [[ "$output" == *"origin/main" ]]
}

_claude_review_with_output() {
    local wd="$BATS_TEST_TMPDIR/wd"
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    printf '#!/bin/bash\ncat "%s"\n' "$1" >"$BATS_TEST_TMPDIR/bin/claude"
    chmod +x "$BATS_TEST_TMPDIR/bin/claude"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
    git init -q "$wd"
    git -C "$wd" -c user.email=a@b -c user.name=t commit -q --allow-empty -m x
    git -C "$wd" branch -M master
    git -C "$wd" branch base
    echo hi >"$wd/f"
    git -C "$wd" add f
    git -C "$wd" -c user.email=a@b -c user.name=t commit -q -m y
    export REVIEWER_LADDER_BASE=base
    cd "$wd"
    run _run_runtime_review claude default "" 7 "$wd"
}

@test "claude rung refuses a tool-call transcript as the review (#666)" {
    printf '%s\n' "I'll verify the diff against the actual worktree." '<invoke name="Bash">' '</invoke>' >"$BATS_TEST_TMPDIR/out.txt"
    _claude_review_with_output "$BATS_TEST_TMPDIR/out.txt"
    [ "$status" -ne 0 ]
    [[ "$output" != *"<invoke"* ]]
}

@test "claude rung refuses prose with no verdict section (#666)" {
    printf '%s\n' "Looks fine, one nit in f." >"$BATS_TEST_TMPDIR/out.txt"
    _claude_review_with_output "$BATS_TEST_TMPDIR/out.txt"
    [ "$status" -ne 0 ]
    [[ "$output" == *"no verdict section"* ]]
}

@test "claude rung refuses an attribute-less <invoke> even with a verdict (#684 review)" {
    printf '%s\n' '<invoke>' '</invoke>' "## Verdict" "approve" >"$BATS_TEST_TMPDIR/out.txt"
    _claude_review_with_output "$BATS_TEST_TMPDIR/out.txt"
    [ "$status" -ne 0 ]
}

@test "claude rung refuses a near-miss heading like ## Verdictless (#684 review)" {
    printf '%s\n' "- f:1 nit" "## Verdictless" "approve" >"$BATS_TEST_TMPDIR/out.txt"
    _claude_review_with_output "$BATS_TEST_TMPDIR/out.txt"
    [ "$status" -ne 0 ]
}

@test "claude rung posts a finished review that ends in a verdict (#666)" {
    printf '%s\n' "- f:1 nit" "## Verdict" "approve" >"$BATS_TEST_TMPDIR/out.txt"
    _claude_review_with_output "$BATS_TEST_TMPDIR/out.txt"
    [ "$status" -eq 0 ]
    [[ "$output" == *"## Verdict"* ]]
}

# --- run_ladder_review.sh wrapper (dotfiles-linux-dev#738) -------------------
# The wrapper is copied beside a stub lib so run_fallback_review just prints its
# arguments; `gh` and `git` are stubbed on PATH. No network, no runtime.

make_wrapper_sandbox() {
    SANDBOX="$BATS_TEST_TMPDIR/hooks"
    mkdir -p "$SANDBOX/lib" "$BATS_TEST_TMPDIR/bin"
    cp "$BATS_TEST_DIRNAME/../ai_clients/claude/hooks/run_ladder_review.sh" "$SANDBOX/"
    cat > "$SANDBOX/lib/reviewer_ladder.sh" <<'STUB'
run_fallback_review() { printf 'ARGS %s\n' "$*"; }
STUB
    cat > "$BATS_TEST_TMPDIR/bin/git" <<'STUB'
#!/bin/bash
echo "git@github.com:acme/widgets.git"
STUB
    cat > "$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/bin/bash
case "$*" in
    *pulls/7*) echo "abc123 dirty" ;;
    *commits/abc123*) echo "2026-01-02T03:04:05Z" ;;
    *comments*) echo '{"id":1}' ;;
esac
STUB
    chmod +x "$BATS_TEST_TMPDIR/bin/"*
}

@test "run_ladder_review rejects a non-integer PR argument" {
    make_wrapper_sandbox
    for bad in "" abc 0 -1 "7; rm -rf x" 1.5; do
        run env PATH="$BATS_TEST_TMPDIR/bin:$PATH" bash "$SANDBOX/run_ladder_review.sh" "$bad"
        [ "$status" -eq 2 ]
    done
    run env PATH="$BATS_TEST_TMPDIR/bin:$PATH" bash "$SANDBOX/run_ladder_review.sh" 7 8
    [ "$status" -eq 2 ]
}

@test "run_ladder_review derives the pushed epoch from the head commit, not NOW" {
    make_wrapper_sandbox
    run env PATH="$BATS_TEST_TMPDIR/bin:$PATH" bash "$SANDBOX/run_ladder_review.sh" 7
    [ "$status" -eq 0 ]
    expected="$(date -d 2026-01-02T03:04:05Z +%s)"
    [[ "$output" == "ARGS acme widgets 7 DIRTY $expected "* ]]
    now="$(echo "$output" | awk '{print $7}')"
    [ "$now" -gt "$expected" ]
}

@test "run_ladder_review fails closed when the comments read fails" {
    make_wrapper_sandbox
    cat > "$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/bin/bash
case "$*" in
    *pulls/7*) echo "abc123 dirty" ;;
    *commits/abc123*) echo "2026-01-02T03:04:05Z" ;;
    *comments*) echo "HTTP 502" >&2; exit 1 ;;
esac
STUB
    run env PATH="$BATS_TEST_TMPDIR/bin:$PATH" bash "$SANDBOX/run_ladder_review.sh" 7
    [ "$status" -eq 1 ]
    [[ "$output" != *"ARGS"* ]]
}

@test "run_ladder_review fails closed on an empty head commit date" {
    make_wrapper_sandbox
    cat > "$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/bin/bash
case "$*" in
    *pulls/7*) echo "abc123 dirty" ;;
    *commits/abc123*) echo "" ;;
    *comments*) echo '{"id":1}' ;;
esac
STUB
    run env PATH="$BATS_TEST_TMPDIR/bin:$PATH" bash "$SANDBOX/run_ladder_review.sh" 7
    [ "$status" -eq 1 ]
    [[ "$output" != *"ARGS"* ]]
}

@test "run_fallback_review: a CLI that exits 2 on its own is not reported as a setup failure (#835)" {
    _ladder_ready_for_codex
    fake_run() { return 2; }
    export -f fake_run
    export REVIEWER_LADDER_RUN_CMD=fake_run

    run run_fallback_review o r 474 BLOCKED "" 5000 "[]"
    [ "$status" -eq 1 ]
    [[ "$output" == *"no rung available (qwen"* ]]
    [[ "$output" != *"setup failed"* ]]
}

@test "run_fallback_review: an earlier rung's setup reason is not blamed for a post failure (#835)" {
    _ladder_ready_for_codex
    unset REVIEWER_LADDER_CLAUDE_PROBE
    export REVIEWER_LADDER_PROBE_TIMEOUT=1
    _fake_cli claude ok
    fake_run() { if [ "$1" = codex ]; then _note_setup_failure "cannot resolve the review base"; return 2; fi; echo "finding"; }
    export -f fake_run
    export REVIEWER_LADDER_RUN_CMD=fake_run
    _ladder_app_token() { echo tok; }
    gh() { cat >/dev/null; echo "gh: HTTP 500" >&2; return 1; }
    export -f _ladder_app_token gh

    run run_fallback_review o r 474 BLOCKED "" 5000 "[]"
    [ "$status" -eq 1 ]
    [[ "$output" != *"setup failed"* ]]
    [[ "$output" != *"cannot resolve the review base"* ]]
}
