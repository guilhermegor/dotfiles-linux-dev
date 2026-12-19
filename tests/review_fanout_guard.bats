#!/usr/bin/env bats
#
# Unit tests for ai_clients/claude/hooks/review_fanout_guard.sh — the Stop hook that refuses
# to end a dev-loop round which had open PRs needing a reviewer and started no review agent
# (dotfiles-linux-dev#480).
#
# Two properties are asserted, and the second is the one that keeps a guard alive:
#
#   1. it BLOCKS when there is work — dispatchable non-empty and no dispatch of this
#      session's own unresolved;
#   2. it FAILS OPEN on everything it cannot resolve — no transcript, a session that never
#      ran the loop, a cwd that is not a repo. A guard that blocks unrelated sessions gets
#      switched off, and a switched-off guard is worth less than the prose it replaced.
#
# The one deliberate exception to (2) is BLINDNESS ABOUT ITS OWN INPUT: an unreadable plan, a
# missing planner, or a reviewer rung whose status is `unknown` all block with their own
# distinct wording. That asymmetry is the #396/#433 lesson — a gate that fails closed and is
# then read as routine silence is a disabled feature nobody can see.
#
# The planner is stubbed through REVIEW_FANOUT_PLANNER: this suite tests the hook's reading of
# the contract, not the planner's own answers (tests/review_fanout_plan.bats owns those).
#
# Run locally: bats tests/review_fanout_guard.bats

setup() {
    GUARD="$(cd "$BATS_TEST_DIRNAME/.." && pwd)/ai_clients/claude/hooks/review_fanout_guard.sh"
    TEST_TMP="$(mktemp -d)"
    cd "$TEST_TMP" || return 1
    /usr/bin/git init -q -b main .
    /usr/bin/git config user.email t@t
    /usr/bin/git config user.name t
    /usr/bin/git commit -q --allow-empty -m init

    # announce_no_rung writes its once-per-session marker under $TMPDIR. Scope it to this
    # test's tmpdir so teardown removes it — a marker surviving into the next test would
    # silently convert a real announcement into a pass, which is the one failure this
    # suite's announce cases exist to catch.
    TMPDIR="$TEST_TMP"
    export TMPDIR
    export GH_BUDGET_LATCH_FILE="$TEST_TMP/latch"

    TRANSCRIPT="$TEST_TMP/transcript.jsonl"
    : >"$TRANSCRIPT"
    PLAN="$TEST_TMP/plan.json"

    # A planner stub that prints whatever $PLAN holds. Real file, real python3 — the guard
    # shells out, so a bats function would be invisible to the child.
    REVIEW_FANOUT_PLANNER="$TEST_TMP/stub_planner.py"
    cat >"$REVIEW_FANOUT_PLANNER" <<'STUB'
import os
import sys

with open(os.environ["PLAN"], encoding="utf-8") as handle:
    sys.stdout.write(handle.read())
STUB
    export REVIEW_FANOUT_PLANNER PLAN

    # Cache off by default so tests that swap $PLAN between runs always reach the stub.
    REVIEW_FANOUT_CACHE_DIR="$TEST_TMP/cache"
    REVIEW_FANOUT_CACHE_TTL_MIN=0
    export REVIEW_FANOUT_CACHE_DIR REVIEW_FANOUT_CACHE_TTL_MIN

    # `gh api .../pulls` stub: prints $HEADS (the open-PR head list the cache is keyed on), or
    # fails when GH_STUB_FAIL is set. Real file on PATH — the guard shells out.
    HEADS="$TEST_TMP/heads.txt"
    printf '520:aaaa\n' >"$HEADS"
    mkdir -p "$TEST_TMP/bin"
    # An issue-state read (`.../issues/N`) prints the content of $ISSUE_STATE_FILE (absent = empty).
    ISSUE_STATE_FILE="$TEST_TMP/issue_state.txt"
    export ISSUE_STATE_FILE
    # The read prints `<state> <state_reason>`; every issue read is logged in $ISSUE_CALLS.
    ISSUE_CALLS="$TEST_TMP/issue_calls.log"
    export ISSUE_CALLS
    # Every open-PR read is logged in $PR_CALLS, and an issue read sleeps $GH_STUB_ISSUE_SLEEP
    # seconds (default 0) so the deadline cases can make the serial reads slow.
    PR_CALLS="$TEST_TMP/pr_calls.log"
    export PR_CALLS
    printf '#!/bin/sh\n[ -z "$GH_STUB_FAIL" ] || exit 1\ncase "$*" in *issues/[0-9]*) echo "$*" >>"$ISSUE_CALLS"; sleep "${GH_STUB_ISSUE_SLEEP:-0}"; cat "$ISSUE_STATE_FILE" 2>/dev/null; exit 0;; esac\necho "$*" >>"$PR_CALLS"\ncat "$HEADS"\n' >"$TEST_TMP/bin/gh"
    chmod +x "$TEST_TMP/bin/gh"
    # The loop repo's own origin: the guard derives owner/repo from it instead of gh's `{owner}/{repo}`.
    /usr/bin/git -C "$TEST_TMP" remote add origin "https://github.com/o/loop.git"
    # `ps` stub: the guard reads the live process list for a background run_ladder_review.sh (#1188);
    # the real list would make every case depend on what else runs on this machine.
    PS_FIXTURE="$TEST_TMP/ps.txt"
    : >"$PS_FIXTURE"
    printf '#!/bin/sh\ncat "$PS_FIXTURE"\n' >"$TEST_TMP/bin/ps"
    chmod +x "$TEST_TMP/bin/ps"
    PATH="$TEST_TMP/bin:$PATH"
    export HEADS PATH PS_FIXTURE
}

teardown() {
    cd /
    rm -rf "$TEST_TMP"
    unset REVIEW_FANOUT_PLANNER PLAN
}

# --- transcript fixtures -----------------------------------------------------------

loop_invoked() {
    printf '%s\n' \
        '{"message":{"content":[{"type":"tool_use","name":"Skill","id":"s1","input":{"skill":"dev-loop"}}]}}' \
        >>"$TRANSCRIPT"
}

loop_invoked_via_slash_command() {
    printf '%s\n' \
        '{"type":"user","message":{"content":"<command-name>/dev-loop</command-name>"}}' \
        >>"$TRANSCRIPT"
}

# agent_dispatched ID [AGENT_NAME] — a dispatch with no tool_result yet, i.e. still in flight.
# AGENT_NAME defaults to a REVIEW dispatch name (`review-pr-<something>`), because most cases
# here are about resolution mechanics rather than classification; the classification cases pass
# a non-review name explicitly.
agent_dispatched() {
    local id="$1" name="${2:-review-pr-520}"
    printf '%s\n' \
        "{\"message\":{\"content\":[{\"type\":\"tool_use\",\"name\":\"Agent\",\"id\":\"$id\",\"input\":{\"name\":\"$name\"}}]}}" \
        >>"$TRANSCRIPT"
}

agent_result() {
    printf '%s\n' \
        "{\"message\":{\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"$1\",\"content\":\"$2\"}]}}" \
        >>"$TRANSCRIPT"
}

task_notification() {
    printf '%s\n' \
        "{\"content\":\"<task-notification><tool-use-id>$1</tool-use-id><status>$2</status></task-notification>\"}" \
        >>"$TRANSCRIPT"
}

# --- teammate-style shapes (#694) — every string below is copied from a real transcript ---

# transcript_text_record CONTENT [TS] — a bare-string user record, which is how a teammate's
# message is delivered.
transcript_text_record() {
    jq -cn --arg c "$1" --arg ts "${2:-}" \
        '{type: "user", message: {role: "user", content: $c}} + (if $ts == "" then {} else {timestamp: $ts} end)' \
        >>"$TRANSCRIPT"
}

# teammate_spawned ID EFFECTIVE_NAME — the mailbox spawn result; `name:` is the EFFECTIVE name.
teammate_spawned() {
    local text
    text="$(printf 'Spawned successfully. (This tool result is internal metadata — never quote or paste any part of it, including the ID below, into a user-facing reply.)\nagent_id: a%s-0123456789abcdef\nname: %s\nThe agent is now running and will receive instructions via mailbox.' "$2" "$2")"
    jq -cn --arg id "$1" --arg t "$text" \
        '{message: {content: [{type: "tool_result", tool_use_id: $id, content: [{type: "text", text: $t}]}]}}' \
        >>"$TRANSCRIPT"
}

# send_message ID TO [TS] — a SendMessage tool_use, then its delivery receipt.
send_message() {
    local id="$1" to="$2" ts="${3:-}" receipt
    jq -cn --arg id "$id" --arg to "$to" --arg ts "$ts" \
        '{message: {content: [{type: "tool_use", name: "SendMessage", id: $id, input: {to: $to, summary: "resume", message: "go"}}]}} + (if $ts == "" then {} else {timestamp: $ts} end)' \
        >>"$TRANSCRIPT"
    receipt="$(printf '{"success":true,"message":"Message sent to %s'"'"'s inbox","msg_id":"8f18dc9f","routing":{"sender":"team-lead","target":"@%s","summary":"resume"}}' "$to" "$to")"
    jq -cn --arg id "$id" --arg t "$receipt" \
        '{message: {content: [{type: "tool_result", tool_use_id: $id, content: [{type: "text", text: $t}]}]}}' \
        >>"$TRANSCRIPT"
}

# teammate_idle NAME REASON TS — the teammate-message carrying an idle_notification.
# REASON is `available` (finished its turn) or `failed` (killed, e.g. a session limit).
teammate_idle() {
    local name="$1" reason="$2" ts="$3" body
    body="$(printf '{"type":"idle_notification","from":"%s","timestamp":"%s","idleReason":"%s","result":"done"}' "$name" "$ts" "$reason")"
    transcript_text_record "Another Claude session sent a message:
<teammate-message teammate_id=\"$name\" color=\"blue\">
$body
</teammate-message>" "$ts"
}

plan_with_work() {
    cat >"$PLAN" <<'EOF'
{"rung":{"status":"ok","runtime":"qwen","model":"qwen3-coder-plus","signal":"configured-default"},
 "dispatchable":[{"pr":520,"head":"e1319925c49d","checks":{"failing":["yamllint"],"running":["bats (unit tests)"],"ambiguous":["Review threads answered"]}}],
 "excluded":[{"pr":453,"reason":"already reviewed at the current head"}]}
EOF
}

