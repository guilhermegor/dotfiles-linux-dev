#!/usr/bin/env bats
#
# Unit tests for ai_clients/claude/hooks/open_review_threads_nudge.sh (dotfiles-linux-dev#397)
#
# Strategy:
#   - The hook is a stdin->exit-code filter: it reads a Stop-hook JSON payload and exits 0
#     (allow the stop) or 2 (block it), speaking only through stderr. Run it as a real
#     subprocess — `gh` is stubbed on PATH, `git`/`jq` are the real system binaries.
#   - The stub logs every `pr list` and `api graphql` call it serves, so a test can assert HOW
#     MANY calls were made (the short-circuit and cache tests), not just the final verdict.
#
# Run locally:  bats tests/            (install with: sudo apt-get install -y bats)

setup() {
    HOOK="$(cd "$BATS_TEST_DIRNAME/.." && pwd)/ai_clients/claude/hooks/open_review_threads_nudge.sh"
    REPO="$(mktemp -d)"
    BIN="$REPO/bin"
    FIXTURE_DIR="$REPO/fixtures"
    mkdir -p "$BIN" "$FIXTURE_DIR"
    cd "$REPO" || return 1
    git init -q .
    git config user.email t@t.example
    git config user.name t

    export CLAUDE_CONFIG_DIR="$REPO/claude-home"
    export PRLIST_LOG="$REPO/prlist.log"
    export GRAPHQL_LOG="$REPO/graphql.log"
    export FIXTURE_DIR
    : >"$PRLIST_LOG"
    : >"$GRAPHQL_LOG"

    cat >"$BIN/gh" <<'STUB'
#!/bin/bash
case "$1 $2" in
"pr view")
    shift 2
    number="" json="" jqfilter=""
    while [ $# -gt 0 ]; do
        case "$1" in
        --json) shift; json="$1" ;;
        --jq | -q) shift; jqfilter="$1" ;;
        --repo | -R) shift ;;
        -*) ;;
        *) number="$1" ;;
        esac
        shift
    done
    # Keyed on the --json/--jq PROJECTION, never the number/URL (dotfiles-linux-dev#409's lesson): the
    # live re-check added for #423 asks `--json state --jq .state` for an explicit PR number,
    # which is a different call shape than the fast path's `--json number,state -q '...'` with no
    # number argument at all.
    if [ "$json" = "headRefOid" ]; then
        # The PR head a parked-owner thread entry is anchored to (#1139). PR_HEAD_MOVES_TO: a push
        # lands after the first head read, so every later read answers the new head.
        if [ -n "${PR_HEAD_MOVES_TO:-}" ] && [ -e "$FIXTURE_DIR/.head_read" ]; then
            printf '%s\n' "$PR_HEAD_MOVES_TO"
        else
            : >"$FIXTURE_DIR/.head_read"
            printf '%s\n' "${PR_HEAD_OID:-}"
        fi
    elif [ "$json" = "state" ] && [ "$jqfilter" = ".state" ]; then
        var="PR_STATE_${number}"
        printf '%s\n' "${!var:-OPEN}"
    else
        # PR_VIEW_ONLY_IN=<dir name>: the branch has a PR only in that checkout, so a test can tell
        # which repo the hook actually ran in (dotfiles-linux-dev#1125).
        if [ -z "${PR_VIEW_ONLY_IN:-}" ] || [ "$PR_VIEW_ONLY_IN" = "$(basename "$PWD")" ]; then
            [ -n "${PR_VIEW_NUMBER:-}" ] && echo "$PR_VIEW_NUMBER"
        fi
    fi
    ;;
"repo view")
    echo "o/r"
    ;;
"pr list")
    echo call >>"$PRLIST_LOG"
    [ "${PR_LIST_FAIL:-0}" = 1 ] && exit 1
    printf '%s\n' "$PR_LIST"
    ;;
"issue view")
    shift 2
    number=""
    while [ $# -gt 0 ]; do
        case "$1" in
        --json) shift ;;
        --jq | -q) shift ;;
        --repo | -R) shift ;;
        -*) ;;
        *) number="$1" ;;
        esac
        shift
    done
    var="ISSUE_BODY_${number}"
    printf '%s\n' "${!var:-}"
    ;;
"api graphql")
    shift 2
    num="" query=""
    while [ $# -gt 0 ]; do
        case "$1" in
        -F)
            shift
            case "$1" in number=*) num="${1#number=}" ;; esac
            shift
            ;;
        -f)
            shift
            case "$1" in query=*) query="${1#query=}" ;; esac
            shift
            ;;
        *)
            shift
            ;;
        esac
    done
    echo "$num" >>"$GRAPHQL_LOG"
    # THREAD_IDS_FAIL=1: only the parked-owner thread-id read (#1139) fails.
    if [ "${THREAD_IDS_FAIL:-0}" = 1 ] && printf '%s' "$query" | grep -q ParkedThreadIds; then
        exit 1
    fi
    # dotfiles-linux-dev#491's fix issues a SECOND graphql query (adds `isRequired`) to split a
    # genuinely-running CheckRun from an unbounded-PENDING StatusContext, distinct from the
    # gate's own reviewThreads/running query -- route each to its own fixture file.
    if printf '%s' "$query" | grep -q isRequired; then
        cat "$FIXTURE_DIR/$num.checks.json" 2>/dev/null || echo '{}'
    else
        cat "$FIXTURE_DIR/$num.json" 2>/dev/null || echo '{}'
    fi
    ;;
esac
STUB
    chmod +x "$BIN/gh"
    export PATH="$BIN:$PATH"
    export -f payload
}

teardown() {
    rm -rf "$REPO"
}

# payload STOP_HOOK_ACTIVE SESSION_ID TRANSCRIPT_PATH
payload() {
    jq -nc --argjson active "${1:-false}" --arg sid "${2:-}" --arg tp "${3:-}" \
        '{stop_hook_active: $active, session_id: $sid, transcript_path: $tp}'
}

# write_transcript PATH ISSUE_NAME [RESULT_TEXT]
# Writes a one-line JSONL transcript with a single dispatched Agent tool_use whose `name`
# declares ISSUE_NAME (e.g. "issue-600-fix-thing"). With no third argument the dispatch has NO
# tool_result yet -- "live" per inflight_dispatch_issues()'s own convention (dotfiles-linux-dev#516).
# A third argument is written as the tool_result content instead (used to simulate a completed
# or failed background dispatch, which must NOT count as delegated work in flight).
write_transcript() {
    local path="$1" name="$2" result="${3:-}"
    {
        jq -nc --arg name "$name" \
            '{message: {content: [{type: "tool_use", name: "Agent", id: "toolu_1",
                                    input: {name: $name}}]}}'
        if [ -n "$result" ]; then
            jq -nc --arg r "$result" \
                '{message: {content: [{type: "tool_result", tool_use_id: "toolu_1",
                                        content: $r}]}}'
        fi
    } >"$path"
}

