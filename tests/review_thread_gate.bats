#!/usr/bin/env bats
#
# Unit tests for ai_clients/claude/hooks/lib/review_thread_gate.sh
#
# Scope: mostly `_gate_problems_filter`, the jq program that decides whether a review thread
# still needs a reply or a resolve, tested against fixtures rather than through
# gate_pr_thread_state() end to end. Two tests at the bottom (dotfiles-linux-dev#398) close that last
# gap with a stubbed `gh`: gate_pr_thread_state() itself now has a contract test on both the
# success path (a usable, non-empty GATE_DETAIL) and the fail-closed path (unreadable after 3
# attempts, never `clean`) -- a regression in the retry loop or the roster-file wiring above the
# filters could otherwise ship with every filter test still green.
#
# Why this file exists: the filter aborted with `jq: error: Cannot index array with string
# "author"` (exit 5) whenever a roster file was present AND the PR had at least one thread. The
# workflow runs the gate under `set -euo pipefail`, so the step died before printing any verdict
# -- a required check failing with no diagnostic. It stayed invisible because every PR gated
# until dotfiles-linux-dev#325 had zero threads, and `nodes[]` over an empty list never evaluates the
# body. A fixture with one thread is all it takes to catch it, which is what these tests are.
#
# Run locally:  bats tests/            (install with: sudo apt-get install -y bats)

setup() {
    GATE="$(cd "$BATS_TEST_DIRNAME/.." && pwd)/ai_clients/claude/hooks/lib/review_thread_gate.sh"
    # A body long enough to count as substantive (the filter's --argjson min is 100 chars).
    LONG_BODY="$(printf 'x%.0s' {1..150})"
    # shellcheck source=ai_clients/claude/hooks/lib/review_thread_gate.sh
    source "$GATE"
    MARKER="$_gate_ladder_marker_re"
}

# thread_fixture <isResolved> <human-reply-body>
# One review thread: a bot comment, then a human reply of the given body.
thread_fixture() {
    jq -nc --argjson resolved "$1" --arg bot "$LONG_BODY" --arg human "$2" '{
      data: { repository: { pullRequest: { reviewThreads: {
        totalCount: 1,
        nodes: [ { isResolved: $resolved, path: "a.sh", comments: {
          totalCount: 2,
          nodes: [
            { author: { login: "coderabbitai", __typename: "Bot"  }, body: $bot   },
            { author: { login: "guilhermegor", __typename: "User" }, body: $human }
          ] } } ] } } } }
    }'
}

# run_filter <fixture-json> <roster>
run_filter() {
    run bash -c "source '$GATE'; printf '%s' '$1' \
        | jq -r --argjson min 100 --arg roster '$2' \"\$(_gate_problems_filter)\""
}

# ladder_comment_fixture <authorAssociation> <body> [reply_author] [reply_body]
# One PR-level (issue) comment carrying the ladder's attribution line, plus an optional later
# reply from a different author -- the shape gate_pr_thread_state's COMMENT channel reads
# (dotfiles-linux-dev#490). Zero review threads, on purpose: the whole point is that the ladder's
# finding lives ONLY here.
ladder_comment_fixture() {
    jq -nc --arg assoc "$1" --arg body "$2" --arg reply_author "${3:-}" --arg reply_body "${4:-}" '
      ({author:{login:"ci-bot"}, authorAssociation:$assoc, body:$body,
        createdAt:"2026-09-21T20:12:22Z"}) as $lc
      | ([$lc] + (if $reply_author != "" then
          [{author:{login:$reply_author}, authorAssociation:"MEMBER", body:$reply_body,
            createdAt:"2026-09-23T00:00:00Z"}]
        else [] end)) as $nodes
      | { data: { repository: { pullRequest: {
          reviewThreads: { totalCount: 0, nodes: [] },
          comments: { totalCount: ($nodes | length), nodes: $nodes } } } } }
    '
}

# run_comment_filter <fixture-json> [roster, default: no roster file]
run_comment_filter() {
    run bash -c "source '$GATE'; printf '%s' '$1' \
        | jq -r --argjson min 100 --arg marker '$MARKER' --arg roster '${2:-__NO_ROSTER__}' \"\$(_gate_comment_findings_filter)\""
}

# run_reported_filter <fixture-json> <roster>
run_reported_filter() {
    run bash -c "source '$GATE'; printf '%s' '$1' \
        | jq -r --arg roster '$2' --arg marker '$MARKER' --arg refusal \"\$(_gate_greptile_refusal_phrases)\" \"\$(_gate_reported_filter)\""
}

# reviewed_fixture <reviews-json-array> <comments-json-array>
# The two channels _gate_reported_filter reads: submitted review objects and PR-level comments.
# Empty reviewThreads/commits on purpose -- this fixture is only ever fed to the reported filter.
# A report counts only if it is about the CURRENT head, so every fixture needs one. Reviews and
# comments that do not pin their own head default to matching it -- a test about ROSTER matching
# should not have to restate head identity, and a test about head staleness states it explicitly.
HEAD_OID="headoid0"
HEAD_DATE="2026-01-01T00:00:00Z"

reviewed_fixture() {
    jq -nc --argjson revs "$1" --argjson cmts "$2" \
           --arg oid "$HEAD_OID" --arg date "$HEAD_DATE" '
      { data: { repository: { pullRequest: {
          reviews: { totalCount: ($revs | length),
                     nodes: ($revs | map(
                       (if has("state") then . else . + {state:"COMMENTED"} end)
                       | (if has("commit") then . else . + {commit:{oid:$oid}} end))) },
          comments: { totalCount: ($cmts | length),
                      nodes: ($cmts | map(
                        if has("createdAt") then . else . + {createdAt:$date} end)) },
          commits: { nodes: [ { commit: { oid: $oid, committedDate: $date } } ] } } } } }
    '
}

# --- the regression: a roster + a thread used to abort the whole program ------------------------