plan_all_excluded() {
    cat >"$PLAN" <<'EOF'
{"rung":{"status":"ok","runtime":"qwen","model":"qwen3-coder-plus","signal":"configured-default"},
 "dispatchable":[],
 "excluded":[{"pr":453,"reason":"already reviewed at the current head"},
             {"pr":520,"reason":"merge conflict (mergeStateStatus DIRTY)"}]}
EOF
}

# run_guard [STOP_HOOK_ACTIVE] [SESSION_ID] — feeds the hook a Stop payload naming this repo.
# SESSION_ID is explicit because announce_no_rung's once-per-session marker is keyed on it;
# the default is per-test (setup points TMPDIR at $TEST_TMP too), so no marker can leak from
# one test into the next and turn a real announcement into a silent pass.
run_guard() {
    local active="${1:-false}" session="${2:-$BATS_TEST_NAME}"
    run bash "$GUARD" <<EOF
{"cwd":"$TEST_TMP","transcript_path":"$TRANSCRIPT","stop_hook_active":$active,"session_id":"$session"}
EOF
}

# refresh_lock [HEADS_FILE] — the lock dir a detached refresh holds, keyed on the cwd and on the
# digest of the open-PR heads the way the guard computes them.
refresh_lock() {
    local digest
    digest="$(printf '%s\n' "$(cat "${1:-$HEADS}")" | sort | cksum | cut -d' ' -f1)"
    printf '%s/%s.%s.lock' "$REVIEW_FANOUT_CACHE_DIR" "$(printf '%s' "$TEST_TMP" | cksum | cut -d' ' -f1)" "$digest"
}

# wait_refresh_done LOCK — block until a detached refresh released LOCK, so it cannot outlive
# the test and race teardown.
wait_refresh_done() {
    local _
    for _ in $(seq 100); do
        [ -d "$1" ] || return 0
        sleep 0.1
    done
    return 1
}

# --- it blocks when there is work --------------------------------------------------

@test "blocks a round with dispatchable PRs and no review agent" {
    loop_invoked
    plan_with_work
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"#520"* ]]
    [[ "$output" == *"do not stop here without dispatching"* ]]
}

@test "the block message names the reason each excluded PR was excluded" {
    loop_invoked
    plan_with_work
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"#453  already reviewed at the current head"* ]]
}

@test "the block message keeps failing checks apart from still-running ones" {
    # A running check reported as failed is the `conclusion != "SUCCESS"` bug leaking into
    # the operator's view; the planner splits them and the message must preserve the split.
    loop_invoked
    plan_with_work
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"failing: yamllint"* ]]
    [[ "$output" == *"running at last read: bats (unit tests)"* ]]
    [[ "$output" == *"ambiguous check name: Review threads answered"* ]]
}

@test "the block message states the scheduling/judgement boundary" {
    # #480's hard boundary: determinism schedules the review, it never accepts a finding.
    # The message an operator actually reads is where that has to be said.
    loop_invoked
    plan_with_work
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"never accepts a finding for you"* ]]
}

@test "a /dev-loop slash command counts as running the loop" {
    # Shape 3: content is a bare STRING, so the tool_use walk sees nothing and the miss is
    # silent unless it is tested for.
    loop_invoked_via_slash_command
    plan_with_work
    run_guard
    [ "$status" -eq 2 ]
}

# --- resumed background agents settle on their LATEST notification (#818) ---------------
# Shapes copied from a real transcript: the async ack carries `agentId: <id>`, a resume is a
# SendMessage `to` that id (or the agent's name), and the notification that follows carries the
# SAME <task-id> but the SendMessage's tool-use-id, not the original Agent call's.

# async_agent ID NAME AGENT_ID — an Agent dispatch plus its real-shaped async launch ack.
async_agent() {
    agent_dispatched "$1" "$2"
    agent_result "$1" "Async agent launched successfully. (internal metadata)\nagentId: $3 (internal ID - do not mention to user.)\nThe agent is working in the background."
}

# agent_notification TOOL_USE_ID STATUS TASK_ID — a real-shaped notification (task-id first).
agent_notification() {
    printf '%s\n' \
        "{\"content\":\"<task-notification><task-id>$3</task-id><tool-use-id>$1</tool-use-id><status>$2</status></task-notification>\"}" \
        >>"$TRANSCRIPT"
}

@test "a failed agent resumed by agentId and then completed is not a RESCUE case (#818)" {
    loop_invoked
    async_agent a1 "issue-872" "a8ed35a93de8c79d5"
    agent_notification a1 failed a8ed35a93de8c79d5
    send_message sm1 a8ed35a93de8c79d5
    agent_notification sm1 completed a8ed35a93de8c79d5
    plan_with_work
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" != *"RESCUE case"* ]]
    [[ "$output" != *"issue-872"* ]]
}

@test "a failed agent resumed by name and then completed is not a RESCUE case (#818)" {
    loop_invoked
    async_agent a1 "issue-872" "a8ed35a93de8c79d5"
    agent_notification a1 failed a8ed35a93de8c79d5
    send_message sm1 issue-872
    agent_notification sm1 completed a8ed35a93de8c79d5
    plan_with_work
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" != *"RESCUE case"* ]]
}

@test "a failed review agent resumed and then completed does not stay FAILED (#818)" {
    loop_invoked
    async_agent a1 "review-pr-874" "a1b2c3d4e5f6a7b8c"
    agent_notification a1 failed a1b2c3d4e5f6a7b8c
    send_message sm1 a1b2c3d4e5f6a7b8c
    agent_notification sm1 completed a1b2c3d4e5f6a7b8c
    plan_with_work
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" != *"RESCUE case"* ]]
}

@test "a failed agent that was resumed and has not reported yet is in flight, not FAILED (#818)" {
    loop_invoked
    async_agent a1 "issue-872" "a8ed35a93de8c79d5"
    agent_notification a1 failed a8ed35a93de8c79d5
    send_message sm1 a8ed35a93de8c79d5
    plan_with_work
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" != *"RESCUE case"* ]]
    [[ "$output" == *"Agents in flight"* ]]
    [[ "$output" == *"issue-872"* ]]
}

@test "an agent that completed, was resumed, and failed again is a RESCUE case (#818)" {
    loop_invoked
    async_agent a1 "issue-872" "a8ed35a93de8c79d5"
    agent_notification a1 completed a8ed35a93de8c79d5
    send_message sm1 a8ed35a93de8c79d5
    agent_notification sm1 failed a8ed35a93de8c79d5
    plan_with_work
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"RESCUE case"* ]]
    [[ "$output" == *"issue-872"* ]]
}

@test "reports a failed background agent as the RESCUE case, not free capacity" {
    # The agent is named explicitly so the label assertion below is unambiguous: the guard
    # reports `.input.name`, and this fixture previously set that to the bare tool-use id
    # (`a1`), which made the assertion pass for the wrong reason — it could not tell the label
    # from the id. Asserting on a distinct name pins that the LABEL is what reaches the
    # operator. Behaviour unchanged; the fixture was the weak part.
    # PR 777 must be OPEN: a failed review agent for a closed PR is dropped (#1037).
    printf '520:aaaa\n777:bbbb\n' >"$HEADS"
    loop_invoked
    agent_dispatched a1 "review-pr-777"
    agent_result a1 "Async agent launched successfully, id=a1"
    task_notification a1 failed
    plan_with_work
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"RESCUE case"* ]]
    [[ "$output" == *"review-pr-777"* ]]
}

# --- it passes when the board is genuinely covered ---------------------------------

@test "passes when every PR is excluded with its own named reason" {
    loop_invoked
    plan_all_excluded
    run_guard
    [ "$status" -eq 0 ]
}

@test "passes while a REVIEW dispatch of this session's own is still unresolved" {
    loop_invoked
    agent_dispatched a1
    plan_with_work
    run_guard
    [ "$status" -eq 0 ]
}

# --- the selector: only a REVIEW dispatch suppresses (review finding on this file) ---

@test "an unresolved NON-review agent does NOT suppress the guard" {
    # 🔴 THE REPORTED DEFECT. The first cut selected every `Agent` tool_use, so an agent
    # dispatched for something unrelated — in an orchestrating session, most of them — let a
    # Stop pass with dispatchable non-empty and no review agent ever started. That is the
    # inverse of this guard's contract, and it failed OPEN, where its sibling
    # dispatch_free_surface_guard.sh fails closed. A guard suppressed by normal operation is
    # not a guard.
    loop_invoked
    agent_dispatched a1 "implement-issue-405"
    plan_with_work
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"#520"* ]]
}

@test "the block names the in-flight non-review agents rather than ignoring them" {
    # Naming them is what makes the block actionable instead of a shrug — the operator needs
    # to know the agents they can see are not covering the fan-out.
    loop_invoked
    agent_dispatched a1 "implement-issue-405"
    agent_dispatched a2 "greenfield-backlog"
    plan_with_work
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"none of them a review dispatch"* ]]
    [[ "$output" == *"implement-issue-405"* ]]
    [[ "$output" == *"greenfield-backlog"* ]]
}

@test "a review dispatch in flight suppresses even alongside unrelated agents" {
    # The converse: the presence of unrelated agents must not stop a genuine review dispatch
    # from counting, or the guard nags through the whole fan-out it just asked for.
    loop_invoked
    agent_dispatched a1 "implement-issue-405"
    agent_dispatched a2 "review-pr-520"
    plan_with_work
    run_guard
    [ "$status" -eq 0 ]
}

@test "a resolved review dispatch does not suppress a later round" {
    # Classification must not become a permanent excuse: once the review agent has finished,
    # an outstanding dispatchable list blocks again.
    loop_invoked
    agent_dispatched a1 "review-pr-520"
    agent_result a1 "done, posted the review"
    plan_with_work
    run_guard
    [ "$status" -eq 2 ]
}

@test "the rung line says it measures the fallback probe, not the primary slot (#818)" {
    loop_invoked
    plan_with_work
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"Fallback rung (qwen/codex probe; says nothing of the primary slot): ok qwen"* ]]
    [[ "$output" != *"Reviewer rung:"* ]]
}

@test "the block message states the review-pr name convention" {
    # The guard keys on a name the dispatcher must write, so the message has to say what it is
    # — a marker nothing emits would make the predicate always false.
    loop_invoked
    plan_with_work
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"review-pr-520"* ]]
}