# append_notification PATH ID STATUS
# Appends a <task-notification> record naming ID's completed/failed status -- the shape
# _task_notification_status-style scans (`.. | strings`) find regardless of which JSON field
# carries it, so a plain top-level `content` key is enough for a test fixture.
append_notification() {
    local path="$1" id="$2" status_val="$3"
    jq -nc --arg t "<task-notification><tool-use-id>${id}</tool-use-id><status>${status_val}</status></task-notification>" \
        '{content: $t}' >>"$path"
}

# replied_unresolved_fixture NUM PATH
# A thread with a substantive HUMAN reply to a Bot finding, still unresolved -- the gate's own
# "replied — still needs RESOLVING" shape (no roster file, so __NO_ROSTER__ treats any non-Bot
# author as the reply that counts).
replied_unresolved_fixture() {
    local body
    body="$(printf 'y%.0s' {1..150})"
    jq -nc --arg path "$2" --arg body "$body" '{data: {repository: {pullRequest: {
        reviewThreads: {
            totalCount: 1,
            nodes: [{isResolved: false, path: $path, comments: {
                totalCount: 2,
                nodes: [
                    {author: {login: "coderabbitai", __typename: "Bot"}, body: $body},
                    {author: {login: "guilhermegor", __typename: "User"}, body: $body}
                ]
            }}]
        },
        comments: {totalCount: 0, nodes: []}
    }}}}' >"$FIXTURE_DIR/$1.json"
}

# dotfiles-linux-dev#490: gate_pr_thread_state retries until the body carries a non-null `comments` key
# (the COMMENT-channel read #490 added), fail-closed on an incomplete page -- every gate-query
# fixture below must include `comments`, even empty, or the gate exhausts its retries and reports
# GATE_STATUS=unreadable instead of clean/problems/running.
clean_fixture() {
    jq -nc '{data: {repository: {pullRequest: {
        reviewThreads: {totalCount: 0, nodes: []},
        comments: {totalCount: 0, nodes: []}
    }}}}' >"$FIXTURE_DIR/$1.json"
}

# A single bot-only thread — no roster file in the test repo, so the __NO_ROSTER__ fallback
# treats any Bot author as a reviewer whose own comment never counts as an answer -> "problems".
problem_fixture() {
    local body
    body="$(printf 'x%.0s' {1..150})"
    jq -nc --arg body "$body" '{data: {repository: {pullRequest: {
        reviewThreads: {
            totalCount: 1,
            nodes: [{id: "PRRT_x", isResolved: false, path: "a.sh", comments: {
                totalCount: 1,
                nodes: [{author: {login: "coderabbitai", __typename: "Bot"}, body: $body}]
            }}]
        },
        comments: {totalCount: 0, nodes: []}
    }}}}' >"$FIXTURE_DIR/$1.json"
}

# running_fixture NUM STATE
# Gate-side fixture: zero threads, one StatusContext from a roster-listed creator, so
# gate_pr_thread_state reports GATE_STATUS=running -- the undifferentiated verdict dotfiles-linux-dev#491
# is about. The caller must also write a `.review-bots.yaml` roster naming "coderabbitai[bot]",
# since the gate's running filter only counts a StatusContext whose creator is on the roster.
running_fixture() {
    jq -nc --arg state "$2" '{data: {repository: {pullRequest: {
        reviewThreads: {totalCount: 0, nodes: []},
        comments: {totalCount: 0, nodes: []},
        commits: {nodes: [{commit: {statusCheckRollup: {contexts: {totalCount: 1, nodes: [
            {__typename: "StatusContext", context: "CodeRabbit", state: $state,
             creator: {login: "coderabbitai"}}
        ]}}}}]}
    }}}}' >"$FIXTURE_DIR/$1.json"
}

roster_fixture() {
    cat >.review-bots.yaml <<'YAML'
reviewers:
  - login: coderabbitai[bot]
YAML
}

# checks_fixture NUM SHAPE
# The SECOND query's fixture (dotfiles-linux-dev#491's own `isRequired`-bearing read). Every node
# carries the same roster-scoping fields the gate itself uses (`creator.login` /
# `checkSuite.app.slug` = "coderabbitai", matching `roster_fixture`'s "coderabbitai[bot]") and
# `totalCount` equal to the single returned node -- CodeRabbit review on PR #498 flagged both the
# missing roster scope and the missing truncation guard; `truncated-page` exercises that guard.
checks_fixture() {
    local shape="$2"
    case "$shape" in
    required-pending)
        jq -nc '{data:{repository:{pullRequest:{commits:{nodes:[{commit:{statusCheckRollup:
            {contexts:{totalCount:1,nodes:[{__typename:"StatusContext",context:"CodeRabbit",
                                state:"PENDING",isRequired:true,
                                creator:{login:"coderabbitai"}}]}}}}]}}}}}' ;;
    not-required-pending)
        jq -nc '{data:{repository:{pullRequest:{commits:{nodes:[{commit:{statusCheckRollup:
            {contexts:{totalCount:1,nodes:[{__typename:"StatusContext",context:"CodeRabbit",
                                state:"PENDING",isRequired:false,
                                creator:{login:"coderabbitai"}}]}}}}]}}}}}' ;;
    not-required-pending-unlisted)
        jq -nc '{data:{repository:{pullRequest:{commits:{nodes:[{commit:{statusCheckRollup:
            {contexts:{totalCount:1,nodes:[{__typename:"StatusContext",context:"unrelated-ci",
                                state:"PENDING",isRequired:false,
                                creator:{login:"some-other-bot"}}]}}}}]}}}}}' ;;
    checkrun-running)
        jq -nc '{data:{repository:{pullRequest:{commits:{nodes:[{commit:{statusCheckRollup:
            {contexts:{totalCount:1,nodes:[{__typename:"CheckRun",name:"build",
                                status:"IN_PROGRESS",isRequired:true,
                                checkSuite:{app:{slug:"coderabbitai"}}}]}}}}]}}}}}' ;;
    checkrun-running-unlisted)
        # Two contexts: an unrelated github-actions job still running (must be ignored -- it is
        # not a roster reviewer) alongside the real, non-required CodeRabbit status (must still
        # drive the downgrade). Proves the unrelated CheckRun cannot override the right answer.
        jq -nc '{data:{repository:{pullRequest:{commits:{nodes:[{commit:{statusCheckRollup:
            {contexts:{totalCount:2,nodes:[
                {__typename:"CheckRun",name:"lint",status:"IN_PROGRESS",isRequired:false,
                 checkSuite:{app:{slug:"github-actions"}}},
                {__typename:"StatusContext",context:"CodeRabbit",state:"PENDING",
                 isRequired:false,creator:{login:"coderabbitai"}}
            ]}}}}]}}}}}' ;;
    truncated-page)
        jq -nc '{data:{repository:{pullRequest:{commits:{nodes:[{commit:{statusCheckRollup:
            {contexts:{totalCount:2,nodes:[{__typename:"StatusContext",context:"CodeRabbit",
                                state:"PENDING",isRequired:false,
                                creator:{login:"coderabbitai"}}]}}}}]}}}}}' ;;
    esac >"$FIXTURE_DIR/$1.checks.json"
}