@test "roster present, thread answered and resolved: silent, exit 0 (was jq exit 5)" {
    run_filter "$(thread_fixture true "$LONG_BODY")" "coderabbitai"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "roster present: does not abort with 'Cannot index array with string'" {
    # The precise failure mode. Asserted by name so a future rewrite that reintroduces
    # `$bots | index(.author.login)` fails here with an explanatory message.
    run_filter "$(thread_fixture false "$LONG_BODY")" "coderabbitai"
    [[ "$output" != *"Cannot index array"* ]]
    [ "$status" -eq 0 ]
}

# --- the verdicts themselves --------------------------------------------------------------------

@test "answered but unresolved: asks for a RESOLVE" {
    run_filter "$(thread_fixture false "$LONG_BODY")" "coderabbitai"
    [ "$status" -eq 0 ]
    [[ "$output" == *"a.sh"* ]]
    [[ "$output" == *"RESOLVING"* ]]
}

@test "no substantive human reply: asks for a REPLY" {
    # "ok" is under the 100-char floor, so it does not count as an answer.
    run_filter "$(thread_fixture false "ok")" "coderabbitai"
    [ "$status" -eq 0 ]
    [[ "$output" == *"needs a REPLY"* ]]
}

@test "a roster member's own comment never counts as the answer" {
    # Only the bot speaks, at length. Resolved or not, that is not somebody answering it.
    fixture="$(jq -nc --arg bot "$LONG_BODY" '{
      data: { repository: { pullRequest: { reviewThreads: {
        totalCount: 1,
        nodes: [ { isResolved: true, path: "a.sh", comments: {
          totalCount: 1,
          nodes: [ { author: { login: "coderabbitai", __typename: "Bot" }, body: $bot } ]
        } } ] } } } }
    }')"
    run_filter "$fixture" "coderabbitai"
    [ "$status" -eq 0 ]
    [[ "$output" == *"needs a REPLY"* ]]
}

@test "the repo's own roster lists greptile: its lone finding needs a REPLY (#721)" {
    # Reads the real .review-bots.yaml, not a hand-written roster string: the defect was the file
    # missing the login, so a fixture roster could never have caught it.
    roster="$(_gate_roster_logins "$BATS_TEST_DIRNAME/../.review-bots.yaml")"
    # A missing file yields __NO_ROSTER__, whose __typename fallback would pass the verdict below
    # for the wrong reason -- so pin that the roster itself loaded and names greptile.
    [[ $'\n'"$roster"$'\n' == *$'\ngreptile-apps\n'* ]]
    fixture="$(jq -nc --arg bot "$LONG_BODY" '{
      data: { repository: { pullRequest: { reviewThreads: {
        totalCount: 1,
        nodes: [ { isResolved: false, path: "a.sh", comments: {
          totalCount: 1,
          nodes: [ { author: { login: "greptile-apps", __typename: "Bot" }, body: $bot } ]
        } } ] } } } }
    }')"
    run_filter "$fixture" "$roster"
    [ "$status" -eq 0 ]
    [[ "$output" == *"needs a REPLY"* ]]
}

# --- the no-roster fallback, which takes the other branch entirely -------------------------------

@test "__NO_ROSTER__ falls back to __typename and still exits 0" {
    run_filter "$(thread_fixture true "$LONG_BODY")" "__NO_ROSTER__"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "__NO_ROSTER__: a Bot comment does not count as the answer" {
    fixture="$(jq -nc --arg bot "$LONG_BODY" '{
      data: { repository: { pullRequest: { reviewThreads: {
        totalCount: 1,
        nodes: [ { isResolved: true, path: "a.sh", comments: {
          totalCount: 1,
          nodes: [ { author: { login: "somebot", __typename: "Bot" }, body: $bot } ]
        } } ] } } } }
    }')"
    run_filter "$fixture" "__NO_ROSTER__"
    [ "$status" -eq 0 ]
    [[ "$output" == *"needs a REPLY"* ]]
}

# --- no threads at all: the shape that hid the bug for its whole lifetime ------------------------