@test "a launch acknowledgement alone does not resolve a background dispatch" {
    # The ack is delivered synchronously ON LAUNCH. Treating its presence as "resolved" makes
    # every background dispatch read as finished the instant it starts (#404) — so with only
    # an ack and no task-notification the dispatch is still in flight and the hook passes.
    loop_invoked
    agent_dispatched a1
    agent_result a1 "Async agent launched successfully, id=a1"
    plan_with_work
    run_guard
    [ "$status" -eq 0 ]
}

@test "a completed background dispatch no longer counts as running" {
    loop_invoked
    agent_dispatched a1
    agent_result a1 "Async agent launched successfully, id=a1"
    task_notification a1 completed
    plan_with_work
    run_guard
    [ "$status" -eq 2 ]
}

# --- teammate spawns, name suffixes, SendMessage resumes (#694) --------------------

@test "a mailbox spawn ack alone does not resolve a review dispatch" {
    # 🔴 THE REPORTED DEFECT. `Spawned successfully … via mailbox` is not the async ack, so it
    # was classed `done` and the dispatch read as resolved the instant it started — the guard
    # then blocked every Stop of a PR with a live reviewer.
    loop_invoked
    agent_dispatched a1 "review-pr-520"
    teammate_spawned a1 "review-pr-520"
    plan_with_work
    run_guard
    [ "$status" -eq 0 ]
}

@test "a teammate idle_notification settles a mailbox-spawned review as completed" {
    loop_invoked
    agent_dispatched a1 "review-pr-520"
    teammate_spawned a1 "review-pr-520"
    teammate_idle "review-pr-520" available "2026-10-09T10:19:35.963Z"
    plan_with_work
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"#520"* ]]
}

@test "a failed idle_notification is the RESCUE case, not still-running" {
    loop_invoked
    agent_dispatched a1 "review-pr-520"
    teammate_spawned a1 "review-pr-520"
    teammate_idle "review-pr-520" failed "2026-10-09T10:19:35.963Z"
    plan_with_work
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"RESCUE case"* ]]
}

# teammate_idle_result NAME REASON TS RESULT — an idle_notification whose `result` is RESULT.
teammate_idle_result() {
    local name="$1" reason="$2" ts="$3" result="$4" body
    body="$(jq -cn --arg n "$name" --arg ts "$ts" --arg r "$reason" --arg res "$result" \
        '{type: "idle_notification", from: $n, timestamp: $ts, idleReason: $r, result: $res}')"
    transcript_text_record "Another Claude session sent a message:
<teammate-message teammate_id=\"$name\" color=\"blue\">
$body
</teammate-message>" "$ts"
}

@test "a later available idle supersedes an earlier failed one (#1037)" {
    loop_invoked
    agent_dispatched a1 "review-pr-520"
    teammate_spawned a1 "review-pr-520"
    teammate_idle "review-pr-520" failed "2026-10-09T10:19:35.963Z"
    teammate_idle "review-pr-520" available "2026-10-09T10:24:08.000Z"
    plan_with_work
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"#520"* ]]
    [[ "$output" != *"RESCUE case"* ]]
}

@test "a late re-delivered copy of an old failed idle does not undo a newer available (#1037)" {
    loop_invoked
    agent_dispatched a1 "review-pr-520"
    teammate_spawned a1 "review-pr-520"
    teammate_idle "review-pr-520" failed "2026-10-09T10:19:35.963Z"
    teammate_idle "review-pr-520" available "2026-10-09T10:24:08.000Z"
    teammate_idle "review-pr-520" failed "2026-10-09T10:19:35.963Z"
    plan_with_work
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" != *"RESCUE case"* ]]
}

@test "a later failed idle supersedes an earlier available one (#1037)" {
    loop_invoked
    agent_dispatched a1 "review-pr-520"
    teammate_spawned a1 "review-pr-520"
    teammate_idle "review-pr-520" available "2026-10-09T10:19:35.963Z"
    teammate_idle "review-pr-520" failed "2026-10-09T10:24:08.000Z"
    plan_with_work
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"RESCUE case"* ]]
}

@test "a failed review agent whose PR is no longer open is not listed (#1037)" {
    loop_invoked
    agent_dispatched a1 "review-pr-1029"
    teammate_spawned a1 "review-pr-1029"
    teammate_idle "review-pr-1029" failed "2026-10-09T10:19:35.963Z"
    plan_with_work
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" != *"RESCUE case"* ]]
    [[ "$output" != *"review-pr-1029"* ]]
}

@test "the closed-PR filter makes no gh call while the budget latch is active (#1037)" {
    loop_invoked
    agent_dispatched a1 "review-pr-1029"
    teammate_spawned a1 "review-pr-1029"
    teammate_idle "review-pr-1029" failed "2026-10-09T10:19:35.963Z"
    plan_with_work
    printf '%s\n' "$(($(date +%s) + 600))" >"$GH_BUDGET_LATCH_FILE"
    printf '#!/bin/sh\necho called >>"%s/gh.calls"\ncat "$HEADS"\n' "$TEST_TMP" >"$TEST_TMP/bin/gh"
    run_guard
    [ "$status" -eq 0 ]
    [ ! -e "$TEST_TMP/gh.calls" ]
}

@test "a failed review agent is still listed when the open PRs cannot be read (#1037)" {
    loop_invoked
    agent_dispatched a1 "review-pr-1029"
    teammate_spawned a1 "review-pr-1029"
    teammate_idle "review-pr-1029" failed "2026-10-09T10:19:35.963Z"
    plan_with_work
    GH_STUB_FAIL=1
    export GH_STUB_FAIL
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"review-pr-1029"* ]]
}

@test "an idle that reports a queued background job keeps its PR in flight (#1037)" {
    loop_invoked
    agent_dispatched a1 "review-pr-520"
    teammate_spawned a1 "review-pr-520"
    teammate_idle_result "review-pr-520" available "2026-10-09T10:24:08.000Z" \
        "Ladder run queued in the background; waiting on its result"
    plan_with_work
    run_guard
    [ "$status" -eq 0 ]
}

@test "an idle_notification from another teammate does not settle this one" {
    loop_invoked
    agent_dispatched a1 "review-pr-520"
    teammate_spawned a1 "review-pr-520"
    teammate_idle "review-pr-521" available "2026-10-09T10:19:35.963Z"
    plan_with_work
    run_guard
    [ "$status" -eq 0 ]
}

@test "a name-collision suffix is a review name" {
    loop_invoked
    agent_dispatched a1 "review-pr-520-2"
    plan_with_work
    run_guard
    [ "$status" -eq 0 ]
}

@test "the spawn result's effective name is what the idle_notification must carry" {
    # The Agent INPUT name stays `review-pr-520`; the harness renamed the teammate
    # `review-pr-520-2`. Its idle arrives `from` the suffixed name, and an idle from the
    # unsuffixed (original) teammate is somebody else's and must not settle it.
    loop_invoked
    agent_dispatched a1 "review-pr-520"
    teammate_spawned a1 "review-pr-520-2"
    teammate_idle "review-pr-520" available "2026-10-09T10:19:35.963Z"
    plan_with_work
    run_guard
    [ "$status" -eq 0 ]
    teammate_idle "review-pr-520-2" available "2026-10-09T10:20:35.963Z"
    run_guard
    [ "$status" -eq 2 ]
}

@test "a SendMessage resume of a review teammate counts as in flight" {
    # Resuming the original teammate produces no Agent tool_use at all — the resume is the
    # dispatch. The first spawn is already settled, so only the SendMessage can suppress.
    loop_invoked
    agent_dispatched a1 "review-pr-520"
    teammate_spawned a1 "review-pr-520"
    teammate_idle "review-pr-520" available "2026-10-09T10:19:35.963Z"
    send_message m1 "review-pr-520" "2026-10-09T10:30:00.000Z"
    plan_with_work
    run_guard
    [ "$status" -eq 0 ]
}

@test "a SendMessage to a suffixed review teammate counts too" {
    loop_invoked
    send_message m1 "review-pr-520-2" "2026-10-09T10:30:00.000Z"
    plan_with_work
    run_guard
    [ "$status" -eq 0 ]
}

@test "the teammate's next idle_notification settles the SendMessage resume" {
    loop_invoked
    send_message m1 "review-pr-520" "2026-10-09T10:30:00.000Z"
    teammate_idle "review-pr-520" available "2026-10-09T10:45:00.000Z"
    plan_with_work
    run_guard
    [ "$status" -eq 2 ]
}

@test "a re-delivered older idle copy does not settle a later SendMessage resume" {
    # The blob is re-delivered in several records. Ordered by file position the stale copy
    # below would settle the resume; ordered by its embedded timestamp it predates it.
    loop_invoked
    agent_dispatched a1 "review-pr-520"
    teammate_spawned a1 "review-pr-520"
    send_message m1 "review-pr-520" "2026-10-09T10:30:00.000Z"
    teammate_idle "review-pr-520" available "2026-10-09T10:19:35.963Z"
    plan_with_work
    run_guard
    [ "$status" -eq 0 ]
}

@test "a SendMessage to a non-review recipient is not a review dispatch" {
    loop_invoked
    send_message m1 "issue-694-guard-gap" "2026-10-09T10:30:00.000Z"
    plan_with_work
    run_guard
    [ "$status" -eq 2 ]
}

# idle_envelope NAME BODY — one teammate envelope, as it sits inside a delivered message.
idle_envelope() {
    printf '<teammate-message teammate_id="%s" color="blue">\n%s\n</teammate-message>' "$1" "$2"
}

# send_message_raw ID TO TS RECEIPT — a SendMessage with a caller-supplied receipt text.
send_message_raw() {
    jq -cn --arg id "$1" --arg to "$2" --arg ts "$3" \
        '{timestamp: $ts, message: {content: [{type: "tool_use", name: "SendMessage", id: $id, input: {to: $to, summary: "resume", message: "go"}}]}}' \
        >>"$TRANSCRIPT"
    jq -cn --arg id "$1" --arg t "$4" \
        '{message: {content: [{type: "tool_result", tool_use_id: $id, content: [{type: "text", text: $t}]}]}}' \
        >>"$TRANSCRIPT"
}

@test "a batched idle record attributes each verdict to its own teammate" {
    # Several envelopes share one string. `from` and `idleReason` must come from the SAME
    # body: a failed 520 sitting behind an available 521 is the RESCUE case for 520.
    loop_invoked
    agent_dispatched a1 "review-pr-520"
    teammate_spawned a1 "review-pr-520"
    local first second
    first="$(idle_envelope review-pr-521 '{"type":"idle_notification","from":"review-pr-521","timestamp":"2026-10-09T10:19:00.000Z","idleReason":"available"}')"
    second="$(idle_envelope review-pr-520 '{"type":"idle_notification","from":"review-pr-520","timestamp":"2026-10-09T10:19:35.963Z","idleReason":"failed","failureReason":"session limit"}')"
    transcript_text_record "Another Claude session sent a message:
$first
$second" "2026-10-09T10:19:36.000Z"
    plan_with_work
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"RESCUE case"* ]]
}