# --- dotfiles-linux-dev#491: split a running CheckRun from an unbounded-PENDING StatusContext ----------

@test "a genuinely in-progress CheckRun still blocks, with the running message" {
    roster_fixture
    export PR_VIEW_NUMBER=55
    running_fixture 55 PENDING
    checks_fixture 55 checkrun-running
    run bash -c "payload | '$HOOK'"
    [ "$status" -eq 2 ]
    [[ "$output" == *"still running"* ]]
    [[ "$output" == *"build"* ]]
}

@test "a non-required PENDING commit status does not block and says why" {
    roster_fixture
    export PR_VIEW_NUMBER=56
    running_fixture 56 PENDING
    checks_fixture 56 not-required-pending
    run bash -c "payload | '$HOOK'"
    [ "$status" -eq 0 ]
    [[ "$output" == *"pending (no completion expected)"* ]]
    [[ "$output" == *"CodeRabbit"* ]]
    [[ "$output" != *"still running"* ]]
}

@test "a required PENDING commit status still blocks" {
    roster_fixture
    export PR_VIEW_NUMBER=58
    running_fixture 58 PENDING
    checks_fixture 58 required-pending
    run bash -c "payload | '$HOOK'"
    [ "$status" -eq 2 ]
    [[ "$output" == *"still running"* ]]
    [[ "$output" == *"CodeRabbit"* ]]
}

@test "an unrelated non-roster CheckRun does not override the gate's downgrade to pending" {
    # PR #498 review (CodeRabbit): _classify_checks used to count ANY non-completed CheckRun,
    # so an unrelated CI job (github-actions, not a roster reviewer) still running would wrongly
    # override the gate's own "this is just a non-required CodeRabbit status" downgrade and keep
    # blocking on a check that has nothing to do with review completeness.
    roster_fixture
    export PR_VIEW_NUMBER=62
    running_fixture 62 PENDING
    checks_fixture 62 checkrun-running-unlisted
    run bash -c "payload | '$HOOK'"
    [ "$status" -eq 0 ]
    [[ "$output" == *"pending (no completion expected)"* ]]
}

@test "an unrelated non-roster StatusContext is not treated as the pending one either" {
    roster_fixture
    export PR_VIEW_NUMBER=63
    running_fixture 63 PENDING
    checks_fixture 63 not-required-pending-unlisted
    run bash -c "payload | '$HOOK'"
    # Neither RUNNING_DETAIL nor PENDING_DETAIL matches (the only context on the page is not a
    # roster reviewer) -> _reclassify_running leaves the gate's original "still running" verdict.
    [ "$status" -eq 2 ]
    [[ "$output" == *"still running"* ]]
}

@test "a truncated context page keeps the gate's original running verdict, never downgrades" {
    # PR #498 review (CodeRabbit): totalCount > returned nodes means a real running check could
    # be sitting on a page this query never saw -- downgrading to pending_indefinite on an
    # incomplete read would silently drop a genuine wait.
    roster_fixture
    export PR_VIEW_NUMBER=64
    running_fixture 64 PENDING
    checks_fixture 64 truncated-page
    run bash -c "payload | '$HOOK'"
    [ "$status" -eq 2 ]
    [[ "$output" == *"still running"* ]]
}

@test "a failed re-classify query keeps the original still-running verdict (fail-safe)" {
    roster_fixture
    export PR_VIEW_NUMBER=57
    running_fixture 57 PENDING
    # No $FIXTURE_DIR/57.checks.json -> stub returns '{}' -> both RUNNING_DETAIL and
    # PENDING_DETAIL come back empty -> _reclassify_running leaves the gate's verdict alone.
    run bash -c "payload | '$HOOK'"
    [ "$status" -eq 2 ]
    [[ "$output" == *"still running"* ]]
}

@test "repo-wide scan: a non-required pending PR is skipped, a real problem further down still blocks" {
    unset PR_VIEW_NUMBER
    roster_fixture
    export PR_LIST=$'60\n61'
    running_fixture 60 PENDING
    checks_fixture 60 not-required-pending
    problem_fixture 61
    run bash -c "payload | '$HOOK'"
    [ "$status" -eq 2 ]
    [[ "$output" == *"PR #61"* ]]
}

# --- fast path: unchanged branch-scoped behaviour ------------------------------------------------

@test "fast path: a clean current-branch PR exits 0" {
    export PR_VIEW_NUMBER=42
    clean_fixture 42
    run bash -c "payload | '$HOOK'"
    [ "$status" -eq 0 ]
}

@test "fast path: a current-branch PR with problems blocks, referencing that PR only" {
    export PR_VIEW_NUMBER=42
    problem_fixture 42
    run bash -c "payload | '$HOOK'"
    [ "$status" -eq 2 ]
    [[ "$output" == *"PR #42"* ]]
    [[ "$output" != *"repo-wide"* ]]
}

# --- #1139: findings parked behind an owner-only step are reported once, not re-blocked --------

# park_thread TARGET ANCHOR REASON
park_thread() {
    (cd "$REPO" && source "$HOOK_LIB" && park_owner thread "$1" "$2" "$3" /tmp/b.patch)
}

# two_problem_fixture NUM -- two unanswered bot-only threads on different paths.
two_problem_fixture() {
    local body
    body="$(printf 'x%.0s' {1..150})"
    jq -nc --arg body "$body" '{data: {repository: {pullRequest: {
        reviewThreads: {totalCount: 2, nodes: [["a.sh", "PRRT_x"], ["b.sh", "PRRT_y"]] | map({id: .[1], isResolved: false, path: .[0], comments: {
            totalCount: 1,
            nodes: [{author: {login: "coderabbitai", __typename: "Bot"}, body: $body}]
        }})},
        comments: {totalCount: 0, nodes: []}
    }}}}' >"$FIXTURE_DIR/$1.json"
}

parked_setup() {
    HOOK_LIB="$(cd "$BATS_TEST_DIRNAME/.." && pwd)/ai_clients/claude/hooks/lib/dispatch_claims.sh"
    export TMPDIR="$REPO/tmp"
    mkdir -p "$TMPDIR"
    export PR_VIEW_NUMBER=42 PR_HEAD_OID=aaa1111
}

@test "parked: with NO parked entry the same finding still blocks (should-fail witness, #1139)" {
    parked_setup
    problem_fixture 42
    run bash -c "payload false s1 | '$HOOK'"
    [ "$status" -eq 2 ]
}