@test "zero threads: silent, exit 0 (this is why the bug went unseen)" {
    fixture='{"data":{"repository":{"pullRequest":{"reviewThreads":{"totalCount":0,"nodes":[]}}}}}'
    run_filter "$fixture" "coderabbitai"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

# --- dotfiles-linux-dev#331: an aborted filter must never reach the `clean` verdict -------------------
#
# `jq ... 2>/dev/null` with the status discarded turns a program ABORT into empty output, and
# empty output is what "nothing to report" looks like — so a crashed filter used to fall through
# to `clean`. That is a silent fail-OPEN on the gate that decides whether findings were answered.
# Measured on #329: the workflow's `set -euo pipefail` turned it into a bare `exit code 5`, while
# the two hook callers — neither uses `set -e` — got `clean` from the very same broken filter.

@test "#331: a filter that aborts yields unreadable, never clean" {
    run bash -c "
        source '$GATE'
        errfile=\"\$(mktemp)\"
        # '.a.b' over an ARRAY is an abort, not an empty match — the shape of the #329 bug.
        out=\"\$(_gate_run_jq '[1,2]' '.a.b' \"\$errfile\")\" || _gate_filter_aborted \"\$errfile\" 'thread'
        echo \"status=\${GATE_STATUS:-unset} detail=\${GATE_DETAIL:-}\"
    "
    [[ "$output" == *"status=unreadable"* ]]
    [[ "$output" != *"status=clean"* ]]
}

@test "#331: the unreadable detail carries jq's own error text" {
    run bash -c "
        source '$GATE'
        errfile=\"\$(mktemp)\"
        out=\"\$(_gate_run_jq '[1,2]' '.a.b' \"\$errfile\")\" || _gate_filter_aborted \"\$errfile\" 'thread'
        echo \"\$GATE_DETAIL\"
    "
    # Without this the failure is a bare exit code — #329 needed a bisect to find.
    [[ "$output" == *"Cannot index array"* ]]
    [[ "$output" == *"not clean"* ]]
}

@test "#331: a filter that legitimately matches nothing still succeeds" {
    # The other direction: an abort and an empty result must stay distinguishable.
    run bash -c "source '$GATE'; errfile=\"\$(mktemp)\"; _gate_run_jq '{\"a\":1}' 'empty' \"\$errfile\""
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

# --- the running filter: the same index() fault, found by extracting it ------------------------

@test "running filter: reports a reviewer check still pending (was an abort)" {
    fixture='{"data":{"repository":{"pullRequest":{"commits":{"nodes":[{"commit":{"statusCheckRollup":{"contexts":{"totalCount":1,"nodes":[{"__typename":"StatusContext","context":"CodeRabbit","state":"PENDING","creator":{"login":"coderabbitai"}}]}}}}]}}}}}'
    run bash -c "source '$GATE'; printf '%s' '$fixture' | jq -r --arg roster 'coderabbitai' \"\$(_gate_running_filter)\""
    [ "$status" -eq 0 ]
    [[ "$output" == *"CodeRabbit"* ]]
}

@test "running filter: ignores the repo's own completed CI" {
    fixture='{"data":{"repository":{"pullRequest":{"commits":{"nodes":[{"commit":{"statusCheckRollup":{"contexts":{"totalCount":1,"nodes":[{"__typename":"CheckRun","name":"bats","status":"COMPLETED","checkSuite":{"app":{"slug":"github-actions"}}}]}}}}]}}}}}'
    run bash -c "source '$GATE'; printf '%s' '$fixture' | jq -r --arg roster 'coderabbitai' \"\$(_gate_running_filter)\""
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "truncated filter: names a page that could not hold every thread" {
    fixture='{"data":{"repository":{"pullRequest":{"reviewThreads":{"totalCount":3,"nodes":[{"isResolved":true,"path":"a.sh","comments":{"totalCount":9,"nodes":[]}}]}}}}}'
    run bash -c "source '$GATE'; printf '%s' '$fixture' | jq -r \"\$(_gate_truncated_filter)\""
    [ "$status" -eq 0 ]
    [[ "$output" == *"3 review threads exist, only 1"* ]]
    [[ "$output" == *"9 comments, only 0 read"* ]]
}

@test "truncated filter: also names a dropped page of the COMMENT channel" {
    fixture='{"data":{"repository":{"pullRequest":{"reviewThreads":{"totalCount":0,"nodes":[]},"comments":{"totalCount":150,"nodes":[]}}}}}'
    run bash -c "source '$GATE'; printf '%s' '$fixture' | jq -r \"\$(_gate_truncated_filter)\""
    [ "$status" -eq 0 ]
    [[ "$output" == *"150 PR comments exist, only 0"*"(comment channel)"* ]]
}

# --- the comment channel (dotfiles-linux-dev#490): the reviewer ladder's fallback review posts as a
# plain PR comment, never a review thread -- run_fallback_review ends in _post_pr_comment, an
# ordinary issue comment. reviewThreads-only tests above cannot see it by construction: this is
# the exact blind spot that reported #453 "clean" while it carried an unanswered [P2] finding.

@test "comment channel: an unanswered ladder finding is not clean, and names the channel" {
    body=$'Fallback review — runtime: codex, model: gpt-5 (selected by: probe)\n\n## Findings\n\n- [P2] unhandled error path'
    run_comment_filter "$(ladder_comment_fixture MEMBER "$body")"
    [ "$status" -eq 0 ]
    [[ "$output" == *"unanswered ladder finding (comment channel)"* ]]
}

@test "comment channel: a substantive later reply from someone else clears it" {
    body=$'Fallback review — runtime: codex, model: gpt-5 (selected by: probe)\n\n## Findings\n\n- [P2] unhandled error path'
    run_comment_filter "$(ladder_comment_fixture MEMBER "$body" guilhermegor "$LONG_BODY")"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "comment channel: a short, non-substantive reply does not count as answered" {
    body=$'Fallback review — runtime: codex, model: gpt-5 (selected by: probe)\n\n## Findings\n\n- [P2] unhandled error path'
    run_comment_filter "$(ladder_comment_fixture MEMBER "$body" guilhermegor "ok")"
    [ "$status" -eq 0 ]
    [[ "$output" == *"unanswered ladder finding (comment channel)"* ]]
}

@test "comment channel: every ladder runtime's marker is recognised, not only qwen/codex (#626)" {
    # A runtime missing from the marker regex makes its finding invisible -- the
    # gate then reads an unanswered [P2] as clean. Each rung the ladder can
    # resolve must be recognised here.
    local rt
    for rt in qwen codex kimi coderabbit copilot claude; do
        body="Fallback review — runtime: $rt, model: default (selected by: live-probe)"$'\n\n## Findings\n\n- [P2] unhandled error path'
        run_comment_filter "$(ladder_comment_fixture MEMBER "$body")"
        [ "$status" -eq 0 ]
        [[ "$output" == *"unanswered ladder finding (comment channel)"* ]]
    done
}

@test "comment channel: a ladder review carrying no findings is clean" {
    body=$'Fallback review — runtime: codex, model: gpt-5 (selected by: probe)\n\nNo issues found in this diff.'
    run_comment_filter "$(ladder_comment_fixture MEMBER "$body")"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "comment channel: a forged marker from a NONE-association commenter is ignored (CWE-345)" {
    # Any PR commenter can type the marker line -- this is the exact hole #455 closed for the
    # merge gate, lifted here. Only OWNER/MEMBER/COLLABORATOR is trusted.
    body=$'Fallback review — runtime: codex, model: gpt-5 (selected by: probe)\n\n## Findings\n\n- [P2] unhandled error path'
    run_comment_filter "$(ladder_comment_fixture NONE "$body")"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "comment channel: an ordinary comment (no marker) is ignored" {
    run_comment_filter "$(ladder_comment_fixture MEMBER "just a normal comment, nothing to see")"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

# --- gate_pr_thread_state: the top-level contract, not just the filters it runs -------------------
# Every test above exercises one jq filter directly; none call gate_pr_thread_state() itself, so a
# regression in the retry loop, the roster-file wiring, or the final status assignment could ship
# with every filter test green (dotfiles-linux-dev#398). These two close that gap: a usable, non-empty
# answer on success, and the deliberate fail-closed path once the API truly cannot be read.

@test "gate_pr_thread_state: success reports problems with a non-empty, parseable answer" {
    local fixture
    fixture="$(mktemp)"
    cat > "$fixture" <<'JSON'
{"data":{"repository":{"pullRequest":{"reviewThreads":{"totalCount":1,"nodes":[{"isResolved":false,"path":"b.sh","comments":{"totalCount":0,"nodes":[]}}]},"comments":{"totalCount":0,"nodes":[]},"commits":{"nodes":[{"commit":{"statusCheckRollup":{"contexts":{"totalCount":0,"nodes":[]}}}}]}}}}}
JSON

    run env GH_FIXTURE="$fixture" GATE_LIB="$GATE" bash -c '
        gh() {
            case "$*" in
                *"-F owner=o -F repo=r -F number=5") cat "$GH_FIXTURE" ;;
                *) return 1 ;;
            esac
        }
        source "$GATE_LIB"
        gate_pr_thread_state o r 5
        echo "status=$GATE_STATUS"
        echo "detail=$GATE_DETAIL"
    '
    rm -f "$fixture"

    [ "$status" -eq 0 ]
    [[ "$output" == *"status=problems"* ]]
    [[ "$output" == *"b.sh"* ]]
    [[ "$output" == *"needs a REPLY"* ]]
}

@test "gate_pr_thread_state: unreachable API after 3 attempts fails closed, never clean" {
    run env GATE_LIB="$GATE" bash -c '
        sleep() { return 0; }
        gh() { return 1; }
        source "$GATE_LIB"
        gate_pr_thread_state o r 5
        echo "status=$GATE_STATUS"
        echo "detail=$GATE_DETAIL"
    '
    [ "$status" -eq 0 ]
    [[ "$output" == *"status=unreadable"* ]]
    [[ "$output" != *"status=clean"* ]]
    [[ "$output" == *"after 3 attempts"* ]]
}

# dotfiles-linux-dev#559 (PR #559 review, comment 4117399074): the OLD code discarded a GraphQL
# HTTP-200-with-`.errors` refusal via `2>/dev/null` plus an unconditional `threads=""`, so a real
# secondary rate limit (measured the same session: "API rate limit already exceeded" with
# rate_limit reporting 4973/5000 remaining) was NEVER classified and NEVER latched -- the gate
# just exhausted all 3 retries into a generic "unreadable after 3 attempts". This asserts the
# fixed gate (a) classifies the captured refusal as github-api-limit, (b) stops on the FIRST
# attempt instead of burning the other two against an already-exhausted budget, and (c) writes
# the shared latch so the next sweep skips the identical call.
@test "gate_pr_thread_state: an HTTP-200 GraphQL .errors rate-limit refusal classifies and latches" {
    local latch
    latch="$(mktemp -u)"
    run env GATE_LIB="$GATE" GH_BUDGET_LATCH_FILE="$latch" bash -c '
        sleep() { return 0; }
        gh() {
            echo "GraphQL: API rate limit exceeded for user ID 12345 (status: 200)" >&2
            return 1
        }
        source "$GATE_LIB"
        gate_pr_thread_state o r 5
        echo "status=$GATE_STATUS"
        echo "detail=$GATE_DETAIL"
    '

    [ "$status" -eq 0 ]
    [[ "$output" == *"status=unreadable"* ]]
    [[ "$output" == *"github-api-limit"* ]]
    [[ "$output" == *"API rate limit exceeded"* ]]
    [[ "$output" != *"after 3 attempts"* ]]
    [ -f "$latch" ]
    rm -f "$latch"
}

# --- dotfiles-linux-dev#490: the exact defect, end to end -----------------------------------------------
#
# Measured 2026-09-23: the gate reported `clean` for every one of 16 open PRs while #440 carried
# an unanswered [P2] ladder finding, POSTED AS A PLAIN PR COMMENT -- zero review threads, so every
# filter above saw nothing to report. This fixture reproduces that exact shape: reviewThreads is
# empty (the "clean" shape by the OLD reading) and the ladder's unanswered finding lives only in
# the comment channel. Run against the pre-fix gate (no `comments` in _gate_query, no
# _gate_comment_findings_filter call) this reports `status=clean` -- the bug. Post-fix it must
# report `status=problems` and name the channel, never silently swallow the finding.
@test "gate_pr_thread_state: #490 regression -- ladder finding only in comments is not clean" {
    local fixture
    fixture="$(mktemp)"
    cat > "$fixture" <<'JSON'
{"data":{"repository":{"pullRequest":{"reviewThreads":{"totalCount":0,"nodes":[]},"comments":{"totalCount":1,"nodes":[{"author":{"login":"ci-bot"},"authorAssociation":"MEMBER","body":"Fallback review — runtime: codex, model: gpt-5 (selected by: probe)\n\n## Findings\n\n- [P2] unhandled error path","createdAt":"2026-09-21T20:12:22Z"}]},"commits":{"nodes":[{"commit":{"statusCheckRollup":{"contexts":{"totalCount":0,"nodes":[]}}}}]}}}}}
JSON

    run env GH_FIXTURE="$fixture" GATE_LIB="$GATE" bash -c '
        gh() {
            case "$*" in
                *"-F owner=o -F repo=r -F number=440") cat "$GH_FIXTURE" ;;
                *) return 1 ;;
            esac
        }
        source "$GATE_LIB"
        gate_pr_thread_state o r 440
        echo "status=$GATE_STATUS"
        echo "detail=$GATE_DETAIL"
    '
    rm -f "$fixture"

    [ "$status" -eq 0 ]
    [[ "$output" == *"status=problems"* ]]
    [[ "$output" == *"unanswered ladder finding (comment channel)"* ]]
}

# --- dotfiles-linux-dev#804: the refusal filter needs the review BODY from GraphQL -------------------
#
# The fixtures above hand the filters a `body` on every review, so they passed while the real
# queries never requested one: in production greptile_refusal saw "" and a credit-limit refusal
# still counted as a review (codex review of #806, head 3e6e400b). Pin the query shape itself.
@test "#804: both review queries request the review body the refusal filter reads" {
    run bash -c "source '$GATE'; _gate_query | grep -A3 'reviews(first:100)' | grep -c 'state body submittedAt commit'"
    [ "$output" = "1" ]
    run bash -c "source '$GATE'; _gate_page_query reviews"
    [[ "$output" == *"state body submittedAt commit { oid }"* ]]
}

# --- dotfiles-linux-dev#505: a fourth state for "nobody has reviewed this at all" ----------------------
#
# Measured 2026-09-25 across the live open-PR board: #513, #514 and #517 carried zero threads and
# zero reviews (CI's own "Review threads answered" check-run: `No submitted review, and no
# verified reviewer completion marker.`) and gate_pr_thread_state reported `clean` for all three --
# indistinguishable from a PR a reviewer actually looked at and found nothing wrong with. `clean`
# must mean "reviewed, nothing to answer", never "nobody has spoken".

@test "_gate_reported_filter: no reviews, no comments -- not reported" {
    run_reported_filter "$(reviewed_fixture '[]' '[]')" "coderabbitai"
    [ "$status" -eq 0 ]
    [ "$output" = "false" ]
}

@test "_gate_reported_filter: a roster bot's submitted review counts as reported" {
    run_reported_filter "$(reviewed_fixture '[{"author":{"login":"coderabbitai","__typename":"Bot"}}]' '[]')" \
        "coderabbitai"
    [ "$status" -eq 0 ]
    [ "$output" = "true" ]
}

@test "_gate_reported_filter: derived from the ROSTER, not review count -- the PR author's own review does not count" {
    # Same shape as a submitted review, but the account is not on the roster -- #505's own warning.
    run_reported_filter "$(reviewed_fixture '[{"author":{"login":"guilhermegor","__typename":"User"}}]' '[]')" \
        "coderabbitai"
    [ "$status" -eq 0 ]
    [ "$output" = "false" ]
}

@test "_gate_reported_filter: a roster bot's completion comment counts as reported" {
    run_reported_filter "$(reviewed_fixture '[]' \
        '[{"author":{"login":"coderabbitai","__typename":"Bot"},"body":"CodeRabbit full review finished"}]')" \
        "coderabbitai"
    [ "$status" -eq 0 ]
    [ "$output" = "true" ]
}

@test "_gate_reported_filter: a verified ladder comment counts as reported even with no findings" {
    # No createdAt on the comment/commit here: reviewed_fixture() defaults both to HEAD_DATE, so
    # the marker satisfies the #555 freshness constraint (>=, equal counts as fresh) without this
    # test having to restate head identity -- it is exercising the author check, not staleness.
    # dotfiles-linux-dev#564: the marker's second line must name the head SHA -- HEAD_OID is the oid
    # reviewed_fixture() puts on the head commit.
    body=$'Fallback review — runtime: codex, model: gpt-5 (selected by: probe)\nReviewed head: '"$HEAD_OID"$'\n\nNo issues found.'
    fixture="$(reviewed_fixture '[]' \
        "$(jq -cn --arg b "$body" '[{author:{login:"guilhermegor"},authorAssociation:"MEMBER",body:$b}]')")"
    run_reported_filter "$fixture" "coderabbitai"
    [ "$status" -eq 0 ]
    [ "$output" = "true" ]
}

# --- dotfiles-linux-dev#555: a stale ladder marker must not grant credit forever ----------------------
#
# Measured on #546, 2026-09-27: marker at 12:43:28Z, head committed 13:28:42Z -- the marker
# predates the head by 45 minutes and reviewed a commit the head has since moved past. The
# completion-comment branch directly above the marker branch already carried this constraint;
# the marker branch did not, so a fallback review of a superseded commit read as `reported=true`
# forever. These two tests are the ones that fail before the fix (both would read `true`).

@test "_gate_reported_filter: a ladder marker PREDATING the head is not a report" {
    body=$'Fallback review — runtime: codex, model: gpt-5 (selected by: probe)\n\nNo issues found.'
    fixture="$(jq -nc --arg body "$body" '
      { data: { repository: { pullRequest: {
          reviews: { totalCount: 0, nodes: [] },
          comments: { totalCount: 1, nodes: [
            { author: { login: "guilhermegor" }, authorAssociation: "OWNER", body: $body,
              createdAt: "2026-09-27T12:43:28Z" }
          ] },
          commits: { nodes: [ { commit: { oid: "4117bcf7",
                                           committedDate: "2026-09-27T13:28:42Z" } } ] } } } } }
    ')"
    run_reported_filter "$fixture" "coderabbitai"
    [ "$status" -eq 0 ]
    [ "$output" = "false" ]
}

# marker_newer_fixture <marker-body>
# A marker NEWER than the head (13:40 vs 13:28:42) whose body the caller controls, so the
# dotfiles-linux-dev#564 tests vary only the "Reviewed head:" line.
marker_newer_fixture() {
    jq -nc --arg body "$1" '
      { data: { repository: { pullRequest: {
          reviews: { totalCount: 0, nodes: [] },
          comments: { totalCount: 1, nodes: [
            { author: { login: "guilhermegor" }, authorAssociation: "OWNER", body: $body,
              createdAt: "2026-09-27T13:40:00Z" }
          ] },
          commits: { nodes: [ { commit: { oid: "4117bcf7",
                                           committedDate: "2026-09-27T13:28:42Z" } } ] } } } } }
    '
}

@test "_gate_reported_filter: a ladder marker NEWER than the head still counts as reported" {
    body=$'Fallback review — runtime: codex, model: gpt-5 (selected by: probe)\nReviewed head: 4117bcf7\n\nNo issues found.'
    run_reported_filter "$(marker_newer_fixture "$body")" "coderabbitai"
    [ "$status" -eq 0 ]
    [ "$output" = "true" ]
}

# --- dotfiles-linux-dev#564: a marker is credited only for the commit it names ------------------------

@test "_gate_reported_filter: a newer marker naming a DIFFERENT head SHA is not a report" {
    body=$'Fallback review — runtime: codex, model: gpt-5 (selected by: probe)\nReviewed head: deadbeef\n\nNo issues found.'
    run_reported_filter "$(marker_newer_fixture "$body")" "coderabbitai"
    [ "$status" -eq 0 ]
    [ "$output" = "false" ]
}

@test "_gate_reported_filter: a newer marker with NO head SHA line fails closed" {
    body=$'Fallback review — runtime: codex, model: gpt-5 (selected by: probe)\n\nNo issues found.'
    run_reported_filter "$(marker_newer_fixture "$body")" "coderabbitai"
    [ "$status" -eq 0 ]
    [ "$output" = "false" ]
}

@test "_gate_reported_filter: __NO_ROSTER__ falls back to any Bot account" {
    run_reported_filter "$(reviewed_fixture '[{"author":{"login":"somebot","__typename":"Bot"}}]' '[]')" \
        "__NO_ROSTER__"
    [ "$status" -eq 0 ]
    [ "$output" = "true" ]
}

@test "gate_pr_thread_state: zero threads, zero reviews, zero comments -- unreviewed, never clean" {
    local fixture
    fixture="$(mktemp)"
    cat > "$fixture" <<'JSON'
{"data":{"repository":{"pullRequest":{"reviewThreads":{"totalCount":0,"nodes":[]},"comments":{"totalCount":0,"nodes":[]},"reviews":{"totalCount":0,"nodes":[]},"commits":{"nodes":[{"commit":{"statusCheckRollup":{"contexts":{"totalCount":0,"nodes":[]}}}}]}}}}}
JSON

    run env GH_FIXTURE="$fixture" GATE_LIB="$GATE" bash -c '
        gh() {
            case "$*" in
                *"-F owner=o -F repo=r -F number=513") cat "$GH_FIXTURE" ;;
                *) return 1 ;;
            esac
        }
        source "$GATE_LIB"
        gate_pr_thread_state o r 513 ".review-bots.yaml"
        echo "status=$GATE_STATUS"
    '
    rm -f "$fixture"

    [ "$status" -eq 0 ]
    [[ "$output" == *"status=unreviewed"* ]]
    [[ "$output" != *"status=clean"* ]]
}

@test "gate_pr_thread_state: zero threads, a roster review submitted -- clean" {
    local fixture
    fixture="$(mktemp)"
    cat > "$fixture" <<'JSON'
{"data":{"repository":{"pullRequest":{"reviewThreads":{"totalCount":0,"nodes":[]},"comments":{"totalCount":0,"nodes":[]},"reviews":{"totalCount":1,"nodes":[{"author":{"login":"coderabbitai","__typename":"Bot"},"state":"COMMENTED","commit":{"oid":"deadbee"}}]},"commits":{"nodes":[{"commit":{"oid":"deadbee","committedDate":"2026-01-01T00:00:00Z","statusCheckRollup":{"contexts":{"totalCount":0,"nodes":[]}}}}]}}}}}
JSON

    run env GH_FIXTURE="$fixture" GATE_LIB="$GATE" bash -c '
        gh() {
            case "$*" in
                *"-F owner=o -F repo=r -F number=378") cat "$GH_FIXTURE" ;;
                *) return 1 ;;
            esac
        }
        source "$GATE_LIB"
        gate_pr_thread_state o r 378 ".review-bots.yaml"
        echo "status=$GATE_STATUS"
    '
    rm -f "$fixture"

    [ "$status" -eq 0 ]
    [[ "$output" == *"status=clean"* ]]
}