@test "a batched idle record settles only the teammates it names" {
    loop_invoked
    agent_dispatched a1 "review-pr-520"
    teammate_spawned a1 "review-pr-520"
    local first second
    first="$(idle_envelope review-pr-521 '{"type":"idle_notification","from":"review-pr-521","timestamp":"2026-10-09T10:19:00.000Z","idleReason":"failed"}')"
    second="$(idle_envelope review-pr-522 '{"type":"idle_notification","from":"review-pr-522","timestamp":"2026-10-09T10:19:35.963Z","idleReason":"available"}')"
    transcript_text_record "Another Claude session sent a message:
$first
$second" "2026-10-09T10:19:36.000Z"
    plan_with_work
    run_guard
    [ "$status" -eq 0 ]
}

@test "an idle with no timestamp settles the same under every locale" {
    # Under en_US/pt_BR collation punctuation is ignored, so a bare byte-order `<` against
    # the `-` placeholder flipped with the caller's locale. The hook pins LC_ALL=C.
    local locales=(C) loc
    for loc in en_US.UTF-8 pt_BR.UTF-8 en_US.utf8 pt_BR.utf8; do
        if locale -a 2>/dev/null | grep -qix "${loc}"; then
            locales+=("$loc")
        fi
    done
    loop_invoked
    send_message m1 "review-pr-520" "2026-10-09T10:30:00.000Z"
    transcript_text_record "Another Claude session sent a message:
$(idle_envelope review-pr-520 '{"type":"idle_notification","from":"review-pr-520","idleReason":"available"}')"
    plan_with_work
    for loc in "${locales[@]}"; do
        LC_ALL="$loc" run_guard
        [ "$status" -eq 2 ]
    done
}

@test "an idle quoted inside a tool_result does not settle a review" {
    loop_invoked
    agent_dispatched a1 "review-pr-520"
    teammate_spawned a1 "review-pr-520"
    local body
    body="$(idle_envelope review-pr-520 '{"type":"idle_notification","from":"review-pr-520","timestamp":"2026-10-09T10:19:35.963Z","idleReason":"available"}')"
    jq -cn --arg t "Another Claude session sent a message:
$body" \
        '{type: "user", message: {role: "user", content: [{type: "tool_result", tool_use_id: "r1", content: [{type: "text", text: $t}]}]}}' \
        >>"$TRANSCRIPT"
    plan_with_work
    run_guard
    [ "$status" -eq 0 ]
}

@test "an idle quoted inside a non-envelope user message does not settle a review" {
    # A compaction summary carries the idle text verbatim; it is a user record too.
    loop_invoked
    agent_dispatched a1 "review-pr-520"
    teammate_spawned a1 "review-pr-520"
    transcript_text_record "This session is being continued from a previous conversation. It held:
$(idle_envelope review-pr-520 '{"type":"idle_notification","from":"review-pr-520","timestamp":"2026-10-09T10:19:35.963Z","idleReason":"available"}')" "2026-10-09T10:20:00.000Z"
    plan_with_work
    run_guard
    [ "$status" -eq 0 ]
}

@test "a pretty-printed SendMessage receipt still counts as a delivery receipt" {
    loop_invoked
    send_message_raw m1 "review-pr-520" "2026-10-09T10:30:00.000Z" '{
  "success": true,
  "message": "Message sent to review-pr-520'"'"'s inbox",
  "msg_id": "8f18dc9f"
}'
    plan_with_work
    run_guard
    [ "$status" -eq 0 ]
}

@test "a failed SendMessage result is not a delivery receipt" {
    loop_invoked
    send_message_raw m1 "review-pr-520" "2026-10-09T10:30:00.000Z" '{"success":false,"message":"Message sent to nobody"}'
    plan_with_work
    run_guard
    [ "$status" -eq 2 ]
}

@test "a PR number with a collision suffix is still one review name" {
    # The `-<k>` suffix cannot be told apart from more PR digits; both are review names.
    loop_invoked
    agent_dispatched a1 "review-pr-520-3"
    plan_with_work
    run_guard
    [ "$status" -eq 0 ]
}

# --- it fails open on what it cannot resolve ---------------------------------------

@test "fails open when the session never ran the loop" {
    plan_with_work
    run_guard
    [ "$status" -eq 0 ]
}

@test "fails open when a hook already caused this stop" {
    loop_invoked
    plan_with_work
    run_guard true
    [ "$status" -eq 0 ]
}

@test "fails open with no transcript path in the payload" {
    plan_with_work
    run bash "$GUARD" <<EOF
{"cwd":"$TEST_TMP","stop_hook_active":false}
EOF
    [ "$status" -eq 0 ]
}

@test "fails open when the cwd is not a git work tree" {
    loop_invoked
    plan_with_work
    local outside="$TEST_TMP/../not-a-repo-$$"
    mkdir -p "$outside"
    run bash "$GUARD" <<EOF
{"cwd":"$outside","transcript_path":"$TRANSCRIPT","stop_hook_active":false}
EOF
    rm -rf "$outside"
    [ "$status" -eq 0 ]
}

# --- planner timeout and plan cache (#696) -----------------------------------------

@test "a planner timeout says timed out after Ns, not UNREADABLE, and still blocks" {
    loop_invoked
    printf 'import time\ntime.sleep(30)\n' >"$REVIEW_FANOUT_PLANNER"
    REVIEW_FANOUT_CACHE_TTL_MIN=10 REVIEW_FANOUT_PLANNER_TIMEOUT=1 REVIEW_FANOUT_REFRESH_TIMEOUT=1 run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"timed out after 1s"* ]]
    [[ "$output" == *"background refresh is running"* ]]
    [[ "$output" != *"UNREADABLE"* ]]
    wait_refresh_done "$(refresh_lock)"
}

@test "a planner timeout with the cache disabled starts no background refresh" {
    loop_invoked
    printf 'import time\ntime.sleep(30)\n' >"$REVIEW_FANOUT_PLANNER"
    REVIEW_FANOUT_PLANNER_TIMEOUT=1 run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"timed out after 1s"* ]]
    [[ "$output" == *"caching is off"* ]]
    [ ! -e "$REVIEW_FANOUT_CACHE_DIR" ]
}

@test "a cache miss while a refresh runs reports it instead of starting another planner" {
    loop_invoked
    mkdir -p "$REVIEW_FANOUT_CACHE_DIR"
    printf 'import os\nopen(os.environ["RAN"], "w").close()\n' >"$REVIEW_FANOUT_PLANNER"
    RAN="$TEST_TMP/planner_ran"
    export RAN
    # Hold the lock the way a live refresh does: keyed on the cwd and the current heads.
    mkdir "$(refresh_lock)"
    printf '%s\n' "$$" >"$(refresh_lock)/pid"
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"already running"* ]]
    [ ! -e "$RAN" ]
}

@test "a stale refresh lock does not stop the foreground planner" {
    loop_invoked
    printf '%s\n' '{"rung":{"status":"ok"},"dispatchable":[],"excluded":[]}' >"$PLAN"
    mkdir -p "$REVIEW_FANOUT_CACHE_DIR"
    lock="$(refresh_lock)"
    mkdir "$lock"
    touch -d '3 hours ago' "$lock"
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 0 ]
}

@test "a lock whose refresh was killed does not stop the foreground planner" {
    loop_invoked
    printf '%s\n' '{"rung":{"status":"ok"},"dispatchable":[],"excluded":[]}' >"$PLAN"
    mkdir -p "$REVIEW_FANOUT_CACHE_DIR"
    mkdir "$(refresh_lock)"
    sh -c 'echo $$' >"$(refresh_lock)/pid"
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 0 ]
}

@test "a refresh running for superseded heads does not hold up the current heads" {
    loop_invoked
    printf '%s\n' '{"rung":{"status":"ok"},"dispatchable":[],"excluded":[]}' >"$PLAN"
    mkdir -p "$REVIEW_FANOUT_CACHE_DIR"
    mkdir "$(refresh_lock)"
    printf '%s\n' "$$" >"$(refresh_lock)/pid"
    printf '520:bbbb\n' >"$HEADS"
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 0 ]
}

# A planner that outlasts the foreground timeout and prints a valid plan on the refresh's run.
slow_valid_planner() {
    cat >"$REVIEW_FANOUT_PLANNER" <<'STUB'
import os
import sys
import time

time.sleep(2)
extra = os.environ.get("PUSH_DURING_RUN")
if extra:
    with open(os.environ["HEADS"], "w", encoding="utf-8") as handle:
        handle.write(extra)
sys.stdout.write('{"rung":{"status":"ok"},"dispatchable":[],"excluded":[]}')
STUB
}

@test "a finished refresh publishes the plan the next Stop reads" {
    loop_invoked
    slow_valid_planner
    local lock
    lock="$(refresh_lock)"
    REVIEW_FANOUT_CACHE_TTL_MIN=10 REVIEW_FANOUT_PLANNER_TIMEOUT=1 REVIEW_FANOUT_REFRESH_TIMEOUT=30 run_guard
    [ "$status" -eq 2 ]
    wait_refresh_done "$lock"
    printf 'not json at all\n' >"$REVIEW_FANOUT_PLANNER"
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 0 ]
}

@test "a refresh that outlived a push publishes nothing" {
    loop_invoked
    slow_valid_planner
    local lock
    lock="$(refresh_lock)"
    PUSH_DURING_RUN='520:bbbb' REVIEW_FANOUT_CACHE_TTL_MIN=10 REVIEW_FANOUT_PLANNER_TIMEOUT=1 \
        REVIEW_FANOUT_REFRESH_TIMEOUT=30 run_guard
    [ "$status" -eq 2 ]
    wait_refresh_done "$lock"
    [ "$(ls "$REVIEW_FANOUT_CACHE_DIR"/*.json 2>/dev/null | wc -l)" -eq 0 ]
    [ "$(ls -A "$REVIEW_FANOUT_CACHE_DIR" | wc -l)" -eq 0 ]
}