@test "parked: a live entry at the PR head reports once per session, then stays quiet (#1139)" {
    parked_setup
    problem_fixture 42
    park_thread "42#PRRT_x" aaa1111 "fix staged behind GATE_CHANGE_OK"
    run bash -c "payload false s1 | '$HOOK'"
    [ "$status" -eq 1 ]
    [[ "$output" == *"fix staged behind GATE_CHANGE_OK"* ]]
    [[ "$output" == *"PR #42"* ]]
    run bash -c "payload false s1 | '$HOOK'"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "parked: the entry expires when the PR head moves (#1139)" {
    parked_setup
    problem_fixture 42
    park_thread "42#PRRT_x" aaa1111 "why"
    export PR_HEAD_OID=bbb222
    run bash -c "payload false s1 | '$HOOK'"
    [ "$status" -eq 2 ]
}

@test "parked: a push between the head read and the thread-id read keeps it blocking (#1140)" {
    parked_setup
    problem_fixture 42
    park_thread "42#PRRT_x" aaa1111 "why"
    export PR_HEAD_MOVES_TO=bbb222
    run bash -c "payload false s1 | '$HOOK'"
    [ "$status" -eq 2 ]
}

@test "parked: a finding with no parked entry beside a parked one still blocks (#1139)" {
    parked_setup
    two_problem_fixture 42
    park_thread "42#PRRT_x" aaa1111 "why"
    run bash -c "payload false s1 | '$HOOK'"
    [ "$status" -eq 2 ]
}

@test "parked: one entry per finding parks them all (#1139)" {
    parked_setup
    two_problem_fixture 42
    park_thread "42#PRRT_x" aaa1111 "why"
    park_thread "42#PRRT_y" aaa1111 "why"
    run bash -c "payload false s1 | '$HOOK'"
    [ "$status" -eq 1 ]
}

@test "parked: T1 parked then gone, plus an unparked T2 on the same head, blocks (#1139)" {
    parked_setup
    local body
    body="$(printf 'x%.0s' {1..150})"
    # T1 resolved and answered by a human (no longer a finding); T2 is new and unparked.
    jq -nc --arg body "$body" '{data: {repository: {pullRequest: {
        reviewThreads: {totalCount: 2, nodes: [
            {id: "PRRT_x", isResolved: true, path: "a.sh", comments: {totalCount: 2, nodes: [
                {author: {login: "coderabbitai", __typename: "Bot"}, body: $body},
                {author: {login: "guilhermegor", __typename: "User"}, body: $body}]}},
            {id: "PRRT_new", isResolved: false, path: "b.sh", comments: {totalCount: 1, nodes: [
                {author: {login: "coderabbitai", __typename: "Bot"}, body: $body}]}}]},
        comments: {totalCount: 0, nodes: []}
    }}}}' >"$FIXTURE_DIR/42.json"
    park_thread "42#PRRT_x" aaa1111 "why"
    run bash -c "payload false s1 | '$HOOK'"
    [ "$status" -eq 2 ]
    [[ "$output" == *"b.sh"* ]]
}

@test "parked: unreadable thread ids keep the verdict blocking (#1139)" {
    parked_setup
    problem_fixture 42
    park_thread "42#PRRT_x" aaa1111 "why"
    export THREAD_IDS_FAIL=1
    run bash -c "payload false s1 | '$HOOK'"
    [ "$status" -eq 2 ]
}

@test "parked: repo-wide, a parked PR never hides a real finding on a later PR (#1139)" {
    parked_setup
    export PR_VIEW_NUMBER="" PR_LIST=$'42\n43'
    problem_fixture 42
    problem_fixture 43
    park_thread "42#PRRT_x" aaa1111 "why"
    run bash -c "payload false s1 | '$HOOK'"
    [ "$status" -eq 2 ]
    [[ "$output" == *"PR #43"* ]]
}

@test "parked: repo-wide, with only a parked PR open it is reported once (#1139)" {
    parked_setup
    export PR_VIEW_NUMBER="" PR_LIST=$'42'
    problem_fixture 42
    park_thread "42#PRRT_x" aaa1111 "why"
    run bash -c "payload false s1 | '$HOOK'"
    [ "$status" -eq 1 ]
    [[ "$output" == *"PR #42"* ]]
    run bash -c "payload false s1 | '$HOOK'"
    [ "$status" -eq 0 ]
}

@test "parked: repo-wide, two parked PRs are both reported, not only the first (#1139 review)" {
    parked_setup
    export PR_VIEW_NUMBER="" PR_LIST=$'42\n43'
    problem_fixture 42
    problem_fixture 43
    park_thread "42#PRRT_x" aaa1111 "why"
    park_thread "43#PRRT_x" aaa1111 "why"
    run bash -c "payload false s1 | '$HOOK'"
    [ "$status" -eq 1 ]
    [[ "$output" == *"43#PRRT_x"* ]]
}

@test "parked: a cached blocking PR that turns parked rescans and still finds a later PR (#1139 review)" {
    parked_setup
    export PR_VIEW_NUMBER="" PR_LIST=$'42\n43'
    problem_fixture 42
    problem_fixture 43
    run bash -c "payload false s1 | '$HOOK'"
    [ "$status" -eq 2 ]
    [[ "$output" == *"PR #42"* ]]
    park_thread "42#PRRT_x" aaa1111 "why"
    run bash -c "payload false s1 | '$HOOK'"
    [ "$status" -eq 2 ]
    [[ "$output" == *"PR #43"* ]]
}

@test "parked: an unreadable parked-owner.tsv fails closed (#1139)" {
    parked_setup
    problem_fixture 42
    mkdir "$REPO/.git/parked-owner.tsv"
    run bash -c "payload false s1 | '$HOOK'"
    [ "$status" -eq 2 ]
}

@test "parked: an unreadable PR head fails closed (#1139)" {
    parked_setup
    problem_fixture 42
    park_thread "42#PRRT_x" aaa1111 "why"
    export PR_HEAD_OID=""
    run bash -c "payload false s1 | '$HOOK'"
    [ "$status" -eq 2 ]
}

@test "parked: repo-wide header says N PRs when the detail spans several (#1141)" {
    parked_setup
    export PR_VIEW_NUMBER="" PR_LIST=$'42\n43'
    problem_fixture 42
    problem_fixture 43
    park_thread "42#PRRT_x" aaa1111 "why"
    park_thread "43#PRRT_x" aaa1111 "why"
    run bash -c "payload false s1 | '$HOOK'"
    [ "$status" -eq 1 ]
    [[ "$output" == *"2 PRs"* ]]
}

# --- dotfiles-linux-dev#516: delegated to a live, same-session agent covering the thread's path --------

@test "delegated: a replied-but-unresolved thread covered by a live same-session agent does not block" {
    export PR_VIEW_NUMBER=70
    replied_unresolved_fixture 70 "a/b.sh"
    export ISSUE_BODY_600=$'```surface\na/b.sh\n```'
    TRANSCRIPT="$REPO/transcript.jsonl"
    write_transcript "$TRANSCRIPT" "issue-600-fix-budget"
    run bash -c "payload false '' '$TRANSCRIPT' | '$HOOK'"
    [ "$status" -eq 0 ]
    [[ "$output" == *"delegated"* ]]
    [[ "$output" == *"issue-600"* ]]
}

@test "delegated: an agent whose declared surface does NOT cover the path still blocks" {
    export PR_VIEW_NUMBER=71
    replied_unresolved_fixture 71 "a/b.sh"
    export ISSUE_BODY_601=$'```surface\nother/file.sh\n```'
    TRANSCRIPT="$REPO/transcript.jsonl"
    write_transcript "$TRANSCRIPT" "issue-601-unrelated"
    run bash -c "payload false '' '$TRANSCRIPT' | '$HOOK'"
    [ "$status" -eq 2 ]
    [[ "$output" == *"a/b.sh: replied — still needs RESOLVING"* ]]
    [[ "$output" != *"delegated"* ]]
}