# --- dotfiles-linux-dev#511: the comment-channel answer check used author INEQUALITY, which makes a
# ladder finding posted under the operator's own token structurally unanswerable -- the operator is
# also the only account that can reply to it. Measured, PR #511's own comment ids/timestamps:
# ladder finding 5830451560 (guilhermegor, 09:55:56Z), substantive answer 5830636642
# (guilhermegor, 10:09:02Z) -- CI still reported `unanswered ladder finding (comment channel)`
# with both CodeRabbit threads already resolved. The fix: comment IDENTITY (id) plus ordering
# (createdAt), never author identity, decide whether a later comment is a real answer.

@test "comment channel: a substantive later reply from the SAME author clears it (#511)" {
    fixture="$(jq -nc '
      { data: { repository: { pullRequest: { comments: { totalCount: 2, nodes: [
          { id: "IC_1", author: { login: "guilhermegor" }, authorAssociation: "OWNER",
            body: "Fallback review — runtime: codex, model: codex-auto-review (selected by: review-ladder)\n\n## Findings\n\n- [P2] unhandled error path",
            createdAt: "2026-09-25T09:55:56Z" },
          { id: "IC_2", author: { login: "guilhermegor" }, authorAssociation: "OWNER",
            body: "Fixed in 73672c0 (pushed to this branch). Verified independently — the finding holds and is resolved by this commit, re-checked the surrounding call sites for the same pattern.",
            createdAt: "2026-09-25T10:09:02Z" }
        ] } } } } }
    ')"
    run_comment_filter "$fixture"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "comment channel: the ladder comment never counts as its own answer (id equality, not author)" {
    # Same id twice would be nonsensical for a real API response, but this is what makes the
    # discriminator explicit: a comment can never answer itself, identity-first, ordering second.
    fixture="$(jq -nc '
      { data: { repository: { pullRequest: { comments: { totalCount: 1, nodes: [
          { id: "IC_1", author: { login: "guilhermegor" }, authorAssociation: "OWNER",
            body: "Fallback review — runtime: codex, model: codex-auto-review (selected by: review-ladder)\n\n## Findings\n\n- [P2] unhandled error path",
            createdAt: "2026-09-25T09:55:56Z" }
        ] } } } } }
    ')"
    run_comment_filter "$fixture"
    [ "$status" -eq 0 ]
    [[ "$output" == *"unanswered ladder finding (comment channel)"* ]]
}

# --- The three PR #520 findings: a report must be SUBMITTED, about the CURRENT head, and read
# --- from a complete page. Each asserts the fail-closed direction, which is the one that matters:
# --- reporting `clean` for a head nobody reviewed is the defect #505 exists to remove.

@test "_gate_reported_filter: a PENDING roster review is not a report" {
    run_reported_filter \
        "$(reviewed_fixture '[{"author":{"login":"coderabbitai","__typename":"Bot"},"state":"PENDING"}]' '[]')" \
        "coderabbitai"
    [ "$status" -eq 0 ]
    [ "$output" = "false" ]
}

@test "_gate_reported_filter: a roster review of an OLDER commit is not a report" {
    run_reported_filter \
        "$(reviewed_fixture '[{"author":{"login":"coderabbitai","__typename":"Bot"},"state":"COMMENTED","commit":{"oid":"stale123"}}]' '[]')" \
        "coderabbitai"
    [ "$status" -eq 0 ]
    [ "$output" = "false" ]
}

@test "_gate_reported_filter: a completion comment PREDATING the head is not a report" {
    run_reported_filter \
        "$(reviewed_fixture '[]' '[{"author":{"login":"coderabbitai","__typename":"Bot"},"body":"Full review finished","createdAt":"2025-01-01T00:00:00Z"}]')" \
        "coderabbitai"
    [ "$status" -eq 0 ]
    [ "$output" = "false" ]
}

@test "truncated: reviews that do not fit one page report UNREADABLE, never 'no reviewer'" {
    local fixture
    fixture="$(mktemp)"
    cat > "$fixture" <<'JSON'
{"data":{"repository":{"pullRequest":{"reviewThreads":{"totalCount":0,"nodes":[]},"comments":{"totalCount":0,"nodes":[]},"reviews":{"totalCount":250,"nodes":[{"author":{"login":"someone","__typename":"User"},"state":"COMMENTED","commit":{"oid":"x"}}]},"commits":{"nodes":[{"commit":{"oid":"x","committedDate":"2026-01-01T00:00:00Z","statusCheckRollup":{"contexts":{"totalCount":0,"nodes":[]}}}}]}}}}}
JSON

    run env GH_FIXTURE="$fixture" GATE_LIB="$GATE" bash -c '
        gh() {
            case "$*" in
                *"-F owner=o -F repo=r -F number=378") cat "$GH_FIXTURE" ;;
                *) return 1 ;;
            esac
        }
        source "$GATE_LIB"
        gate_pr_thread_state o r 378 ".review-bots.yaml"
        echo "status=$GATE_STATUS"
        echo "detail=$GATE_DETAIL"
    '
    rm -f "$fixture"

    [ "$status" -eq 0 ]
    [[ "$output" == *"status=problems"* ]]
    [[ "$output" == *"250 reviews exist"* ]]
}