@test "a refresh whose plan has a malformed body is not cached" {
    loop_invoked
    cat >"$REVIEW_FANOUT_PLANNER" <<'STUB'
import time

time.sleep(2)
print('{"rung":{"status":"ok"},"dispatchable":null,"excluded":{}}')
STUB
    local lock
    lock="$(refresh_lock)"
    REVIEW_FANOUT_CACHE_TTL_MIN=10 REVIEW_FANOUT_PLANNER_TIMEOUT=1 REVIEW_FANOUT_REFRESH_TIMEOUT=30 run_guard
    [ "$status" -eq 2 ]
    wait_refresh_done "$lock"
    [ "$(ls "$REVIEW_FANOUT_CACHE_DIR"/*.json 2>/dev/null | wc -l)" -eq 0 ]
}

@test "temp files a killed refresh left behind are swept on the next timeout" {
    loop_invoked
    printf 'import time\ntime.sleep(30)\n' >"$REVIEW_FANOUT_PLANNER"
    mkdir -p "$REVIEW_FANOUT_CACHE_DIR"
    orphan="$REVIEW_FANOUT_CACHE_DIR/$(printf '%s' "$TEST_TMP" | cksum | cut -d' ' -f1).1.json.AbCdEf"
    : >"$orphan"
    touch -d '3 hours ago' "$orphan"
    REVIEW_FANOUT_CACHE_TTL_MIN=10 REVIEW_FANOUT_PLANNER_TIMEOUT=1 REVIEW_FANOUT_REFRESH_TIMEOUT=1 run_guard
    [ "$status" -eq 2 ]
    [ ! -e "$orphan" ]
    wait_refresh_done "$(refresh_lock)"
}

@test "a fresh cached plan is read without running the planner" {
    loop_invoked
    printf '%s\n' '{"rung":{"status":"ok"},"dispatchable":[],"excluded":[]}' >"$PLAN"
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 0 ]
    printf 'not json at all\n' >"$PLAN"
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 0 ]
}