@test "delegated: a COMPLETED dispatch is not in flight and still blocks" {
    export PR_VIEW_NUMBER=72
    replied_unresolved_fixture 72 "a/b.sh"
    export ISSUE_BODY_602=$'```surface\na/b.sh\n```'
    TRANSCRIPT="$REPO/transcript.jsonl"
    write_transcript "$TRANSCRIPT" "issue-602-fix-budget" "Async agent launched successfully"
    append_notification "$TRANSCRIPT" "toolu_1" "completed"
    run bash -c "payload false '' '$TRANSCRIPT' | '$HOOK'"
    [ "$status" -eq 2 ]
    [[ "$output" == *"a/b.sh: replied — still needs RESOLVING"* ]]
    [[ "$output" != *"delegated"* ]]
}

@test "delegated: partial coverage still blocks on the uncovered thread, annotates the covered one" {
    export PR_VIEW_NUMBER=73
    jq -nc --arg body "$(printf 'y%.0s' {1..150})" '{data: {repository: {pullRequest: {
        reviewThreads: {totalCount: 2, nodes: [
            {isResolved: false, path: "a/b.sh", comments: {totalCount: 2, nodes: [
                {author: {login: "coderabbitai", __typename: "Bot"}, body: $body},
                {author: {login: "guilhermegor", __typename: "User"}, body: $body}
            ]}},
            {isResolved: false, path: "c/d.sh", comments: {totalCount: 2, nodes: [
                {author: {login: "coderabbitai", __typename: "Bot"}, body: $body},
                {author: {login: "guilhermegor", __typename: "User"}, body: $body}
            ]}}
        ]},
        comments: {totalCount: 0, nodes: []}
    }}}}' >"$FIXTURE_DIR/73.json"
    export ISSUE_BODY_604=$'```surface\na/b.sh\n```'
    TRANSCRIPT="$REPO/transcript.jsonl"
    write_transcript "$TRANSCRIPT" "issue-604-fix-one"
    run bash -c "payload false '' '$TRANSCRIPT' | '$HOOK'"
    [ "$status" -eq 2 ]
    [[ "$output" == *"c/d.sh: replied — still needs RESOLVING"* ]]
    [[ "$output" == *"a/b.sh: delegated to issue-604"* ]]
}

@test "delegated: a thread with no reply yet is never delegated, even with a covering live agent" {
    export PR_VIEW_NUMBER=74
    problem_fixture 74
    export ISSUE_BODY_605=$'```surface\na.sh\n```'
    TRANSCRIPT="$REPO/transcript.jsonl"
    write_transcript "$TRANSCRIPT" "issue-605-fix-a"
    run bash -c "payload false '' '$TRANSCRIPT' | '$HOOK'"
    [ "$status" -eq 2 ]
    [[ "$output" == *"needs a REPLY"* ]]
    [[ "$output" != *"delegated"* ]]
}

@test "delegated: a CRLF, whitespace-padded surface entry still matches (PR #574 review)" {
    export PR_VIEW_NUMBER=75
    replied_unresolved_fixture 75 "a/b.sh"
    export ISSUE_BODY_606=$'```surface\r\n  a/b.sh  \r\n```'
    TRANSCRIPT="$REPO/transcript.jsonl"
    write_transcript "$TRANSCRIPT" "issue-606-fix-crlf"
    run bash -c "payload false '' '$TRANSCRIPT' | '$HOOK'"
    [ "$status" -eq 0 ]
    [[ "$output" == *"delegated"* ]]
}

# --- stop_hook_active is honoured, and short-circuits before any gh call -------------------------

@test "stop_hook_active exits 0 without ever calling gh" {
    export PR_VIEW_NUMBER=42
    problem_fixture 42
    run bash -c "payload true | '$HOOK'"
    [ "$status" -eq 0 ]
    [ ! -s "$PRLIST_LOG" ]
    [ ! -s "$GRAPHQL_LOG" ]
}

# --- the regression: no PR for this branch/HEAD is exactly the silent case #397 reports ----------

@test "no PR for the current branch: a problem PR elsewhere in the repo now blocks the stop" {
    # PR_VIEW_NUMBER unset == detached HEAD / branch with no PR, exactly the orchestrator-session
    # shape #397 describes. The OLD branch-scoped code exits 0 here without ever looking further
    # -- this is the case that must now fall back to a repo-wide scan instead.
    export PR_LIST=$'10\n20'
    clean_fixture 10
    problem_fixture 20
    run bash -c "payload | '$HOOK'"
    [ "$status" -eq 2 ]
    [[ "$output" == *"repo-wide scan"* ]]
    [[ "$output" == *"PR #20"* ]]
}

@test "no PR for the current branch, every open PR clean: exits 0" {
    export PR_LIST=$'10\n20'
    clean_fixture 10
    clean_fixture 20
    run bash -c "payload | '$HOOK'"
    [ "$status" -eq 0 ]
}

@test "no PR for the current branch, no open PRs at all: exits 0" {
    export PR_LIST=""
    run bash -c "payload | '$HOOK'"
    [ "$status" -eq 0 ]
}

@test "a gh pr list failure fails open" {
    export PR_LIST=""
    export PR_LIST_FAIL=1
    run bash -c "payload | '$HOOK'"
    [ "$status" -eq 0 ]
}

# --- bound the cost: short-circuit and cache ------------------------------------------------------

@test "the repo-wide scan stops at the first non-clean PR, never querying the rest" {
    export PR_LIST=$'10\n20\n30'
    problem_fixture 10
    clean_fixture 20
    clean_fixture 30
    run bash -c "payload | '$HOOK'"
    [ "$status" -eq 2 ]
    [[ "$output" == *"PR #10"* ]]
    run grep -qx 10 "$GRAPHQL_LOG"
    [ "$status" -eq 0 ]
    run grep -qx 20 "$GRAPHQL_LOG"
    [ "$status" -ne 0 ]
    run grep -qx 30 "$GRAPHQL_LOG"
    [ "$status" -ne 0 ]
}

@test "a repeat scan within the cache TTL reuses the cached verdict, no second pr-list call" {
    export PR_LIST=$'10\n20'
    export OPEN_THREADS_NUDGE_CACHE_TTL=600
    clean_fixture 10
    problem_fixture 20
    run bash -c "payload false sess-1 | '$HOOK'"
    [ "$status" -eq 2 ]
    [ "$(wc -l <"$PRLIST_LOG")" -eq 1 ]

    run bash -c "payload false sess-1 | '$HOOK'"
    [ "$status" -eq 2 ]
    [[ "$output" == *"PR #20"* ]]
    [ "$(wc -l <"$PRLIST_LOG")" -eq 1 ]
}