@test "comment channel: a LATER ladder review never answers an earlier ladder finding" {
    # Excluding only the finding's own id let the next fallback review clear it: distinct id,
    # later timestamp, easily over the length floor. A review is a report, not an answer.
    local first second
    first=$'Fallback review — runtime: codex, model: gpt-5 (selected by: probe)\n\n## Findings\n\n- [P2] unhandled error path'
    second=$'Fallback review — runtime: qwen, model: qwen3 (selected by: probe)\n\n## Findings\n\nNo issues found in this pass, everything below the threshold was ignored deliberately.'
    run_comment_filter "$(ladder_comment_fixture MEMBER "$first" guilhermegor "$second")"
    [ "$status" -eq 0 ]
    [[ "$output" == *"unanswered ladder finding (comment channel)"* ]]
}

# --- #620: a ladder finding stays red until answered; a newer review at a newer head answers it.

@test "comment channel #620: a later marker at the SAME head does not clear a finding" {
    body=$'Fallback review — runtime: codex, model: gpt-5 (selected by: probe)\nReviewed head: aaa\n\n- [P2] x'
    later=$'Fallback review — runtime: codex, model: gpt-5 (selected by: probe)\nReviewed head: aaa\n\nNo issues found, '"$LONG_BODY"
    run_comment_filter "$(ladder_comment_fixture MEMBER "$body" guilhermegor "$later")"
    [ "$status" -eq 0 ]
    [[ "$output" == *"unanswered ladder finding"* ]]
}