@test "a cached plan older than the TTL is ignored and the planner re-runs" {
    loop_invoked
    printf '%s\n' '{"rung":{"status":"ok"},"dispatchable":[],"excluded":[]}' >"$PLAN"
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 0 ]
    touch -d '30 minutes ago' "$REVIEW_FANOUT_CACHE_DIR"/*.json
    printf 'not json at all\n' >"$PLAN"
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"UNREADABLE"* ]]
}

@test "a head pushed after caching invalidates the cached plan" {
    # The staleness hole a TTL alone leaves: cached "nothing to review", then a push.
    loop_invoked
    printf '%s\n' '{"rung":{"status":"ok"},"dispatchable":[],"excluded":[]}' >"$PLAN"
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 0 ]
    printf '520:bbbb\n' >"$HEADS"
    plan_with_work
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"#520"* ]]
    # The superseded entry is dropped, not left to accumulate.
    [ "$(ls "$REVIEW_FANOUT_CACHE_DIR"/*.json | wc -l)" -eq 1 ]
}

@test "a new open PR invalidates the cached plan" {
    loop_invoked
    printf '%s\n' '{"rung":{"status":"ok"},"dispatchable":[],"excluded":[]}' >"$PLAN"
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 0 ]
    printf '520:aaaa\n521:cccc\n' >"$HEADS"
    printf 'not json at all\n' >"$PLAN"
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"UNREADABLE"* ]]
}

@test "unreadable open-PR heads disable the cache rather than trusting it" {
    loop_invoked
    printf '%s\n' '{"rung":{"status":"ok"},"dispatchable":[],"excluded":[]}' >"$PLAN"
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 0 ]
    printf 'not json at all\n' >"$PLAN"
    GH_STUB_FAIL=1 REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"UNREADABLE"* ]]
}

@test "a plan marked has_unknown_merge_state is used but not cached (#1019)" {
    loop_invoked
    printf '%s\n' '{"rung":{"status":"ok"},"dispatchable":[],"excluded":[],"has_unknown_merge_state":true}' >"$PLAN"
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 0 ]
    [ -z "$(ls -A "$REVIEW_FANOUT_CACHE_DIR" 2>/dev/null)" ]
    # The next run re-plans instead of reading a cached copy.
    printf 'not json at all\n' >"$PLAN"
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"UNREADABLE"* ]]
}

@test "a plan with rung.status unknown is used but not cached (#1084)" {
    loop_invoked
    # Positive control: caching is live in this harness, so the empty-dir check below is not vacuous.
    printf '%s\n' '{"rung":{"status":"ok"},"dispatchable":[],"excluded":[]}' >"$PLAN"
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 0 ]
    [ "$(ls "$REVIEW_FANOUT_CACHE_DIR"/*.json 2>/dev/null | wc -l)" -eq 1 ]
    rm -f "$REVIEW_FANOUT_CACHE_DIR"/*.json
    printf '%s\n' '{"rung":{"status":"unknown","reason":"probe timed out"},"dispatchable":[],"excluded":[]}' >"$PLAN"
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"UNKNOWN"* ]]
    [ "$(ls "$REVIEW_FANOUT_CACHE_DIR"/*.json 2>/dev/null | wc -l)" -eq 0 ]
    # The probe recovers: the second Stop re-plans and must not replay the blind verdict.
    printf '%s\n' '{"rung":{"status":"ok"},"dispatchable":[],"excluded":[]}' >"$PLAN"
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 0 ]
    [ "$(ls "$REVIEW_FANOUT_CACHE_DIR"/*.json 2>/dev/null | wc -l)" -eq 1 ]
}

@test "a refresh whose plan has rung.status ok is cached (#1084 control)" {
    loop_invoked
    cat >"$REVIEW_FANOUT_PLANNER" <<'STUB'
import time

time.sleep(2)
print('{"rung":{"status":"ok"},"dispatchable":[],"excluded":[]}')
STUB
    local lock
    lock="$(refresh_lock)"
    REVIEW_FANOUT_CACHE_TTL_MIN=10 REVIEW_FANOUT_PLANNER_TIMEOUT=1 REVIEW_FANOUT_REFRESH_TIMEOUT=30 run_guard
    wait_refresh_done "$lock"
    [ "$(ls "$REVIEW_FANOUT_CACHE_DIR"/*.json 2>/dev/null | wc -l)" -eq 1 ]
}

@test "a refresh whose plan has rung.status unknown is not cached (#1084)" {
    loop_invoked
    cat >"$REVIEW_FANOUT_PLANNER" <<'STUB'
import time

time.sleep(2)
print('{"rung":{"status":"unknown"},"dispatchable":[],"excluded":[]}')
STUB
    local lock
    lock="$(refresh_lock)"
    REVIEW_FANOUT_CACHE_TTL_MIN=10 REVIEW_FANOUT_PLANNER_TIMEOUT=1 REVIEW_FANOUT_REFRESH_TIMEOUT=30 run_guard
    [ "$status" -eq 2 ]
    wait_refresh_done "$lock"
    [ "$(ls "$REVIEW_FANOUT_CACHE_DIR"/*.json 2>/dev/null | wc -l)" -eq 0 ]
}

@test "UNKNOWN then DIRTY on the same head: the second run excludes the PR (#1019)" {
    loop_invoked
    # Run 1: #530 reads UNKNOWN, so the planner still dispatches it and marks the plan.
    cat >"$PLAN" <<'EOF'
{"rung":{"status":"ok"},"has_unknown_merge_state":true,
 "dispatchable":[{"pr":520,"head":"aaaa","checks":{}},{"pr":530,"head":"bbbb","checks":{}}],
 "excluded":[]}
EOF
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"530"* ]]
    # Run 2: same head SHAs, #530 settled to DIRTY; an unmarked plan excludes it.
    cat >"$PLAN" <<'EOF'
{"rung":{"status":"ok"},"has_unknown_merge_state":false,
 "dispatchable":[{"pr":520,"head":"aaaa","checks":{}}],
 "excluded":[{"pr":530,"reason":"merge conflict (mergeStateStatus DIRTY)"}]}
EOF
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"#530  merge conflict"* ]]
}

@test "a published cache entry is whole JSON and leaves no temp file behind" {
    loop_invoked
    plan_with_work
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 2 ]
    jq -e '.dispatchable | length == 1' "$REVIEW_FANOUT_CACHE_DIR"/*.json
    [ "$(ls -A "$REVIEW_FANOUT_CACHE_DIR" | wc -l)" -eq 1 ]
}

# --- but NEVER open about its own blindness ----------------------------------------

@test "blocks on an unreadable plan rather than reading it as nothing to do" {
    loop_invoked
    printf 'not json at all\n' >"$PLAN"
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"UNREADABLE"* ]]
}

@test "blocks on a plan whose keys are present but malformed" {
    # Both keys exist, the object formats to nothing, and a key-only check would exit 0 here
    # as a false "no PR needs a reviewer".
    loop_invoked
    printf '%s\n' '{"rung":{"status":"ok"},"dispatchable":null,"excluded":{}}' >"$PLAN"
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"UNREADABLE"* ]]
}

@test "blocks on an exclusion carrying no reason" {
    # An exclusion with an empty reason IS the silent skip this hook exists to refuse.
    loop_invoked
    printf '%s\n' '{"rung":{"status":"ok"},"dispatchable":[],"excluded":[{"pr":453,"reason":""}]}' >"$PLAN"
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"UNREADABLE"* ]]
}

@test "blocks when the reviewer rung status is unknown" {
    loop_invoked
    printf '%s\n' '{"rung":{"status":"unknown"},"dispatchable":[],"excluded":[{"pr":453,"reason":"reviewer rung UNKNOWN"}]}' >"$PLAN"
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"rung UNKNOWN"* ]]
}

unknown_plan() {
    printf '{"rung":{"status":"unknown","reason":"%s","reason_key":"%s"},"dispatchable":[],"excluded":[{"pr":453,"reason":"reviewer rung UNKNOWN"}]}\n' "$1" "$2" >"$PLAN"
}

@test "unknown rung names the planner's reason in the block (#873)" {
    loop_invoked
    unknown_plan "probe timed out after 120s" timeout
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"Reason: probe timed out after 120s"* ]]
}

@test "a persistent unknown rung blocks once, then is announced once, then quiet (#873)" {
    loop_invoked
    unknown_plan "probe timed out after 120s" timeout
    run_guard
    [ "$status" -eq 2 ]
    run_guard
    # 1, never 2: surfaced, but the stop is not blocked.
    [ "$status" -eq 1 ]
    [[ "$output" == *"still UNKNOWN"*"probe timed out after 120s"* ]]
    run_guard
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "a NEW unknown-rung reason re-arms the block (#873)" {
    loop_invoked
    unknown_plan "probe timed out after 120s" timeout
    run_guard
    [ "$status" -eq 2 ]
    run_guard
    [ "$status" -eq 1 ]
    unknown_plan "probe exited 3: jq missing" exit-3
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"probe exited 3: jq missing"* ]]
}

@test "an unknown rung blocks again in a DIFFERENT session (#873)" {
    loop_invoked
    unknown_plan "probe timed out after 120s" timeout
    run_guard false session-one
    [ "$status" -eq 2 ]
    run_guard false session-two
    [ "$status" -eq 2 ]
}

@test "rung none ANNOUNCES and does not block, naming what was not evaluated" {
    # ⚠️ EXPECTATION CORRECTED (was: asserts exit 0, silent pass). The original
    # expectation was provably wrong, not merely different: it conflated "every PR carries
    # its own named reason" (the planner ran and judged each PR — legitimately passes) with
    # "no rung resolved" (the mechanism that produces those reasons was never available, so
    # nothing was judged at all). A silent pass there asserts "nothing needed asking" when
    # the honest statement is "I could not tell" — the same shape as an empty `conclusion`
    # read as "failing". Blocking is equally wrong: nobody should be unable to end a turn
    # for not having signed into qwen or codex. Announce once, exit non-zero-but-not-2.
    loop_invoked
    printf '%s\n' '{"rung":{"status":"none"},"dispatchable":[],"excluded":[{"pr":453,"reason":"no reviewer rung is assignable"}]}' >"$PLAN"
    run_guard
    # 1, never 2: surfaced to the operator, but the stop is NOT blocked.
    [ "$status" -eq 1 ]
    # "not evaluated" is the load-bearing half — "no rung resolved" alone reads like a shrug.
    [[ "$output" == *"NOT evaluated"* ]]
    [[ "$output" == *"qwen/codex"* ]]
}

@test "rung none is announced ONCE per session, then quiet" {
    # A notice repeated every turn is noise, and noise is how a gate gets disabled — the
    # same once-per-session contract announce_no_planner already set.
    loop_invoked
    printf '%s\n' '{"rung":{"status":"none"},"dispatchable":[],"excluded":[{"pr":453,"reason":"no reviewer rung is assignable"}]}' >"$PLAN"
    run_guard
    [ "$status" -eq 1 ]
    run_guard
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "rung none announces again for a DIFFERENT session" {
    # Keyed on session_id, so a fresh session is told once too rather than inheriting
    # another session's marker and never hearing it at all.
    loop_invoked
    printf '%s\n' '{"rung":{"status":"none"},"dispatchable":[],"excluded":[{"pr":453,"reason":"no reviewer rung is assignable"}]}' >"$PLAN"
    run_guard false session-one
    [ "$status" -eq 1 ]
    run_guard false session-two
    [ "$status" -eq 1 ]
}

@test "rung none never blocks even when PRs would otherwise be dispatchable" {
    # A planner that reports `none` should not produce a dispatchable list, but if a future
    # change ever let it, the rung verdict must still win: dispatching a reviewer with no
    # runtime to review with is worse than announcing.
    loop_invoked
    cat >"$PLAN" <<'EOF'
{"rung":{"status":"none"},"dispatchable":[{"pr":520,"head":"e1319925","checks":{"failing":[],"running":[],"ambiguous":[]}}],"excluded":[]}
EOF
    run_guard
    [ "$status" -eq 1 ]
    [[ "$output" == *"NOT evaluated"* ]]
}

@test "blocks on a rung status the hook has not been taught, naming the value" {
    # The planner's contract could grow a value (gate_pr_thread_state grew `unreviewed` in
    # #520). An unrecognised value must be loud, never fall through a missing else arm.
    loop_invoked
    printf '%s\n' '{"rung":{"status":"degraded"},"dispatchable":[],"excluded":[]}' >"$PLAN"
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"degraded"* ]]
}

@test "blocks when the planner is missing rather than passing quietly" {
    loop_invoked
    REVIEW_FANOUT_PLANNER="$TEST_TMP/absent.py"
    export REVIEW_FANOUT_PLANNER
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"no review fan-out planner"* ]]
}

@test "the block message surfaces the ladder tag so the reader routes it without asking" {
    loop_invoked
    cat >"$PLAN" <<'EOF'
{"rung":{"status":"ok","runtime":"qwen","model":"qwen3-coder-plus","signal":"configured-default"},
 "dispatchable":[{"pr":620,"head":"e1319925c49d","checks":{},"ladder":"bot-skipped"},
                 {"pr":621,"head":"abcdef0123456","checks":{},"ladder":null}],
 "excluded":[]}
EOF
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"#620"*"[ladder: bot-skipped]"*"run_fallback_review"* ]]
    [[ "$output" != *"#621"*"[ladder:"* ]]
}

# --- dotfiles-linux-dev#646: serial drain ------------------------------------------

plan_serial() {
    cat >"$PLAN" <<'PLAN_EOF'
{"rung":{"status":"ok","runtime":"qwen","model":"qwen3-coder-plus","signal":"configured-default"},
 "serial":true,
 "dispatchable":[{"pr":520,"head":"e1319925c49d","checks":{}}],
 "excluded":[{"pr":521,"reason":"serial drain: #520 is next in the queue"}]}
PLAN_EOF
}

@test "a serial plan blocks with the one queue head and says it is a serial drain" {
    loop_invoked
    plan_serial
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"Serial drain"* ]]
    [[ "$output" == *"#520"* ]]
    [[ "$output" == *"#521  serial drain"* ]]
}

@test "a plan's merge-ready PRs are listed as update-and-merge work, never as review work (#705)" {
    loop_invoked
    cat >"$PLAN" <<'PLAN_EOF'
{"rung":{"status":"ok","runtime":"qwen","model":"qwen3-coder-plus","signal":"configured-default"},
 "serial":true,
 "merge_ready":[{"pr":675,"head":"0bd6d5cc1234","base":"main"}],
 "dispatchable":[{"pr":520,"head":"e1319925c49d","checks":{}}],
 "excluded":[]}
PLAN_EOF
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"Merge-ready"*"#675  head 0bd6d5cc"* ]]
}

@test "a plan with only merge-ready PRs does not block: they need no reviewer (#705)" {
    loop_invoked
    cat >"$PLAN" <<'PLAN_EOF'
{"rung":{"status":"ok","runtime":"qwen","model":"qwen3-coder-plus","signal":"configured-default"},
 "serial":true,
 "merge_ready":[{"pr":675,"head":"0bd6d5cc1234","base":"main"}],
 "dispatchable":[],
 "excluded":[]}
PLAN_EOF
    run_guard
    [ "$status" -eq 0 ]
}

@test "a serial plan with the queue head's review agent in flight passes" {
    loop_invoked
    plan_serial
    agent_dispatched toolu_1 review-pr-520
    run_guard
    [ "$status" -eq 0 ]
}

@test "a non-serial plan carries no serial-drain note" {
    loop_invoked
    plan_with_work
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" != *"Serial drain"* ]]
}

# --- review findings on #820 ---------------------------------------------------------------

@test "a failed SendMessage delivery leaves the agent FAILED, a RESCUE case (#818)" {
    loop_invoked
    async_agent a1 "issue-872" "a8ed35a93de8c79d5"
    agent_notification a1 failed a8ed35a93de8c79d5
    jq -cn '{message: {content: [{type: "tool_use", name: "SendMessage", id: "sm1", input: {to: "a8ed35a93de8c79d5", summary: "resume", message: "go"}}]}}' >>"$TRANSCRIPT"
    jq -cn '{message: {content: [{type: "tool_result", tool_use_id: "sm1", is_error: true, content: [{type: "text", text: "delivery failed"}]}]}}' >>"$TRANSCRIPT"
    plan_with_work
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"RESCUE case"* ]]
}

@test "a resume completion with no task-id settles the agent through the SendMessage tool-use id (#818)" {
    loop_invoked
    async_agent a1 "issue-872" "a8ed35a93de8c79d5"
    agent_notification a1 failed a8ed35a93de8c79d5
    send_message sm1 a8ed35a93de8c79d5
    printf '%s\n' '{"content":"<task-notification><tool-use-id>sm1</tool-use-id><status>completed</status></task-notification>"}' >>"$TRANSCRIPT"
    plan_with_work
    run_guard
    [[ "$output" != *"RESCUE case"* ]]
    [[ "$output" != *"Agents in flight"* ]]
}

plan_two_prs() {
    jq -n '{rung: {status: "ok", runtime: "qwen", model: "m", signal: "s"},
        dispatchable: [{pr: 520, head: "e1319925c49d", checks: {}}, {pr: 521, head: "f2420a36d5ae", checks: {}}],
        excluded: []}' >"$PLAN"
}

@test "a review running for one PR does not cover another dispatchable PR (#965)" {
    loop_invoked
    agent_dispatched a1 "review-pr-520"
    plan_two_prs
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"#521"* ]]
    [[ "$output" != *"#520  head"* ]]
}

@test "every dispatchable PR with its own review dispatch passes (#965)" {
    loop_invoked
    agent_dispatched a1 "review-pr-520"
    agent_dispatched a2 "review-pr-521"
    plan_two_prs
    run_guard
    [ "$status" -eq 0 ]
}

plan_dirty_head_then_next() {
    jq -n --argjson drain "$1" '{rung: {status: "ok", runtime: "qwen", model: "m", signal: "s"},
        serial: true, drain: $drain,
        dispatchable: [{pr: 521, base: "main", head: "f2420a36d5ae", checks: {}}],
        excluded: [{pr: 520, base: "main", dirty: true, reason: "merge conflict (mergeStateStatus DIRTY)"}]}' >"$PLAN"
}

@test "a review agent on a DIRTY queue head holds the serial drain (#1218)" {
    loop_invoked
    agent_dispatched a1 "review-pr-520"
    plan_dirty_head_then_next true
    run_guard
    [ "$status" -eq 0 ]
}

@test "without an agent on the DIRTY head the next PR is still named (#1218)" {
    loop_invoked
    plan_dirty_head_then_next true
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"#521"* ]]
}

@test "a DIRTY head under review does not hold a gate that carries reviews forward (#1218)" {
    loop_invoked
    agent_dispatched a1 "review-pr-520"
    plan_dirty_head_then_next false
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"#521"* ]]
}

@test "a base branch moving invalidates the cached plan though no head moved (#1218)" {
    local pulls="$TEST_TMP/pulls.json" tip="$TEST_TMP/tip"
    printf '[{"number":520,"head":{"sha":"aaaa"},"updated_at":"2026-11-22T10:00:00Z","base":{"ref":"main"}}]\n' >"$pulls"
    printf 'base1\n' >"$tip"
    cat >"$TEST_TMP/bin/gh" <<STUB
#!/bin/sh
case "\$*" in
*git/ref/heads/main*) cat "$tip"; exit 0 ;;
esac
while [ \$# -gt 0 ]; do
    [ "\$1" = "--jq" ] && { jq -r "\$2" "$pulls"; exit 0; }
    shift
done
exit 1
STUB
    loop_invoked
    plan_with_work
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 2 ]
    printf '%s\n' '{"rung":{"status":"ok"},"dispatchable":[],"excluded":[]}' >"$PLAN"
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 2 ]
    printf 'base2\n' >"$tip"
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 0 ]
}

@test "a review running and an unreadable plan still fails open (#965)" {
    loop_invoked
    agent_dispatched a1 "review-pr-520"
    echo 'not json' >"$PLAN"
    run_guard
    [ "$status" -eq 0 ]
}

@test "default planner timeout exceeds the planner rung budget (#877)" {
    run bash -c "grep -oP 'REVIEW_FANOUT_PLANNER_TIMEOUT:-\K[0-9]+' '$GUARD'"
    [ "$status" -eq 0 ]
    [ "$output" -gt 120 ]
}

@test "a cached plan is not reused past a pending-ask deadline (#1123)" {
    local pulls="$TEST_TMP/pulls.json"
    printf '[{"number":520,"head":{"sha":"aaaa"},"updated_at":"2026-11-22T10:00:00Z"}]\n' >"$pulls"
    cat >"$TEST_TMP/bin/gh" <<STUB
#!/bin/sh
while [ \$# -gt 0 ]; do
    [ "\$1" = "--jq" ] && { jq -r "\$2" "$pulls"; exit 0; }
    shift
done
exit 1
STUB
    loop_invoked
    plan_with_work
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 2 ]
    # Overwrite the cached plan with an expired pending exclusion; the planner (PLAN) still has work.
    printf '%s\n' '{"rung":{"status":"ok"},"dispatchable":[],"excluded":[{"pr":520,"reason":"primary review requested x — verdict pending","pending_until":"2000-01-01T00:00:00Z"}]}' >"$TEST_TMP/cached.json"
    cp "$TEST_TMP/cached.json" "$REVIEW_FANOUT_CACHE_DIR"/*.json
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"#520"* ]]
    # The re-plan replaced the rejected cache: the next Stop reuses it instead of re-planning.
    printf '%s\n' '{"rung":{"status":"ok"},"dispatchable":[],"excluded":[]}' >"$PLAN"
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 2 ]
}

@test "a review landing on an unchanged head invalidates the cached plan (#1115)" {
    # A ladder review posted on the current head leaves the head SHA alone, but bumps the PR's
    # updated_at; the key must see it. This stub runs the real --jq filter over a REST-shaped
    # fixture, which the plain $HEADS stub cannot: it would pass without any fix.
    local pulls="$TEST_TMP/pulls.json"
    printf '[{"number":520,"head":{"sha":"aaaa"},"updated_at":"2026-11-22T10:00:00Z"}]\n' >"$pulls"
    cat >"$TEST_TMP/bin/gh" <<STUB
#!/bin/sh
while [ \$# -gt 0 ]; do
    [ "\$1" = "--jq" ] && { jq -r "\$2" "$pulls"; exit 0; }
    shift
done
exit 1
STUB
    loop_invoked
    plan_with_work
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"#520"* ]]
    # Positive control: nothing moved, so the cached plan must be served (proves run 1 cached).
    printf '%s\n' '{"rung":{"status":"ok"},"dispatchable":[],"excluded":[]}' >"$PLAN"
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 2 ]
    # The review lands: head unchanged, PR activity timestamp moved, plan now covers it.
    printf '[{"number":520,"head":{"sha":"aaaa"},"updated_at":"2026-11-22T10:01:00Z"}]\n' >"$pulls"
    REVIEW_FANOUT_CACHE_TTL_MIN=10 run_guard
    [ "$status" -eq 0 ]
}

# --- the repo judged is the one the loop ran for, not the cwd (dotfiles-linux-dev#1125) -----------

# other_repo NAME -> a second checkout under DEV_LOOP_REPOS_ROOT. The payload's cwd stays in the
# first repo (TEST_TMP): the orchestrator having moved away from the loop's repo to read something.
other_repo() {
    export DEV_LOOP_REPOS_ROOT="$TEST_TMP/repos"
    mkdir -p "$DEV_LOOP_REPOS_ROOT/$1"
    /usr/bin/git -C "$DEV_LOOP_REPOS_ROOT/$1" init -q -b main
    /usr/bin/git -C "$DEV_LOOP_REPOS_ROOT/$1" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
}

# slash_dev_loop ARGS -> a `/dev-loop ARGS` slash-command record.
slash_dev_loop() {
    jq -nc --arg a "$1" '{type: "user", message: {content:
        ("<command-message>dev-loop</command-message>\n<command-name>/dev-loop</command-name>\n<command-args>" + $a + "</command-args>")}}' \
        >>"$TRANSCRIPT"
}

# planner_per_repo -> a planner whose answer depends on the repo it runs in: alpha has PR 111
# needing a reviewer, anything else PR 222.
planner_per_repo() {
    cat >"$REVIEW_FANOUT_PLANNER" <<'PY'
import os
pr = 111 if os.path.basename(os.getcwd()) == "alpha" else 222
print('{"rung":{"status":"ok","runtime":"qwen","model":"m"},"dispatchable":[{"pr":%d,"head":"abcdef0123"}],"excluded":[]}' % pr)
PY
}

@test "judges the repo named by /dev-loop, not the repo the orchestrator moved into" {
    other_repo alpha
    slash_dev_loop alpha
    planner_per_repo
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"#111"* ]]
    [[ "$output" != *"#222"* ]]
    [[ "$output" == *"repo judged: $DEV_LOOP_REPOS_ROOT/alpha (from the /dev-loop invocation"* ]]
}

@test "a bare /dev-loop falls back to the cwd and the message says so" {
    other_repo alpha
    slash_dev_loop ""
    planner_per_repo
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"#222"* ]]
    [[ "$output" == *"repo judged: $TEST_TMP (cwd fallback: the last /dev-loop invocation named no repo)"* ]]
}

@test "a named path that is no git checkout is UNKNOWN, never a pass on the cwd repo" {
    other_repo alpha
    slash_dev_loop "$TEST_TMP/no-such-repo"
    planner_per_repo
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"UNKNOWN"* ]]
    [[ "$output" != *"#222"* ]]
}

# --- a background run_ladder_review.sh counts as a review in flight (#1188) ---------------

# The guard reads each job's working directory from $REVIEW_FANOUT_PROC_DIR/<pid>/cwd and judges
# it only when that checkout's origin is the loop repo's own (a job in another repo is not ours).
# ps_line PID ARGS — one line of the stubbed process list.
ps_line() {
    printf '%s %s\n' "$1" "$2" >>"$PS_FIXTURE"
}

# proc_cwd PID DIR — the stubbed /proc/<pid>/cwd of that process.
proc_cwd() {
    REVIEW_FANOUT_PROC_DIR="$TEST_TMP/proc"
    export REVIEW_FANOUT_PROC_DIR
    mkdir -p "$REVIEW_FANOUT_PROC_DIR/$1"
    ln -sfn "$2" "$REVIEW_FANOUT_PROC_DIR/$1/cwd"
}

# set_origin DIR URL — give a checkout an origin remote.
set_origin() {
    /usr/bin/git -C "$1" remote remove origin 2>/dev/null || true
    /usr/bin/git -C "$1" remote add origin "$2"
}

# ladder_job PID PR [CWD] — a `bash .../run_ladder_review.sh PR` process working in CWD (the loop
# repo by default); CWD `-` means its cwd is unreadable.
ladder_job() {
    ps_line "$1" "bash /home/u/.claude/hooks/run_ladder_review.sh $2"
    [ "${3:-$TEST_TMP}" = "-" ] || proc_cwd "$1" "${3:-$TEST_TMP}"
}

@test "a live background run_ladder_review.sh for the PR in this repo covers it (#1188)" {
    loop_invoked
    plan_with_work
    set_origin "$TEST_TMP" "https://github.com/o/loop.git"
    ladder_job 4001 520
    run_guard
    [ "$status" -eq 0 ]
}

@test "a directly executed run_ladder_review.sh for the PR covers it (#1188)" {
    loop_invoked
    plan_with_work
    set_origin "$TEST_TMP" "git@github.com:o/loop.git"
    ps_line 4001 "/home/u/.claude/hooks/run_ladder_review.sh 520"
    proc_cwd 4001 "$TEST_TMP"
    run_guard
    [ "$status" -eq 0 ]
}

@test "ladder jobs for PRs whose number is a prefix or extension do not cover it (#1188)" {
    loop_invoked
    plan_with_work
    set_origin "$TEST_TMP" "https://github.com/o/loop.git"
    ladder_job 4001 52
    ladder_job 4002 5200
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"#520"* ]]
}

@test "a process merely mentioning run_ladder_review.sh and a PR does not cover it (#1188)" {
    loop_invoked
    plan_with_work
    set_origin "$TEST_TMP" "https://github.com/o/loop.git"
    ps_line 4001 "grep run_ladder_review.sh 520"
    ps_line 4002 "vim /home/u/.claude/hooks/run_ladder_review.sh 520"
    proc_cwd 4001 "$TEST_TMP"
    proc_cwd 4002 "$TEST_TMP"
    run_guard
    [ "$status" -eq 2 ]
}

@test "a ladder job running in ANOTHER repo checkout does not cover this repo PR (#1188)" {
    loop_invoked
    plan_with_work
    set_origin "$TEST_TMP" "https://github.com/o/loop.git"
    mkdir "$TEST_TMP/other"
    /usr/bin/git init -q "$TEST_TMP/other"
    set_origin "$TEST_TMP/other" "https://github.com/o/other.git"
    ladder_job 4001 520 "$TEST_TMP/other"
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"#520"* ]]
}

@test "a ladder job whose cwd is unreadable is not counted (#1188)" {
    loop_invoked
    plan_with_work
    set_origin "$TEST_TMP" "https://github.com/o/loop.git"
    ladder_job 4001 520 -
    run_guard
    [ "$status" -eq 2 ]
}

@test "a ladder job in a checkout with no origin is not counted (#1188)" {
    loop_invoked
    plan_with_work
    set_origin "$TEST_TMP" "https://github.com/o/loop.git"
    mkdir "$TEST_TMP/noorigin"
    /usr/bin/git init -q "$TEST_TMP/noorigin"
    ladder_job 4001 520 "$TEST_TMP/noorigin"
    run_guard
    [ "$status" -eq 2 ]
}

@test "when the loop repo has no readable origin no ladder job is counted (#1188)" {
    loop_invoked
    plan_with_work
    /usr/bin/git -C "$TEST_TMP" remote remove origin
    ladder_job 4001 520
    run_guard
    [ "$status" -eq 2 ]
}

# --- agents whose issue is closed drop out (#1188) ----------------------------------------

@test "a FAILED agent whose issue is closed is not listed as RESCUE (#1188)" {
    loop_invoked
    async_agent a1 "issue-1177-matcher-message-shapes" "a8ed35a93de8c79d5"
    agent_notification a1 failed a8ed35a93de8c79d5
    plan_with_work
    printf 'closed completed\n' >"$ISSUE_STATE_FILE"
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" != *"RESCUE case"* ]]
    [[ "$output" != *"issue-1177"* ]]
}

@test "a FAILED agent whose issue was closed as not planned stays RESCUE (#1188)" {
    loop_invoked
    async_agent a1 "issue-1177-matcher-message-shapes" "a8ed35a93de8c79d5"
    agent_notification a1 failed a8ed35a93de8c79d5
    plan_with_work
    printf 'closed not_planned\n' >"$ISSUE_STATE_FILE"
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"RESCUE case"* ]]
    [[ "$output" == *"issue-1177"* ]]
}

@test "a closed issue with no recorded reason keeps the agent listed (#1188)" {
    loop_invoked
    async_agent a1 "issue-1177-matcher-message-shapes" "a8ed35a93de8c79d5"
    agent_notification a1 failed a8ed35a93de8c79d5
    plan_with_work
    printf 'closed\n' >"$ISSUE_STATE_FILE"
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"issue-1177"* ]]
}

@test "a failing issue-state read keeps the agent listed (#1188)" {
    loop_invoked
    agent_dispatched a1 "issue-1143-gate-bypass-guard"
    plan_with_work
    printf 'closed completed\n' >"$ISSUE_STATE_FILE"
    printf '#!/bin/sh\ncase "$*" in *issues/[0-9]*) exit 1;; esac\ncat "$HEADS"\n' >"$TEST_TMP/bin/gh"
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"issue-1143"* ]]
}

@test "one issue named by agents in both lists costs one gh read (#1188)" {
    loop_invoked
    async_agent a1 "issue-1143-first" "a8ed35a93de8c79d5"
    agent_notification a1 failed a8ed35a93de8c79d5
    agent_dispatched a2 "issue-1143-second"
    plan_with_work
    printf 'closed completed\n' >"$ISSUE_STATE_FILE"
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" != *"issue-1143"* ]]
    [ "$(grep -c 'issues/1143' "$ISSUE_CALLS")" -eq 1 ]
}

@test "a ladder job joins review agents already in flight without fusing PR numbers (#1188)" {
    loop_invoked
    agent_dispatched a1 "review-pr-519"
    cat >"$PLAN" <<'EOF'
{"rung":{"status":"ok","runtime":"qwen","model":"m","signal":"s"},
 "dispatchable":[{"pr":519,"head":"aaaa1111"},{"pr":520,"head":"bbbb2222"}],
 "excluded":[]}
EOF
    set_origin "$TEST_TMP" "https://github.com/o/loop.git"
    ladder_job 4001 520
    run_guard
    [ "$status" -eq 0 ]
}

@test "an in-flight agent whose issue is closed is not listed (#1188)" {
    loop_invoked
    agent_dispatched a1 "issue-1143-gate-bypass-guard"
    plan_with_work
    printf 'closed completed\n' >"$ISSUE_STATE_FILE"
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" != *"issue-1143"* ]]
}

@test "an unreadable issue state keeps the agent listed (#1188)" {
    loop_invoked
    agent_dispatched a1 "issue-1143-gate-bypass-guard"
    plan_with_work
    printf 'garbage\n' >"$ISSUE_STATE_FILE"
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"issue-1143"* ]]
}

# --- REST reads name the loop repo from its origin, never gh's default (#1191) ----------------

@test "an issue read names owner/repo from the loop repo origin, not gh placeholders (#1191)" {
    loop_invoked
    agent_dispatched a1 "issue-1143-gate-bypass-guard"
    plan_with_work
    printf 'closed completed\n' >"$ISSUE_STATE_FILE"
    run_guard
    [ "$status" -eq 2 ]
    grep -q 'repos/o/loop/issues/1143' "$ISSUE_CALLS"
    run grep -F '{owner}' "$ISSUE_CALLS"
    [ "$status" -ne 0 ]
}

@test "a second remote does not move the reads off origin (#1191)" {
    loop_invoked
    agent_dispatched a1 "issue-1143-gate-bypass-guard"
    plan_with_work
    printf 'closed completed\n' >"$ISSUE_STATE_FILE"
    /usr/bin/git -C "$TEST_TMP" remote add upstream "https://github.com/o/fork.git"
    run_guard
    grep -q 'repos/o/loop/issues/1143' "$ISSUE_CALLS"
    run grep -F 'o/fork' "$ISSUE_CALLS"
    [ "$status" -ne 0 ]
}

@test "the open-PR reads name owner/repo from the loop repo origin (#1191)" {
    printf '520:aaaa\n777:bbbb\n' >"$HEADS"
    loop_invoked
    agent_dispatched a1 "review-pr-777"
    agent_result a1 "Async agent launched successfully, id=a1"
    task_notification a1 failed
    plan_with_work
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"review-pr-777"* ]]
    grep -q 'repos/o/loop/pulls' "$PR_CALLS"
    run grep -F '{owner}' "$PR_CALLS"
    [ "$status" -ne 0 ]
}

@test "no readable origin: a closed issue is not trusted and no issue read is made (#1191)" {
    loop_invoked
    agent_dispatched a1 "issue-1143-gate-bypass-guard"
    plan_with_work
    printf 'closed completed\n' >"$ISSUE_STATE_FILE"
    /usr/bin/git -C "$TEST_TMP" remote remove origin
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"issue-1143"* ]]
    [ ! -s "$ISSUE_CALLS" ]
}

@test "an origin outside github.com lists the agent and makes no read (#1191)" {
    loop_invoked
    agent_dispatched a1 "issue-1143-gate-bypass-guard"
    plan_with_work
    printf 'closed completed\n' >"$ISSUE_STATE_FILE"
    set_origin "$TEST_TMP" "https://gitlab.com/o/loop.git"
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"issue-1143"* ]]
    [ ! -s "$ISSUE_CALLS" ]
}

@test "no readable origin: a failed review agent stays listed and no PR read is made (#1191)" {
    # 777 is NOT in the open list, so with a readable origin the agent would be dropped (#1037).
    printf '520:aaaa\n' >"$HEADS"
    loop_invoked
    agent_dispatched a1 "review-pr-777"
    agent_result a1 "Async agent launched successfully, id=a1"
    task_notification a1 failed
    plan_with_work
    /usr/bin/git -C "$TEST_TMP" remote remove origin
    run_guard
    [ "$status" -eq 2 ]
    [[ "$output" == *"review-pr-777"* ]]
    run grep -q 'pulls' "$PR_CALLS"
    [ "$status" -ne 0 ]
}

# --- the serial issue reads share one deadline (#1191) -----------------------------------------

@test "once the issue-read deadline is spent the remaining issues count as not closed (#1191)" {
    # Sleep 3s per read, budget 5s: the first read (cap 4-5s) finishes and drops its agent; the
    # second is cut off by its cap of what is left (1-2s); the third is cut off or skipped. Every
    # path past the first lists the agent, and the whole run stays well under 3 full reads.
    loop_invoked
    agent_dispatched a1 "issue-1001-first"
    agent_dispatched a2 "issue-1002-second"
    agent_dispatched a3 "issue-1003-third"
    plan_with_work
    printf 'closed completed\n' >"$ISSUE_STATE_FILE"
    export GH_STUB_ISSUE_SLEEP=3 REVIEW_FANOUT_ISSUE_READ_BUDGET=5
    started="$(date +%s)"
    run_guard
    elapsed=$(($(date +%s) - started))
    [ "$status" -eq 2 ]
    [[ "$output" != *"issue-1001"* ]]
    [[ "$output" == *"issue-1002"* ]]
    [[ "$output" == *"issue-1003"* ]]
    [ "$elapsed" -le 8 ]
}

@test "a budget with a leading zero is read as decimal, not octal (#1191)" {
    loop_invoked
    agent_dispatched a1 "issue-1143-gate-bypass-guard"
    plan_with_work
    printf 'closed completed\n' >"$ISSUE_STATE_FILE"
    REVIEW_FANOUT_ISSUE_READ_BUDGET=08 run_guard
    [ "$status" -eq 2 ]
    [[ "$output" != *"issue-1143"* ]]
    grep -q 'repos/o/loop/issues/1143' "$ISSUE_CALLS"
}

@test "within the deadline every issue is still read (#1191 control)" {
    loop_invoked
    agent_dispatched a1 "issue-1001-first"
    agent_dispatched a2 "issue-1002-second"
    plan_with_work
    printf 'closed completed\n' >"$ISSUE_STATE_FILE"
    REVIEW_FANOUT_ISSUE_READ_BUDGET=30 run_guard
    [ "$status" -eq 2 ]
    [[ "$output" != *"issue-1001"* ]]
    [[ "$output" != *"issue-1002"* ]]
    [ "$(wc -l <"$ISSUE_CALLS")" -eq 2 ]
}

@test "a non-numeric issue-read budget falls back to the default (#1191)" {
    loop_invoked
    agent_dispatched a1 "issue-1143-gate-bypass-guard"
    plan_with_work
    printf 'closed completed\n' >"$ISSUE_STATE_FILE"
    REVIEW_FANOUT_ISSUE_READ_BUDGET=soon run_guard
    [ "$status" -eq 2 ]
    [[ "$output" != *"issue-1143"* ]]
}