@test "repo-wide scan: a delegated verdict is never cached, even inside the TTL (PR #574 review)" {
    # CodeRabbit's finding on PR #574: a delegated PR is excused only while its agent stays
    # live, and the cache-hit path only re-verifies PR openness -- never re-derives liveness. If
    # the scan cached "clean" here, a second call inside the TTL would reuse it without a second
    # `gh pr list`/gate call. Asserting a SECOND pr-list call on the second invocation is exactly
    # the fix: delegation is re-derived fresh every time, never replayed from a stale cache.
    export PR_LIST=$'30'
    export OPEN_THREADS_NUDGE_CACHE_TTL=600
    replied_unresolved_fixture 30 "x/y.sh"
    export ISSUE_BODY_610=$'```surface\nx/y.sh\n```'
    TRANSCRIPT="$REPO/transcript.jsonl"
    write_transcript "$TRANSCRIPT" "issue-610-fix-xy"

    run bash -c "payload false sess-delegated '$TRANSCRIPT' | '$HOOK'"
    [ "$status" -eq 0 ]
    [ "$(wc -l <"$PRLIST_LOG")" -eq 1 ]

    run bash -c "payload false sess-delegated '$TRANSCRIPT' | '$HOOK'"
    [ "$status" -eq 0 ]
    [ "$(wc -l <"$PRLIST_LOG")" -eq 2 ]
}

@test "an expired cache entry triggers a fresh scan" {
    export PR_LIST=$'10\n20'
    export OPEN_THREADS_NUDGE_CACHE_TTL=600
    clean_fixture 10
    problem_fixture 20
    run bash -c "payload false sess-2 | '$HOOK'"
    [ "$status" -eq 2 ]
    [ "$(wc -l <"$PRLIST_LOG")" -eq 1 ]

    # Force the cached entry to look ten thousand seconds old.
    cache_file="$CLAUDE_CONFIG_DIR/open-threads-nudge/sess-2-o_r"
    [ -f "$cache_file" ]
    old_ts=$(( $(date +%s) - 10000 ))
    jq --argjson ts "$old_ts" '.ts = $ts' "$cache_file" >"$cache_file.tmp"
    mv "$cache_file.tmp" "$cache_file"

    run bash -c "payload false sess-2 | '$HOOK'"
    [ "$status" -eq 2 ]
    [ "$(wc -l <"$PRLIST_LOG")" -eq 2 ]
}

# --- PR #401 review finding: unreadable must fail OPEN in the repo-wide scan ------------------

# gate_pr_thread_state sets GATE_STATUS=unreadable when a PR's threads cannot be read. The scan
# used to treat every non-clean status as a blocking finding, so ONE transient GraphQL failure
# on an unrelated PR blocked the stop — and cached that verdict for the whole TTL. The
# branch-scoped path still fails closed on purpose; this one must not.
@test "repo-wide scan: an unreadable PR fails open instead of blocking" {
    unset PR_VIEW_NUMBER
    export PR_LIST=$'7\n8'
    problem_fixture 8   # a real finding exists further down the list
    # no fixture for 7 -> the stub returns '{}' -> that PR reads as unreadable

    run bash -c 'payload false sess-unreadable | "$0"' "$HOOK"
    [ "$status" -eq 0 ]
}

# --- dotfiles-linux-dev#423: a cached verdict must not outlive the PR's own merge ---------------------

@test "a cached non-clean verdict for a PR that has since merged is dropped, not replayed" {
    export PR_LIST=$'10\n20'
    export OPEN_THREADS_NUDGE_CACHE_TTL=600
    clean_fixture 10
    problem_fixture 20
    run bash -c "payload false sess-423 | '$HOOK'"
    [ "$status" -eq 2 ]
    [[ "$output" == *"PR #20"* ]]

    # #20 merges inside the TTL window -- nothing re-scans, the cache is still "fresh".
    export PR_STATE_20=MERGED
    run bash -c "payload false sess-423 | '$HOOK'"
    [ "$status" -eq 0 ]
    [ "$(wc -l <"$PRLIST_LOG")" -eq 1 ]
}

@test "a cached non-clean verdict for a PR still open is replayed as before" {
    export PR_LIST=$'10\n20'
    export OPEN_THREADS_NUDGE_CACHE_TTL=600
    clean_fixture 10
    problem_fixture 20
    run bash -c "payload false sess-423b | '$HOOK'"
    [ "$status" -eq 2 ]

    export PR_STATE_20=OPEN
    run bash -c "payload false sess-423b | '$HOOK'"
    [ "$status" -eq 2 ]
    [[ "$output" == *"PR #20"* ]]
}

# --- dotfiles-linux-dev#920: a cached verdict must not outlive the threads being answered ---------