@test "comment channel #620: a later marker at a NEWER head supersedes the finding" {
    body=$'Fallback review — runtime: codex, model: gpt-5 (selected by: probe)\nReviewed head: aaa\n\n- [P2] x'
    later=$'Fallback review — runtime: codex, model: gpt-5 (selected by: probe)\nReviewed head: bbb\n\nNo issues found, '"$LONG_BODY"
    run_comment_filter "$(ladder_comment_fixture MEMBER "$body" guilhermegor "$later")"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "comment channel #620: a later marker with NO head line does not supersede a finding" {
    body=$'Fallback review — runtime: codex, model: gpt-5 (selected by: probe)\nReviewed head: aaa\n\n- [P2] x'
    later=$'Fallback review — runtime: codex, model: gpt-5 (selected by: probe)\n\nNo issues found, '"$LONG_BODY"
    run_comment_filter "$(ladder_comment_fixture MEMBER "$body" guilhermegor "$later")"
    [ "$status" -eq 0 ]
    [[ "$output" == *"unanswered ladder finding"* ]]
}

@test "workflow #620: an unreadable gate fails the out-of-scope skip closed" {
    wf="$BATS_TEST_DIRNAME/../.github/workflows/review_threads.yml"
    run grep -c 'GATE_STATUS" != "unreadable"' "$wf"
    [ "$output" -ge 1 ]
}

@test "workflow #620: the out-of-scope skip is gated on no unanswered finding" {
    wf="$BATS_TEST_DIRNAME/../.github/workflows/review_threads.yml"
    run grep -c 'GATE_STATUS" != "problems"' "$wf"
    [ "$output" -ge 1 ]
}

@test "comment channel #620: a long reply from a ROSTER bot does not answer a finding" {
    body=$'Fallback review — runtime: codex, model: gpt-5 (selected by: probe)\nReviewed head: aaa\n\n- [P2] x'
    run_comment_filter "$(ladder_comment_fixture MEMBER "$body" coderabbitai "$LONG_BODY")" "coderabbitai"
    [ "$status" -eq 0 ]
    [[ "$output" == *"unanswered ladder finding"* ]]
}

@test "comment channel #620: a long reply from outside the roster still answers" {
    body=$'Fallback review — runtime: codex, model: gpt-5 (selected by: probe)\nReviewed head: aaa\n\n- [P2] x'
    run_comment_filter "$(ladder_comment_fixture MEMBER "$body" guilhermegor "$LONG_BODY")" "coderabbitai"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

# dotfiles-linux-dev#709: 140 comments is two pages, not an unreadable PR (measured on blueprintx#319).
# page_stub_json <comments-total> <node-count> <start-cursor> -- one comments page of a PR with
# zero review threads, the shape both the first query and the cursor query answer with.
page_stub_json() {
    jq -nc --argjson total "$1" --argjson n "$2" --arg cur "$3" --arg pfx "${4:-c}" '{data:{repository:{pullRequest:{
      reviewThreads:{totalCount:0,nodes:[]},
      comments:{totalCount:$total,pageInfo:{hasPreviousPage:($total>$n),startCursor:$cur},
        nodes:[range($n) | {id:"\($pfx)\(.)",author:{login:"someone",__typename:"User"},
                            authorAssociation:"NONE",body:"hi",createdAt:"2026-01-01T00:00:00Z"}]},
      reviews:{totalCount:1,nodes:[{author:{login:"coderabbitai",__typename:"Bot"},state:"COMMENTED",commit:{oid:"x"}}]},
      commits:{nodes:[{commit:{oid:"x",committedDate:"2026-01-01T00:00:00Z",statusCheckRollup:{contexts:{totalCount:0,nodes:[]}}}}]}}}}}'
}