@test "a cached problems verdict is dropped when the gate now reads clean (#920)" {
    export PR_LIST=$'10\n20'
    export OPEN_THREADS_NUDGE_CACHE_TTL=600
    clean_fixture 10
    problem_fixture 20
    run bash -c "payload false sess-920 | '$HOOK'"
    [ "$status" -eq 2 ]

    # PR #20 stays OPEN but its threads get answered inside the TTL.
    clean_fixture 20
    run bash -c "payload false sess-920 | '$HOOK'"
    [ "$status" -eq 0 ]
    # The flagged PR no longer blocks, and the first scan stopped AT it: PRs after it were never
    # read, so the hook rescans instead of caching a repo-wide "clean" (PR #929 review).
    [ "$(wc -l <"$PRLIST_LOG")" -eq 2 ]
    [ "$(jq -r ".number // \"none\"" "$CLAUDE_CONFIG_DIR/open-threads-nudge/sess-920-o_r")" = "none" ]
}

@test "a cached problems verdict still blocks when the gate still says problems (#920)" {
    export PR_LIST=$'10\n20'
    export OPEN_THREADS_NUDGE_CACHE_TTL=600
    clean_fixture 10
    problem_fixture 20
    run bash -c "payload false sess-920b | '$HOOK'"
    [ "$status" -eq 2 ]

    run bash -c "payload false sess-920b | '$HOOK'"
    [ "$status" -eq 2 ]
    [[ "$output" == *"PR #20"* ]]
    [ "$(wc -l <"$PRLIST_LOG")" -eq 1 ]
    [ "$(jq -r .status "$CLAUDE_CONFIG_DIR/open-threads-nudge/sess-920b-o_r")" = "problems" ]
}

@test "a blocking re-check keeps the original scan timestamp (#920)" {
    export PR_LIST=$'10\n20'
    export OPEN_THREADS_NUDGE_CACHE_TTL=600
    clean_fixture 10
    problem_fixture 20
    run bash -c "payload false sess-920c | '$HOOK'"
    [ "$status" -eq 2 ]
    cache_file="$CLAUDE_CONFIG_DIR/open-threads-nudge/sess-920c-o_r"
    old_ts=$(( $(date +%s) - 100 ))
    jq --argjson ts "$old_ts" '.ts = $ts' "$cache_file" >"$cache_file.tmp"
    mv "$cache_file.tmp" "$cache_file"

    run bash -c "payload false sess-920c | '$HOOK'"
    [ "$status" -eq 2 ]
    [ "$(jq -r .ts "$cache_file")" -eq "$old_ts" ]
}

@test "an unreadable re-check keeps the cached blocking verdict and entry (#920)" {
    export PR_LIST=$'10\n20'
    export OPEN_THREADS_NUDGE_CACHE_TTL=600
    clean_fixture 10
    problem_fixture 20
    run bash -c "payload false sess-920d | '$HOOK'"
    [ "$status" -eq 2 ]

    rm -f "$FIXTURE_DIR/20.json"   # stub now answers '{}' -> the gate reads unreadable
    run bash -c "payload false sess-920d | '$HOOK'"
    [ "$status" -eq 2 ]
    [[ "$output" == *"PR #20"* ]]
    [ "$(wc -l <"$PRLIST_LOG")" -eq 1 ]
    [ "$(jq -r .status "$CLAUDE_CONFIG_DIR/open-threads-nudge/sess-920d-o_r")" = "problems" ]
}

@test "a delegated re-check drops the cache entry and rescans (#920)" {
    export PR_LIST=$'30'
    export OPEN_THREADS_NUDGE_CACHE_TTL=600
    replied_unresolved_fixture 30 "x/y.sh"
    run bash -c "payload false sess-920e | '$HOOK'"
    [ "$status" -eq 2 ]
    cache_file="$CLAUDE_CONFIG_DIR/open-threads-nudge/sess-920e-o_r"
    [ -f "$cache_file" ]

    export ISSUE_BODY_610=$'```surface\nx/y.sh\n```'
    TRANSCRIPT="$REPO/transcript.jsonl"
    write_transcript "$TRANSCRIPT" "issue-610-fix-xy"
    run bash -c "payload false sess-920e '$TRANSCRIPT' | '$HOOK'"
    [ "$status" -eq 0 ]
    [ "$(wc -l <"$PRLIST_LOG")" -eq 2 ]
    [ ! -f "$cache_file" ]
}

@test "repo-wide scan: an unreadable answer is never cached" {
    unset PR_VIEW_NUMBER
    export PR_LIST=$'7\n8'
    problem_fixture 8

    run bash -c 'payload false sess-nocache | "$0"' "$HOOK"
    [ "$status" -eq 0 ]

    run grep -rl 'unreadable' "$CLAUDE_CONFIG_DIR"
    [ "$status" -ne 0 ]
}

# --- dotfiles-linux-dev#504 (second half): bound the cache's growth on each run -----------------------

@test "a cache entry older than the prune multiplier is deleted on the next run" {
    unset PR_VIEW_NUMBER
    export PR_LIST=""
    export OPEN_THREADS_NUDGE_CACHE_TTL=300
    export OPEN_THREADS_NUDGE_CACHE_PRUNE_MULTIPLIER=6

    mkdir -p "$CLAUDE_CONFIG_DIR/open-threads-nudge"
    stale="$CLAUDE_CONFIG_DIR/open-threads-nudge/sess-stale-o_r"
    old_ts=$(( $(date +%s) - 1801 ))   # just past 6 * 300s
    jq -nc --argjson ts "$old_ts" '{ts: $ts, number: "9", status: "problems", detail: "old"}' \
        >"$stale"

    run bash -c "payload false sess-fresh | '$HOOK'"
    [ "$status" -eq 0 ]
    [ ! -f "$stale" ]
}

@test "a cache entry still within the prune window survives another run" {
    unset PR_VIEW_NUMBER
    export PR_LIST=""
    export OPEN_THREADS_NUDGE_CACHE_TTL=300
    export OPEN_THREADS_NUDGE_CACHE_PRUNE_MULTIPLIER=6

    mkdir -p "$CLAUDE_CONFIG_DIR/open-threads-nudge"
    recent="$CLAUDE_CONFIG_DIR/open-threads-nudge/sess-recent-o_r"
    recent_ts=$(( $(date +%s) - 1000 ))   # short of 6 * 300s
    jq -nc --argjson ts "$recent_ts" '{ts: $ts, number: "9", status: "problems", detail: "old"}' \
        >"$recent"

    run bash -c "payload false sess-fresh | '$HOOK'"
    [ "$status" -eq 0 ]
    [ -f "$recent" ]
}

@test "a cache file with an unreadable ts is pruned rather than kept" {
    unset PR_VIEW_NUMBER
    export PR_LIST=""

    mkdir -p "$CLAUDE_CONFIG_DIR/open-threads-nudge"
    corrupt="$CLAUDE_CONFIG_DIR/open-threads-nudge/sess-corrupt-o_r"
    echo "not json" >"$corrupt"

    run bash -c "payload false sess-fresh | '$HOOK'"
    [ "$status" -eq 0 ]
    [ ! -f "$corrupt" ]
}

@test "pruning runs across sessions: this session's own fresh entry is not swept" {
    export PR_LIST=$'10\n20'
    export OPEN_THREADS_NUDGE_CACHE_TTL=600
    clean_fixture 10
    problem_fixture 20

    mkdir -p "$CLAUDE_CONFIG_DIR/open-threads-nudge"
    stale="$CLAUDE_CONFIG_DIR/open-threads-nudge/sess-other-o_r"
    old_ts=$(( $(date +%s) - 100000 ))
    jq -nc --argjson ts "$old_ts" '{ts: $ts, number: "1", status: "clean", detail: ""}' \
        >"$stale"

    run bash -c "payload false sess-mine | '$HOOK'"
    [ "$status" -eq 2 ]
    [ ! -f "$stale" ]
    [ -f "$CLAUDE_CONFIG_DIR/open-threads-nudge/sess-mine-o_r" ]
}

# --- dotfiles-linux-dev#514 review: a knob that is not a positive integer must not disable the cache ---

@test "a prune multiplier of 0 falls back to the default instead of deleting fresh entries" {
    unset PR_VIEW_NUMBER
    export PR_LIST=""
    export OPEN_THREADS_NUDGE_CACHE_TTL=300
    export OPEN_THREADS_NUDGE_CACHE_PRUNE_MULTIPLIER=0

    mkdir -p "$CLAUDE_CONFIG_DIR/open-threads-nudge"
    fresh="$CLAUDE_CONFIG_DIR/open-threads-nudge/sess-fresh-entry-o_r"
    fresh_ts=$(( $(date +%s) - 10 ))
    jq -nc --argjson ts "$fresh_ts" '{ts: $ts, number: "9", status: "problems", detail: "new"}' \
        >"$fresh"

    run bash -c "payload false sess-other | '$HOOK'"
    [ "$status" -eq 0 ]
    [ -f "$fresh" ]
}

@test "a non-numeric prune multiplier falls back to the default" {
    unset PR_VIEW_NUMBER
    export PR_LIST=""
    export OPEN_THREADS_NUDGE_CACHE_TTL=300
    export OPEN_THREADS_NUDGE_CACHE_PRUNE_MULTIPLIER=abc

    mkdir -p "$CLAUDE_CONFIG_DIR/open-threads-nudge"
    fresh="$CLAUDE_CONFIG_DIR/open-threads-nudge/sess-fresh-entry-o_r"
    fresh_ts=$(( $(date +%s) - 10 ))
    jq -nc --argjson ts "$fresh_ts" '{ts: $ts, number: "9", status: "problems", detail: "new"}' \
        >"$fresh"
    stale="$CLAUDE_CONFIG_DIR/open-threads-nudge/sess-stale-entry-o_r"
    old_ts=$(( $(date +%s) - 1801 ))   # past the DEFAULT 6 * 300s, proving the fallback is in use
    jq -nc --argjson ts "$old_ts" '{ts: $ts, number: "9", status: "problems", detail: "old"}' \
        >"$stale"

    run bash -c "payload false sess-other | '$HOOK'"
    [ "$status" -eq 0 ]
    [ -f "$fresh" ]
    [ ! -f "$stale" ]
}

@test "a TTL of 0 falls back to the default rather than expiring every entry at once" {
    unset PR_VIEW_NUMBER
    export PR_LIST=""
    export OPEN_THREADS_NUDGE_CACHE_TTL=0
    export OPEN_THREADS_NUDGE_CACHE_PRUNE_MULTIPLIER=6

    mkdir -p "$CLAUDE_CONFIG_DIR/open-threads-nudge"
    fresh="$CLAUDE_CONFIG_DIR/open-threads-nudge/sess-fresh-entry-o_r"
    fresh_ts=$(( $(date +%s) - 10 ))
    jq -nc --argjson ts "$fresh_ts" '{ts: $ts, number: "9", status: "problems", detail: "new"}' \
        >"$fresh"

    run bash -c "payload false sess-other | '$HOOK'"
    [ "$status" -eq 0 ]
    [ -f "$fresh" ]
}

@test "a future-dated cache entry is pruned, not kept forever as unusable" {
    unset PR_VIEW_NUMBER
    export PR_LIST=""
    export OPEN_THREADS_NUDGE_CACHE_TTL=300
    export OPEN_THREADS_NUDGE_CACHE_PRUNE_MULTIPLIER=6

    mkdir -p "$CLAUDE_CONFIG_DIR/open-threads-nudge"
    future="$CLAUDE_CONFIG_DIR/open-threads-nudge/sess-future-o_r"
    future_ts=$(( $(date +%s) + 99999 ))
    jq -nc --argjson ts "$future_ts" '{ts: $ts, number: "9", status: "problems", detail: "ahead"}' \
        >"$future"

    run bash -c "payload false sess-other | '$HOOK'"
    [ "$status" -eq 0 ]
    [ ! -f "$future" ]
}

# --- the repo judged is the one the loop ran for, not the cwd (dotfiles-linux-dev#1125) ----------

# other_repo NAME -> a second checkout under DEV_LOOP_REPOS_ROOT. The hook's own cwd stays in
# $REPO: the orchestrator having moved away from the loop's repo to read something.
other_repo() {
    export DEV_LOOP_REPOS_ROOT="$REPO/repos"
    mkdir -p "$DEV_LOOP_REPOS_ROOT/$1"
    git -C "$DEV_LOOP_REPOS_ROOT/$1" init -q -b main
    git -C "$DEV_LOOP_REPOS_ROOT/$1" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
}

# slash_dev_loop ARGS -> write a transcript holding a `/dev-loop ARGS` slash-command record.
slash_dev_loop() {
    TRANSCRIPT="$REPO/transcript.jsonl"
    jq -nc --arg a "$1" '{type: "user", message: {content:
        ("<command-message>dev-loop</command-message>\n<command-name>/dev-loop</command-name>\n<command-args>" + $a + "</command-args>")}}' \
        >"$TRANSCRIPT"
    export TRANSCRIPT
}