@test "paging: 140 comments over two pages with 0 unresolved threads is clean, not UNREADABLE (#709)" {
    local first second
    first="$(page_stub_json 140 100 cur1)"
    second="$(page_stub_json 140 40 "" old)"
    run env FIRST="$first" SECOND="$second" GATE_LIB="$GATE" bash -c '
        gh() {
            case "$*" in
                *"cursor=cur1"*) printf "%s" "$SECOND" ;;
                *"-F number=319") printf "%s" "$FIRST" ;;
                *) return 1 ;;
            esac
        }
        source "$GATE_LIB"
        gate_pr_thread_state o r 319 ".review-bots.yaml"
        echo "status=$GATE_STATUS"
        echo "detail=$GATE_DETAIL"
    '
    [ "$status" -eq 0 ]
    [[ "$output" != *"UNREADABLE"* ]]
    [[ "$output" == *"status=clean"* ]] || [[ "$output" == *"status=unreviewed"* ]]
}

@test "paging: a failed page read keeps the channel UNREADABLE (fail closed, #709)" {
    local first
    first="$(page_stub_json 140 100 cur1)"
    run env FIRST="$first" GATE_LIB="$GATE" bash -c '
        gh() {
            case "$*" in
                *"cursor=cur1"*) return 1 ;;
                *"-F number=319") printf "%s" "$FIRST" ;;
                *) return 1 ;;
            esac
        }
        source "$GATE_LIB"
        gate_pr_thread_state o r 319 ".review-bots.yaml"
        echo "status=$GATE_STATUS"
        echo "detail=$GATE_DETAIL"
    '
    [ "$status" -eq 0 ]
    [[ "$output" == *"status=problems"* ]]
    [[ "$output" == *"140 PR comments exist"* ]]
}

@test "paging: more pages than the bound stays UNREADABLE (#709)" {
    local first
    first="$(page_stub_json 5000 100 cur1)"
    run env FIRST="$first" GATE_LIB="$GATE" bash -c '
        gh() {
            case "$*" in
                *"cursor="*) jq -nc "{data:{repository:{pullRequest:{comments:{totalCount:5000,
                    pageInfo:{startCursor:\"cur1\"},nodes:[range(100)|{id:\"d\(.)\",body:\"x\"}]}}}}}" ;;
                *"-F number=319") printf "%s" "$FIRST" ;;
                *) return 1 ;;
            esac
        }
        source "$GATE_LIB"
        gate_pr_thread_state o r 319 ".review-bots.yaml"
        echo "status=$GATE_STATUS"
        echo "detail=$GATE_DETAIL"
    '
    [[ "$output" == *"5000 PR comments exist"* ]]
}

@test "paging: a GraphQL errors array on a cursor page keeps the channel UNREADABLE (#709)" {
    local first second
    first="$(page_stub_json 140 100 cur1)"
    second="$(page_stub_json 140 40 "" old | jq -c '. + {errors:[{message:"partial"}]}')"
    run env FIRST="$first" SECOND="$second" GATE_LIB="$GATE" bash -c '
        gh() {
            case "$*" in
                *"cursor=cur1"*) printf "%s" "$SECOND" ;;
                *"-F number=319") printf "%s" "$FIRST" ;;
                *) return 1 ;;
            esac
        }
        source "$GATE_LIB"
        gate_pr_thread_state o r 319 ".review-bots.yaml"
        echo "detail=$GATE_DETAIL"
    '
    [[ "$output" == *"140 PR comments exist"* ]]
}