@test "judges the repo named by /dev-loop, not the repo the orchestrator moved into" {
    other_repo alpha
    slash_dev_loop alpha
    # Only alpha's branch has a PR, and it carries an unanswered finding; $REPO has none.
    export PR_VIEW_ONLY_IN=alpha PR_VIEW_NUMBER=55
    problem_fixture 55 a.sh
    run bash -c 'payload false sess-1125 "$TRANSCRIPT" | "$0"' "$HOOK"
    [ "$status" -eq 2 ]
    [[ "$output" == *"PR #55"* ]]
    [[ "$output" == *"repo judged: $DEV_LOOP_REPOS_ROOT/alpha (from the /dev-loop invocation"* ]]
}

@test "a bare /dev-loop falls back to the cwd and the message says so" {
    other_repo alpha
    slash_dev_loop ""
    export PR_VIEW_ONLY_IN="$(basename "$REPO")" PR_VIEW_NUMBER=55
    problem_fixture 55 a.sh
    run bash -c 'payload false sess-1125 "$TRANSCRIPT" | "$0"' "$HOOK"
    [ "$status" -eq 2 ]
    [[ "$output" == *"repo judged: $REPO (cwd fallback: the last /dev-loop invocation named no repo)"* ]]
}

@test "a named path that is no git checkout is UNKNOWN, never a pass on the cwd repo" {
    other_repo alpha
    slash_dev_loop "$REPO/no-such-repo"
    export PR_VIEW_ONLY_IN="$(basename "$REPO")" PR_VIEW_NUMBER=55
    problem_fixture 55 a.sh
    run bash -c 'payload false sess-1125 "$TRANSCRIPT" | "$0"' "$HOOK"
    [ "$status" -eq 2 ]
    [[ "$output" == *"UNKNOWN"* ]]
    [[ "$output" != *"PR #55"* ]]
}

# --- a resolved thread whose last comment is the operator's is never reported (#1213) -------------

@test "resolved thread with a short operator reply as last comment does not block (#1213)" {
    export PR_VIEW_NUMBER=80
    jq -nc '{data: {repository: {pullRequest: {
        reviewThreads: {totalCount: 1, nodes: [
            {isResolved: true, path: "a/b.sh", comments: {totalCount: 2, nodes: [
                {author: {login: "coderabbitai", __typename: "Bot"}, body: "finding"},
                {author: {login: "guilhermegor", __typename: "User"}, body: "done"}
            ]}}
        ]},
        comments: {totalCount: 0, nodes: []}
    }}}}' >"$FIXTURE_DIR/80.json"
    run bash -c "payload false | '$HOOK'"
    [ "$status" -eq 0 ]
    [[ "$output" != *"needs a REPLY"* ]]
}

@test "unresolved thread with a short operator reply still blocks (#1213 control)" {
    export PR_VIEW_NUMBER=81
    jq -nc '{data: {repository: {pullRequest: {
        reviewThreads: {totalCount: 1, nodes: [
            {isResolved: false, path: "a/b.sh", comments: {totalCount: 2, nodes: [
                {author: {login: "coderabbitai", __typename: "Bot"}, body: "finding"},
                {author: {login: "guilhermegor", __typename: "User"}, body: "done"}
            ]}}
        ]},
        comments: {totalCount: 0, nodes: []}
    }}}}' >"$FIXTURE_DIR/81.json"
    run bash -c "payload false | '$HOOK'"
    [ "$status" -eq 2 ]
    [[ "$output" == *"needs a REPLY"* ]]
}