@test "paging: a repeated page (cursor does not advance) never completes the read (#709)" {
    local first repeat
    first="$(page_stub_json 140 100 cur1)"
    repeat="$(page_stub_json 140 40 cur1 dup)"
    run env FIRST="$first" REPEAT="$repeat" GATE_LIB="$GATE" bash -c '
        gh() {
            case "$*" in
                *"cursor=cur1"*) printf "%s" "$REPEAT" ;;
                *"-F number=319") printf "%s" "$FIRST" ;;
                *) return 1 ;;
            esac
        }
        source "$GATE_LIB"
        gate_pr_thread_state o r 319 ".review-bots.yaml"
        echo "detail=$GATE_DETAIL"
    '
    [[ "$output" == *"140 PR comments exist"* ]]
}

# --- dotfiles-linux-dev#819: a ladder REVIEW's findings block until answered ----------------------------
#
# Measured on #815: the ladder posted a COMMENTED review (App identity, #624) with its findings in the
# body and no thread; the thread gate counted zero unresolved threads, went green, and auto-merge
# fired 39s later. Same stubbed-`gh` pattern as the #490 regression above.
ladder_review_gate() {  # <review-body> [reply-body]
    local fixture
    fixture="$(mktemp)"
    jq -nc --arg body "$1" --arg reply "${2:-}" '
      ([ {author:{login:"ladder-app",__typename:"Bot"}, state:"COMMENTED", body:$body,
          submittedAt:"2026-10-24T20:50:04Z", commit:{oid:"abc"}} ]) as $revs
      | ([ if $reply != "" then
            {id:"c1",author:{login:"guilhermegor",__typename:"User"},authorAssociation:"OWNER",
             body:$reply,createdAt:"2026-10-24T21:00:00Z"} else empty end ]) as $cs
      | {data:{repository:{pullRequest:{
          reviewThreads:{totalCount:0,nodes:[]},
          comments:{totalCount:($cs|length),nodes:$cs},
          reviews:{totalCount:1,nodes:$revs},
          commits:{nodes:[{commit:{oid:"abc",committedDate:"2026-10-24T20:00:00Z",
            statusCheckRollup:{contexts:{totalCount:0,nodes:[]}}}}]}}}}}' > "$fixture"
    local roster
    roster="$(mktemp)"
    printf -- '- login: ladder-app[bot]\n' > "$roster"
    run env GH_FIXTURE="$fixture" GATE_LIB="$GATE" ROSTER="$roster" bash -c '
        gh() { case "$*" in *"-F owner=o -F repo=r -F number=815") cat "$GH_FIXTURE" ;; *) return 1 ;; esac; }
        source "$GATE_LIB"
        gate_pr_thread_state o r 815 "$ROSTER"
        echo "status=$GATE_STATUS"
        echo "detail=$GATE_DETAIL"
    '
    rm -f "$fixture" "$roster"
}

LADDER_HEAD=$'Fallback review — runtime: claude, model: m (selected by: probe)\nReviewed head: abc\n\n'

@test "#819: ladder review with findings and no reply keeps the gate red" {
    ladder_review_gate "${LADDER_HEAD}## Findings
- [P2] fix before merge"
    [[ "$output" == *"status=problems"* ]]
    [[ "$output" == *"unanswered ladder review findings (review channel)"* ]]
}

@test "#819: a later substantive non-roster reply turns it green" {
    ladder_review_gate "${LADDER_HEAD}## Findings
- [P2] fix before merge" "$LONG_BODY"
    [[ "$output" == *"status=clean"* ]]
}

@test "#819: a ladder review with no findings does not block" {
    ladder_review_gate "${LADDER_HEAD}Verdict: approve. No issues found."
    [[ "$output" == *"status=clean"* ]]
}

@test "#819: a clean CodeRabbit review ('0 finding(s)') does not block" {
    ladder_review_gate "${LADDER_HEAD}
0 finding(s) across 6 reviewed file(s)."
    [[ "$output" == *"status=clean"* ]]
}

@test "#819: a bullet-entry review still blocks even with a findings count line" {
    ladder_review_gate "${LADDER_HEAD}- **minor** \`a.sh\`: fix this

1 finding(s) across 6 reviewed file(s)."
    [[ "$output" == *"status=problems"* ]]
}

@test "#819: a long ladder report from a non-roster account is not an answer" {
    ladder_review_gate "${LADDER_HEAD}## Findings
- [P2] fix before merge" "${LADDER_HEAD}${LONG_BODY}"
    [[ "$output" == *"status=problems"* ]]
}

@test "comment channel: a clean '0 finding(s)' report is clean (#819)" {
    body=$'Fallback review — runtime: coderabbit, model: default (selected by: probe)\n\n0 finding(s) across 6 reviewed file(s).'
    run_comment_filter "$(ladder_comment_fixture MEMBER "$body")"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "#819: prose findings plus a stray 'no findings in tests' still block" {
    ladder_review_gate "${LADDER_HEAD}The gate drops the error path in parse(); this finding is serious. There are no findings in tests."
    [[ "$output" == *"status=problems"* ]]
}

@test "#819: the exact clean summary line alone stays green" {
    ladder_review_gate "${LADDER_HEAD}
  0 finding(s) across 3 reviewed file(s).
"
    [[ "$output" == *"status=clean"* ]]
}

@test "#819: the clean summary line plus a bullet blocks" {
    ladder_review_gate "${LADDER_HEAD}- **major** \`a.sh\`: broken

0 finding(s) across 3 reviewed file(s)."
    [[ "$output" == *"status=problems"* ]]
}

@test "#819: plain bullets under an Issues heading, with no 'finding' word, block" {
    ladder_review_gate "${LADDER_HEAD}## Issues
- parse() drops the error path"
    [[ "$output" == *"status=problems"* ]]
}

@test "#819: an Issues heading with prose and no bullets blocks" {
    ladder_review_gate "${LADDER_HEAD}## Issues found
The retry loop never terminates."
    [[ "$output" == *"status=problems"* ]]
}

@test "#819: a bare bullet, with no heading and no 'finding' word, blocks" {
    ladder_review_gate "${LADDER_HEAD}- parse() drops the error path"
    [[ "$output" == *"status=problems"* ]]
}

@test "#819: a bare numbered item blocks" {
    ladder_review_gate "${LADDER_HEAD}1. parse() drops the error path"
    [[ "$output" == *"status=problems"* ]]
}

@test "#819: an indented '*' item blocks" {
    ladder_review_gate "${LADDER_HEAD}  * parse() drops the error path"
    [[ "$output" == *"status=problems"* ]]
}

@test "#819: a heading word inside a longer word ('Debugging') does not block" {
    ladder_review_gate "${LADDER_HEAD}## Debugging notes
0 finding(s) across 3 reviewed file(s)."
    [[ "$output" == *"status=clean"* ]]
}

@test "#819: the real clean CodeRabbit shape (header, blank, count line) stays green" {
    ladder_review_gate "${LADDER_HEAD}
0 finding(s) across 3 reviewed file(s)."
    [[ "$output" == *"status=clean"* ]]
}
