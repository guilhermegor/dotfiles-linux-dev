#!/usr/bin/env bats
#
# Unit tests for ai_clients/claude/hooks/dispatch_free_surface_guard.sh
# (dotfiles-linux-dev#396, rewritten for the coverage rule in #405)
#
# Strategy: the PLANNER is stubbed, not `gh`. The guard no longer computes the candidate set
# itself — it reads lib/dispatch_plan.py's plan, which has its own suite
# (tests/dispatch_plan.bats) covering the gh surface underneath. Stubbing the planner is the
# same seam tests/round_dispatch_guard.bats already uses for the same file, and it keeps these
# tests about the one thing this hook decides: given a plan, what is still uncovered.
#
# `gh` IS stubbed, but only to fail loudly: the guard must make zero gh calls of its own now
# that the plan is its input (a per-agent gate read is what exhausted the shared API quota
# twice on 2026-09-17, dotfiles-linux-dev#405 scope 5). `git` is the real /usr/bin/git against a
# throwaway local repo, so the claims registry lands in a real `.git` common dir.
#
# `transcript_*` helpers build throwaway JSONL transcripts. Invoking s:dev-loop is a literal
# '"skill":"dev-loop"' substring — the same shape the Skill tool's own tool_use input serialises
# to (see any real transcript under ~/.claude/projects/*/*.jsonl). An unresolved Agent dispatch is
# a `tool_use` of name "Agent" with no later `tool_result` carrying the same `tool_use_id`.
#
# Run locally:  bats tests/            (install with: sudo apt-get install -y bats)

setup() {
    HOOK="$(cd "$BATS_TEST_DIRNAME/.." && pwd)/ai_clients/claude/hooks/dispatch_free_surface_guard.sh"
    TEST_TMP="$(mktemp -d)"
    cd "$TEST_TMP" || return 1
    git init -q -b main .
    git config user.email t@t && git config user.name t
    git commit -q --allow-empty -m init

    export GH_BUDGET_LATCH_FILE="$TEST_TMP/latch"
    BIN="$TEST_TMP/bin"
    mkdir -p "$BIN"
    # Any gh call at all is a failure of this hook's contract, and a call that exits non-zero
    # with a log line makes that visible instead of silently working.
    cat >"$BIN/gh" <<'STUB'
#!/bin/bash
# The Stop budget gate's own quota reads (#814, and GraphQL's rateLimit probe since #918) are
# not planner/board calls.
if [ "$1 $2" = "api rate_limit" ]; then
	echo '{"resources":{"graphql":{"remaining":5000,"reset":4102444800}}}'
	exit 0
fi
if [ "$1 $2" = "api graphql" ] && [ "$*" = "api graphql -f query={rateLimit{remaining resetAt}}" ]; then
	echo '{"data":{"rateLimit":{"remaining":5000,"resetAt":"2100-01-01T00:00:00Z"}}}'
	exit 0
fi
echo "gh $*" >>"$GH_LOG"
exit 1
STUB
    chmod +x "$BIN/gh"
    GH_LOG="$TEST_TMP/gh.log"
    : >"$GH_LOG"
    export GH_LOG
    PATH="$BIN:$PATH"
    export PATH

    # Pin the keyring probe (#1093): a developer's real, possibly locked, login keyring must
    # never decide these tests. rc!=0 reads "absent"; fake_gdbus below overrides per test.
    printf '#!/bin/bash\nexit 1\n' >"$BIN/gdbus"
    chmod +x "$BIN/gdbus"
    export CLAUDE_CONFIG_DIR="$TEST_TMP/cfg"

    PLAN_STUB="$TEST_TMP/plan.py"
    DISPATCH_GUARD_PLANNER="$PLAN_STUB"
    export DISPATCH_GUARD_PLANNER
}

teardown() {
    rm -rf "$TEST_TMP"
}

refute_gh_called() {
    run grep -c . "$GH_LOG"
    [ "$output" = "0" ]
}

# stub_plan JSON — the planner prints JSON verbatim on stdout.
stub_plan() {
    printf '#!/usr/bin/env python3\nprint(%s)\n' "$(printf '%s' "$1" | jq -Rs .)" >"$PLAN_STUB"
    chmod +x "$PLAN_STUB"
}

# stub_plan_broken — a planner that prints something that is not the documented object.
stub_plan_broken() {
    printf '#!/usr/bin/env python3\nprint("not a plan")\n' >"$PLAN_STUB"
}

# stub_plan_stalled — a planner that never returns, exercising the guard's own timeout.
stub_plan_stalled() {
    printf '#!/usr/bin/env python3\nimport time\ntime.sleep(60)\n' >"$PLAN_STUB"
    DISPATCH_GUARD_PLANNER_TIMEOUT=1
    export DISPATCH_GUARD_PLANNER_TIMEOUT
}

# plan_of "4 5 6" — a plan whose dispatchable set is those issues, each with one file.
plan_of() {
    local n out=""
    for n in $1; do
        out="$out{\"issue\":$n,\"surface\":[\"f$n.sh\"]},"
    done
    stub_plan "{\"dispatchable\":[${out%,}],\"excluded\":[]}"
}

claim_issue() {
    printf '%s\t%s\t%s\n' "$(date +%s)" "$1" "held.sh" >>"$TEST_TMP/.git/dispatch-claims.tsv"
}

payload() {
    # $1 = transcript path, $2 = stop_hook_active ("true"/"false", default false)
    jq -nc --arg t "$1" --arg cwd "$TEST_TMP" --arg active "${2:-false}" \
        '{cwd: $cwd, transcript_path: $t, stop_hook_active: ($active == "true")}'
}

run_guard() {
    payload "$1" "${2:-false}" | "$HOOK"
}

transcript_no_dev_loop() {
    local f="$TEST_TMP/transcript.jsonl"
    echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"x1","name":"Bash","input":{"command":"ls"}}]}}' >"$f"
    printf '%s\n' "$f"
}

# transcript_dev_loop — the loop ran, no Agent dispatch of any kind.
transcript_dev_loop() {
    local f="$TEST_TMP/transcript.jsonl"
    echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"skill1","name":"Skill","input":{"skill":"dev-loop"}}]}}' >"$f"
    printf '%s\n' "$f"
}

# transcript_dev_loop_agent_on ISSUE — an unresolved dispatch whose brief names that issue.
transcript_dev_loop_agent_on() {
    local f="$TEST_TMP/transcript.jsonl"
    {
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"skill1","name":"Skill","input":{"skill":"dev-loop"}}]}}'
        jq -nc --arg p "Implement #$1 in a worktree" --arg n "issue-$1-worktree" \
            '{type:"assistant",message:{content:[{type:"tool_use",id:"agent1",name:"Agent",input:{name:$n,prompt:$p}}]}}'
    } >"$f"
    printf '%s\n' "$f"
}

transcript_dev_loop_agent_resolved() {
    local f="$TEST_TMP/transcript.jsonl"
    {
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"skill1","name":"Skill","input":{"skill":"dev-loop"}}]}}'
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"agent1","name":"Agent","input":{"name":"issue-4-agent","prompt":"work #4"}}]}}'
        echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"agent1","content":"done"}]}}'
    } >"$f"
    printf '%s\n' "$f"
}

# transcript_slash_dev_loop_agent_resolved — real shape (dotfiles-linux-dev#404), not a Skill
# tool_use: a `/dev-loop` slash command lands as a plain-string user message. Verified against
# an actual ~/.claude/projects/*.jsonl record.
transcript_slash_dev_loop_agent_resolved() {
    local f="$TEST_TMP/transcript.jsonl"
    {
        echo '{"type":"user","message":{"role":"user","content":"<command-message>dev-loop</command-message>\n<command-name>/dev-loop</command-name>"}}'
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"agent1","name":"Agent","input":{"name":"issue-4-agent","prompt":"work #4"}}]}}'
        echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"agent1","content":"done"}]}}'
    } >"$f"
    printf '%s\n' "$f"
}

# transcript_dev_loop_background_agent_working — a background Agent dispatch whose immediate
# tool_result is only the launch acknowledgement (verified verbatim off a real transcript),
# with no later <task-notification> for its tool_use id: still working, not resolved.
transcript_dev_loop_background_agent_working() {
    local f="$TEST_TMP/transcript.jsonl"
    {
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"skill1","name":"Skill","input":{"skill":"dev-loop"}}]}}'
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"agent1","name":"Agent","input":{"name":"issue-4-bg-agent","prompt":"work #4"}}]}}'
        echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"agent1","content":[{"type":"text","text":"Async agent launched successfully. agentId: abc123"}]}]}}'
    } >"$f"
    printf '%s\n' "$f"
}

# transcript_dev_loop_background_agent_status STATUS — same launch, plus a later
# <task-notification> for the same tool_use id carrying that status.
transcript_dev_loop_background_agent_status() {
    local f
    f="$(transcript_dev_loop_background_agent_working)"
    jq -nc --arg s "$1" \
        '{type:"queue-operation",operation:"enqueue",content:("<task-notification>\n<tool-use-id>agent1</tool-use-id>\n<status>"+$s+"</status>\n</task-notification>")}' \
        >>"$f"
    printf '%s\n' "$f"
}

# transcript_dev_loop_background_agent_status_named ISSUE STATUS — same shape as
# transcript_dev_loop_background_agent_status, but the declared issue is a parameter instead of
# hardcoded 4 — needed to test RESOLVED-via-plan against a plan that does NOT include it.
transcript_dev_loop_background_agent_status_named() {
    local declared="$1" status="$2"
    local f="$TEST_TMP/transcript.jsonl"
    {
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"skill1","name":"Skill","input":{"skill":"dev-loop"}}]}}'
        jq -nc --arg n "issue-$declared-bg-agent" \
            '{type:"assistant",message:{content:[{type:"tool_use",id:"agent1",name:"Agent",input:{name:$n,prompt:"work"}}]}}'
        echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"agent1","content":[{"type":"text","text":"Async agent launched successfully."}]}]}}'
        jq -nc --arg s "$status" \
            '{type:"queue-operation",operation:"enqueue",content:("<task-notification>\n<tool-use-id>agent1</tool-use-id>\n<status>"+$s+"</status>\n</task-notification>")}'
    } >"$f"
    printf '%s\n' "$f"
}

# transcript_dev_loop_many_failed_agents N — N distinct background dispatches, each declaring a
# distinct issue (101, 102, ...) and each FAILED, in transcript order (oldest first).
transcript_dev_loop_many_failed_agents() {
    local n="$1" f="$TEST_TMP/transcript.jsonl" i
    {
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"skill1","name":"Skill","input":{"skill":"dev-loop"}}]}}'
        for ((i = 1; i <= n; i++)); do
            jq -nc --arg id "agent$i" --arg n "issue-$((100 + i))-bg" \
                '{type:"assistant",message:{content:[{type:"tool_use",id:$id,name:"Agent",input:{name:$n,prompt:"work"}}]}}'
            jq -nc --arg id "agent$i" \
                '{type:"user",message:{content:[{type:"tool_result",tool_use_id:$id,content:[{type:"text",text:"Async agent launched successfully."}]}]}}'
            jq -nc --arg id "agent$i" \
                '{type:"queue-operation",operation:"enqueue",content:("<task-notification>\n<tool-use-id>"+$id+"</tool-use-id>\n<status>failed</status>\n</task-notification>")}'
        done
    } >"$f"
    printf '%s\n' "$f"
}

# --- fail-open prerequisites ---------------------------------------------------------------

@test "exits 0 when stop_hook_active is true (one nudge per turn)" {
    plan_of "4"
    run run_guard "$(transcript_dev_loop)" true
    [ "$status" -eq 0 ]
}

@test "fails open outside a git repo" {
    plan_of "4"
    local t
    t="$(transcript_dev_loop)"
    rm -rf "$TEST_TMP/.git"
    run run_guard "$t"
    [ "$status" -eq 0 ]
}

@test "exits 0 for a session that never ran the loop" {
    plan_of "4"
    run run_guard "$(transcript_no_dev_loop)"
    [ "$status" -eq 0 ]
}

@test "exits 0 on an empty plan — the legitimately clear board" {
    stub_plan '{"dispatchable":[],"excluded":[]}'
    run run_guard "$(transcript_dev_loop)"
    [ "$status" -eq 0 ]
}

@test "makes no gh call of its own, ever" {
    # Per-agent gate reads are what emptied the shared 5000/h quota twice (#405 scope 5).
    plan_of "4"
    run run_guard "$(transcript_dev_loop)"
    [ "$status" -eq 2 ]
    refute_gh_called
}

# --- coverage, not presence (dotfiles-linux-dev#405) ---------------------------------------------

@test "blocks (exit 2) naming the dispatchable issue nothing is working" {
    plan_of "4"
    run run_guard "$(transcript_dev_loop)"
    [ "$status" -eq 2 ]
    [[ "$output" == *"#4"* ]]
}

@test "exits 0 when the unresolved dispatch names the only dispatchable issue" {
    plan_of "4"
    run run_guard "$(transcript_dev_loop_agent_on 4)"
    [ "$status" -eq 0 ]
}

@test "blocks when the unresolved dispatch names a DIFFERENT issue than the candidate" {
    # THE #405 FIX. Before it, any unresolved dispatch exited 0 — one live agent excused every
    # other dispatchable issue in the round, so the batch size still depended on the model
    # remembering. Coverage is per issue.
    plan_of "4 5"
    run run_guard "$(transcript_dev_loop_agent_on 4)"
    [ "$status" -eq 2 ]
    [[ "$output" == *"#5"* ]]
    [[ ! "$output" == *"#4"* ]]
}

@test "a live claim in the shared registry covers an issue this session never dispatched" {
    # The claim is agent-vs-agent across worktrees: the agent holding #5 belongs to another
    # session, invisible in this transcript.
    plan_of "5"
    claim_issue 5
    run run_guard "$(transcript_dev_loop)"
    [ "$status" -eq 0 ]
}

@test "an expired claim stops covering its issue" {
    plan_of "5"
    printf '%s\t5\theld.sh\n' 1 >"$TEST_TMP/.git/dispatch-claims.tsv"
    run run_guard "$(transcript_dev_loop)"
    [ "$status" -eq 2 ]
    [[ "$output" == *"#5"* ]]
}

# --- the cap throttles, never drops --------------------------------------------------------

@test "the cap queues the overflow instead of dropping it" {
    plan_of "4 5 6 7 8"
    DISPATCH_MAX_CONCURRENT=2
    export DISPATCH_MAX_CONCURRENT
    run run_guard "$(transcript_dev_loop)"
    [ "$status" -eq 2 ]
    # Demanded now: the two oldest (lowest-numbered) issues.
    [[ "$output" == *"Missing"* ]]
    [[ "$output" == *"#4"* ]]
    [[ "$output" == *"#5"* ]]
    # Named as queued, not silently absent: the word matters, a missing #8 would be a drop.
    [[ "$output" == *"Queued by the concurrency cap of 2"* ]]
    [[ "$output" == *"#8"* ]]
    [[ "$output" == *"NOT"* ]]
}

@test "a full cap demands nothing — throttling is not a block" {
    plan_of "5"
    claim_issue 4
    DISPATCH_MAX_CONCURRENT=1
    export DISPATCH_MAX_CONCURRENT
    run run_guard "$(transcript_dev_loop)"
    [ "$status" -eq 0 ]
}

# --- UNDECLARED is reported, never assumed free --------------------------------------------

@test "an undeclared surface is reported and never dispatched" {
    stub_plan '{"dispatchable":[],"excluded":[{"issue":9,"reason":"UNDECLARED: no declared file surface (no ```surface block in the issue body)"}]}'
    run run_guard "$(transcript_dev_loop)"
    [ "$status" -eq 2 ]
    [[ "$output" == *"UNDECLARED"* ]]
    [[ "$output" == *"#9"* ]]
    # Reported as something to DECLARE, never as something to dispatch.
    [[ "$output" == *"Declaring the surface"* ]]
}

@test "a hitl-excluded issue is never Missing, and is reported once as excluded (#711)" {
    stub_plan '{"dispatchable":[{"issue":4,"surface":["f4.sh"]}],"excluded":[{"issue":304,"reason":"HITL: human-in-the-loop label set"}]}'
    run run_guard "$(transcript_dev_loop)"
    [ "$status" -eq 2 ]
    [[ "$output" == *"excluded: #304 (hitl)"* ]]
    [ "$(printf '%s\n' "$output" | grep -c '#304')" -eq 1 ]
    [[ "$output" == *"#4"* ]]
}

@test "a plan holding only a hitl issue does not block the stop (#711)" {
    stub_plan '{"dispatchable":[],"excluded":[{"issue":304,"reason":"HITL: human-in-the-loop label set"}]}'
    run run_guard "$(transcript_dev_loop)"
    [ "$status" -eq 0 ]
    [[ "$output" == *"excluded: #304 (hitl)"* ]]
}

@test "the block message has the orchestrator claim before dispatch, not the brief (#845)" {
    stub_plan '{"dispatchable":[{"issue":4,"surface":["f4.sh"]}],"excluded":[]}'
    run run_guard "$(transcript_dev_loop)"
    [ "$status" -eq 2 ]
    [[ "$output" == *"BEFORE the Agent call"* ]]
    [[ "$output" == *"claim_files <issue>"* ]]
    [[ "$output" == *"UNKNOWN means do not dispatch"* ]]
    [[ "$output" != *"brief starts with the claim"* ]]
}

@test "a parent issue is never UNDECLARED and does not block the stop (#813)" {
    stub_plan '{"dispatchable":[],"excluded":[{"issue":2,"reason":"PARENT: 9 sub-issues (5 open) — dispatch the children, not the parent"}]}'
    run run_guard "$(transcript_dev_loop)"
    [ "$status" -eq 0 ]
    [[ "$output" == *"excluded: #2 (parent)"* ]]
    [[ "$output" != *UNDECLARED* ]]
}

@test "a parent beside a leaf with no surface: only the leaf is UNDECLARED (#813)" {
    stub_plan '{"dispatchable":[],"excluded":[{"issue":2,"reason":"PARENT: 9 sub-issues (0 open) — dispatch the children, not the parent; every child is closed — ready to close"},{"issue":9,"reason":"UNDECLARED: no declared file surface"}]}'
    run run_guard "$(transcript_dev_loop)"
    [ "$status" -eq 2 ]
    [[ "$output" == *"excluded: #2 (parent, ready to close)"* ]]
    [[ "$output" == *"  #9"* ]]
    [[ "$output" != *"  #2"* ]]
}

@test "the planner's parent-state UNKNOWN still fails closed as UNREADABLE (#813)" {
    stub_plan '{"dispatchable":[],"excluded":[{"issue":2,"reason":"parent-state UNKNOWN (sub_issues_summary missing or malformed) — never assumed dispatchable"}]}'
    run run_guard "$(transcript_dev_loop)"
    [ "$status" -eq 2 ]
    [[ "$output" == *"UNREADABLE"* ]]
}

@test "an undeclared surface is listed alongside the issues that are dispatchable" {
    stub_plan '{"dispatchable":[{"issue":4,"surface":["f4.sh"]}],"excluded":[{"issue":9,"reason":"UNDECLARED: no declared file surface"}]}'
    run run_guard "$(transcript_dev_loop)"
    [ "$status" -eq 2 ]
    [[ "$output" == *"#4"* ]]
    [[ "$output" == *"UNDECLARED"* ]]
    [[ "$output" == *"#9"* ]]
}

@test "an undeclared surface with no free slot does not cry wolf" {
    stub_plan '{"dispatchable":[],"excluded":[{"issue":9,"reason":"UNDECLARED: no declared file surface"}]}'
    claim_issue 4
    DISPATCH_MAX_CONCURRENT=1
    export DISPATCH_MAX_CONCURRENT
    run run_guard "$(transcript_dev_loop)"
    [ "$status" -eq 0 ]
}

# --- exclusions that are data, not memory --------------------------------------------------

@test "a stacked follow-up is never demanded (excluded by the planner, not UNKNOWN)" {
    # An open PR that NAMES #6 without closing it: dispatching it risks a duplicate PR against
    # real in-review work (dotfiles-linux-dev#413, lesson free-surface-cannot-see-an-issue-stacked-
    # on-an-open-pr). The planner excludes it; the guard must not ask for it back.
    stub_plan '{"dispatchable":[],"excluded":[{"issue":6,"reason":"referenced by open PR #514 without a closing keyword — verify by hand"}]}'
    run run_guard "$(transcript_dev_loop)"
    [ "$status" -eq 0 ]
}

@test "an issue already claimed by a PR is never demanded" {
    stub_plan '{"dispatchable":[],"excluded":[{"issue":6,"reason":"already claimed by an open or merged pull request"}]}'
    run run_guard "$(transcript_dev_loop)"
    [ "$status" -eq 0 ]
}

# --- UNREADABLE blocks, never passes quietly -----------------------------------------------

@test "blocks (exit 2) and says UNREADABLE on a plan that is not the documented object" {
    stub_plan_broken
    run run_guard "$(transcript_dev_loop)"
    [ "$status" -eq 2 ]
    [[ "$output" == *"UNREADABLE"* ]]
    [[ "$output" == *"not the same as empty"* ]]
}

@test "blocks (exit 2) when the planner's own read failed (UNKNOWN exclusions)" {
    # The planner fails closed by excluding EVERY issue as UNKNOWN, which arrives here as an
    # empty dispatchable list — identical in shape to a clear board. Read explicitly or the
    # whole gate goes silent exactly when it cannot see (dotfiles-linux-dev#396's own defect).
    stub_plan '{"dispatchable":[],"excluded":[{"issue":4,"reason":"free surface gate UNKNOWN (gh API failure) — verify non-collision by hand"}]}'
    run run_guard "$(transcript_dev_loop)"
    [ "$status" -eq 2 ]
    [[ "$output" == *"UNREADABLE"* ]]
    [[ "$output" == *"UNKNOWN"* ]]
}

@test "a stalled planner times out and reports UNREADABLE, never hangs the stop" {
    stub_plan_stalled
    run run_guard "$(transcript_dev_loop)"
    [ "$status" -eq 2 ]
    [[ "$output" == *"UNREADABLE"* ]]
}

@test "a missing planner reports UNREADABLE rather than an empty board" {
    DISPATCH_GUARD_PLANNER="$TEST_TMP/nope.py"
    export DISPATCH_GUARD_PLANNER
    run run_guard "$(transcript_dev_loop)"
    [ "$status" -eq 2 ]
    [[ "$output" == *"UNREADABLE"* ]]
}

# --- transcript shapes that decide whether the hook fires at all ---------------------------

@test "detects the dev-loop Skill event when the record is serialised with spaces" {
    # Key-value spacing is not part of the JSONL contract, so a literal '"skill":"dev-loop"'
    # grep would silently miss this and the hook would never fire.
    local f="$TEST_TMP/transcript.jsonl"
    echo '{"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "s1", "name": "Skill", "input": {"skill": "dev-loop"}}]}}' >"$f"
    plan_of "4"
    run run_guard "$f"
    [ "$status" -eq 2 ]
}

@test "blocks (exit 2) on a /dev-loop slash-command invocation, not just a Skill tool_use" {
    plan_of "4 5"
    run run_guard "$(transcript_slash_dev_loop_agent_resolved)"
    [ "$status" -eq 2 ]
    [[ "$output" == *"#4"* ]]
}

@test "a resolved dispatch stops covering its issue" {
    plan_of "4"
    run run_guard "$(transcript_dev_loop_agent_resolved)"
    [ "$status" -eq 2 ]
    [[ "$output" == *"#4"* ]]
}

@test "a background agent's own launch ack is not a resolution — its issue stays covered" {
    plan_of "4"
    run run_guard "$(transcript_dev_loop_background_agent_working)"
    [ "$status" -eq 0 ]
}

@test "a completed <task-notification> resolves a background agent — its issue is demanded" {
    plan_of "4"
    run run_guard "$(transcript_dev_loop_background_agent_status completed)"
    [ "$status" -eq 2 ]
    [[ "$output" == *"#4"* ]]
}

@test "a failed <task-notification> is the RESCUE case, and the message says resume it" {
    plan_of "4"
    run run_guard "$(transcript_dev_loop_background_agent_status failed)"
    [ "$status" -eq 2 ]
    [[ "$output" == *"RESCUE"* ]]
    [[ "$output" == *"bg-agent"* ]]
}

# --- a failed dispatch becomes RESOLVED (dotfiles-linux-dev#540) ----------------------------------
# Before #540 a FAILED dispatch had no way to become resolved: it stayed on the rescue list for
# the rest of the session, unbounded and undeduplicated (measured: 34 names on every Stop, one
# of them literally duplicated). Three fixtures pin the fix.

@test "a failed dispatch's issue no longer in the plan is RESOLVED, not named" {
    # Nothing here proves #6 was resumed directly — but the planner no longer offers it at all
    # (merged, claimed, or otherwise settled since the failure), so re-nagging for it would be
    # asking to dispatch a duplicate over settled work.
    plan_of "4"
    run run_guard "$(transcript_dev_loop_background_agent_status_named 6 failed)"
    [ "$status" -eq 2 ]
    [[ ! "$output" == *"RESCUE"* ]]
    [[ ! "$output" == *"bg-agent"* ]]
}

@test "a SendMessage resume addressed to the failed agent's name is RESOLVED, not named" {
    plan_of "4"
    local f
    f="$(transcript_dev_loop_background_agent_working)"
    {
        echo '{"type":"queue-operation","operation":"enqueue","content":"<task-notification>\n<tool-use-id>agent1</tool-use-id>\n<status>failed</status>\n</task-notification>"}'
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"sm1","name":"SendMessage","input":{"to":"issue-4-bg-agent","message":"resume"}}]}}'
    } >>"$f"
    run run_guard "$f"
    [ "$status" -eq 2 ]
    [[ ! "$output" == *"RESCUE"* ]]
}

@test "a SendMessage sent BEFORE the failure is not read as a resume" {
    # Review finding on this file: matching a SendMessage anywhere in the transcript, with no
    # ordering check against the failure, false-positives on an early ping (or a resume of an
    # EARLIER instance reusing the same name) sent while the agent was still running.
    plan_of "4"
    local f
    f="$(transcript_dev_loop_background_agent_working)"
    {
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"sm0","name":"SendMessage","input":{"to":"issue-4-bg-agent","message":"status check"}}]}}'
        echo '{"type":"queue-operation","operation":"enqueue","content":"<task-notification>\n<tool-use-id>agent1</tool-use-id>\n<status>failed</status>\n</task-notification>"}'
    } >>"$f"
    run run_guard "$f"
    [ "$status" -eq 2 ]
    [[ "$output" == *"RESCUE"* ]]
    [[ "$output" == *"bg-agent"* ]]
}

# --- a resumed agent is IN FLIGHT, not merely "not on the rescue list" (dotfiles-linux-dev#729) ---
# A SendMessage resume keeps the ORIGINAL Agent dispatch's failed notification, so before #729 the
# resumed agent was neither failed nor unresolved: its issue read as "nothing working it" and the
# guard demanded the duplicate dispatch s:dev-loop step 1 forbids. Two sources now cover it: the
# resume itself (while recent) and the registry claim the resume path re-takes.

# transcript_resumed_agent ISSUE EPOCH — dispatch failed, then SendMessage'd at EPOCH.
transcript_resumed_agent() {
    local f
    f="$(transcript_dev_loop_background_agent_status_named "$1" failed)"
    jq -nc --arg n "issue-$1-bg-agent" --arg ts "$(date -u -d "@$2" +%Y-%m-%dT%H:%M:%S.123Z)" \
        '{type:"assistant",timestamp:$ts,message:{content:[{type:"tool_use",id:"sm1",name:"SendMessage",input:{to:$n,message:"resume"}}]}}' \
        >>"$f"
    printf '%s\n' "$f"
}

@test "a recently SendMessage-resumed agent counts as in flight — no duplicate demanded" {
    plan_of "4"
    run run_guard "$(transcript_resumed_agent 4 "$(date +%s)")"
    [ "$status" -eq 0 ]
    [[ ! "$output" == *"#4"* ]]
}

@test "a resumed agent occupies a concurrency slot" {
    plan_of "4 5"
    DISPATCH_MAX_CONCURRENT=1
    export DISPATCH_MAX_CONCURRENT
    run run_guard "$(transcript_resumed_agent 4 "$(date +%s)")"
    [ "$status" -eq 0 ]
}

@test "a resumed agent that also holds its claim takes ONE slot, not two" {
    plan_of "4 5"
    DISPATCH_MAX_CONCURRENT=2
    export DISPATCH_MAX_CONCURRENT
    claim_issue 4
    run run_guard "$(transcript_resumed_agent 4 "$(date +%s)")"
    [ "$status" -eq 2 ]
    [[ "$output" == *"#5"* ]]
}

@test "a resume whose delivery failed (success:false) does not count as running" {
    plan_of "4"
    local f
    f="$(transcript_resumed_agent 4 "$(date +%s)")"
    jq -nc '{type:"user",message:{content:[{type:"tool_result",tool_use_id:"sm1",content:"{\"success\":false,\"message\":\"no such agent\"}"}]}}' >>"$f"
    run run_guard "$f"
    [ "$status" -eq 2 ]
    [[ "$output" == *"#4"* ]]
}

@test "a resume whose delivery succeeded still counts as running" {
    plan_of "4"
    local f
    f="$(transcript_resumed_agent 4 "$(date +%s)")"
    jq -nc '{type:"user",message:{content:[{type:"tool_result",tool_use_id:"sm1",content:"{\"success\":true,\"message\":\"Message sent to issue-4-bg-agent\"}"}]}}' >>"$f"
    run run_guard "$f"
    [ "$status" -eq 0 ]
}

@test "a resume older than the claim TTL stops counting — the finished agent is not in flight forever" {
    plan_of "4"
    DISPATCH_CLAIM_TTL=60
    export DISPATCH_CLAIM_TTL
    run run_guard "$(transcript_resumed_agent 4 "$(($(date +%s) - 3600))")"
    [ "$status" -eq 2 ]
    [[ "$output" == *"#4"* ]]
    [[ ! "$output" == *"RESCUE"* ]]
}

@test "a resume of a DIFFERENT agent does not cover this issue" {
    plan_of "4"
    local f
    f="$(transcript_dev_loop_background_agent_status_named 4 failed)"
    jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%S.123Z)" \
        '{type:"assistant",timestamp:$ts,message:{content:[{type:"tool_use",id:"sm1",name:"SendMessage",input:{to:"issue-9-other",message:"resume"}}]}}' \
        >>"$f"
    run run_guard "$f"
    [ "$status" -eq 2 ]
    [[ "$output" == *"RESCUE"* ]]
}

@test "a failed agent re-claimed in the registry is covered; once the claim expires it is demanded" {
    plan_of "4"
    local f
    f="$(transcript_dev_loop_background_agent_status_named 4 failed)"
    claim_issue 4
    run run_guard "$f"
    [ "$status" -eq 0 ]
    : >"$TEST_TMP/.git/dispatch-claims.tsv"
    printf '%s\t%s\t%s\n' "$(($(date +%s) - 3600))" 4 held.sh >>"$TEST_TMP/.git/dispatch-claims.tsv"
    DISPATCH_CLAIM_TTL=60
    export DISPATCH_CLAIM_TTL
    run run_guard "$f"
    [ "$status" -eq 2 ]
    [[ "$output" == *"#4"* ]]
}

@test "an undeclared failed dispatch is never dropped by the tab split" {
    # Review finding on this file: bash's `read` strips a LEADING tab even under a custom IFS,
    # so a record with an empty decl_issue lost its name into the wrong field and the undeclared
    # failure (which must fail closed and always be kept) silently vanished from the list.
    plan_of "4"
    local f="$TEST_TMP/transcript.jsonl"
    {
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"skill1","name":"Skill","input":{"skill":"dev-loop"}}]}}'
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"agent1","name":"Agent","input":{"name":"background-worker","prompt":"work"}}]}}'
        echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"agent1","content":[{"type":"text","text":"Async agent launched successfully."}]}]}}'
        echo '{"type":"queue-operation","operation":"enqueue","content":"<task-notification>\n<tool-use-id>agent1</tool-use-id>\n<status>failed</status>\n</task-notification>"}'
    } >"$f"
    run run_guard "$f"
    [ "$status" -eq 2 ]
    [[ "$output" == *"RESCUE"* ]]
    [[ "$output" == *"background-worker"* ]]
}

@test "the rescue list keeps a name's LATEST failure position under the cap" {
    # Review finding on this file: `awk '!seen[$0]++'` keeps a name's FIRST occurrence, so a
    # name failing again after FAILED_AGENTS_MAX other distinct names accumulate stays pinned to
    # its stale position and gets cut by the `tail -n` cap despite its most recent failure being
    # the one that matters.
    plan_of "4"
    DISPATCH_GUARD_FAILED_AGENTS_MAX=10
    export DISPATCH_GUARD_FAILED_AGENTS_MAX
    local f="$TEST_TMP/transcript.jsonl" i id
    {
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"skill1","name":"Skill","input":{"skill":"dev-loop"}}]}}'
        # repeat-agent fails FIRST — the stale position dedup must not pin it to.
        jq -nc '{type:"assistant",message:{content:[{type:"tool_use",id:"agentX0",name:"Agent",input:{name:"repeat-agent",prompt:"work"}}]}}'
        jq -nc '{type:"user",message:{content:[{type:"tool_result",tool_use_id:"agentX0",content:[{type:"text",text:"Async agent launched successfully."}]}]}}'
        jq -nc '{type:"queue-operation",operation:"enqueue",content:"<task-notification>\n<tool-use-id>agentX0</tool-use-id>\n<status>failed</status>\n</task-notification>"}'
        # 11 distinct filler failures push repeat-agent's stale position out of the cap window.
        for i in $(seq 1 11); do
            id="filler$i"
            jq -nc --arg id "$id" '{type:"assistant",message:{content:[{type:"tool_use",id:$id,name:"Agent",input:{name:$id,prompt:"work"}}]}}'
            jq -nc --arg id "$id" '{type:"user",message:{content:[{type:"tool_result",tool_use_id:$id,content:[{type:"text",text:"Async agent launched successfully."}]}]}}'
            jq -nc --arg id "$id" '{type:"queue-operation",operation:"enqueue",content:("<task-notification>\n<tool-use-id>"+$id+"</tool-use-id>\n<status>failed</status>\n</task-notification>")}'
        done
        # repeat-agent fails AGAIN — its most recent failure, chronologically last.
        jq -nc '{type:"assistant",message:{content:[{type:"tool_use",id:"agentX1",name:"Agent",input:{name:"repeat-agent",prompt:"work again"}}]}}'
        jq -nc '{type:"user",message:{content:[{type:"tool_result",tool_use_id:"agentX1",content:[{type:"text",text:"Async agent launched successfully."}]}]}}'
        jq -nc '{type:"queue-operation",operation:"enqueue",content:"<task-notification>\n<tool-use-id>agentX1</tool-use-id>\n<status>failed</status>\n</task-notification>"}'
    } >"$f"
    run run_guard "$f"
    [ "$status" -eq 2 ]
    [[ "$output" == *"repeat-agent"* ]]
}

@test "the rescue list deduplicates the same agent name failing twice" {
    # Reproduces the real measurement: "agent-425" appeared twice in one session's rescue list.
    plan_of "4"
    local f="$TEST_TMP/transcript.jsonl"
    {
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"skill1","name":"Skill","input":{"skill":"dev-loop"}}]}}'
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"agent1","name":"Agent","input":{"name":"issue-4-dup","prompt":"work"}}]}}'
        echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"agent1","content":[{"type":"text","text":"Async agent launched successfully."}]}]}}'
        echo '{"type":"queue-operation","operation":"enqueue","content":"<task-notification>\n<tool-use-id>agent1</tool-use-id>\n<status>failed</status>\n</task-notification>"}'
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"agent2","name":"Agent","input":{"name":"issue-4-dup","prompt":"work again"}}]}}'
        echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"agent2","content":[{"type":"text","text":"Async agent launched successfully."}]}]}}'
        echo '{"type":"queue-operation","operation":"enqueue","content":"<task-notification>\n<tool-use-id>agent2</tool-use-id>\n<status>failed</status>\n</task-notification>"}'
    } >"$f"
    run run_guard "$f"
    [ "$status" -eq 2 ]
    local count
    count=$(grep -o "issue-4-dup" <<<"$output" | wc -l)
    [ "$count" -eq 1 ]
}

@test "the rescue list is capped, newest first, with a count for the rest" {
    local issues="" i
    for i in $(seq 101 112); do issues="$issues $i"; done
    plan_of "$issues"
    DISPATCH_GUARD_FAILED_AGENTS_MAX=10
    export DISPATCH_GUARD_FAILED_AGENTS_MAX
    run run_guard "$(transcript_dev_loop_many_failed_agents 12)"
    [ "$status" -eq 2 ]
    [[ "$output" == *"issue-112-bg"* ]]
    [[ "$output" == *"issue-103-bg"* ]]
    [[ ! "$output" == *"issue-101-bg"* ]]
    [[ ! "$output" == *"issue-102-bg"* ]]
    [[ "$output" == *"2 more"* ]]
}

# --- #526 review: one Agent covers exactly ONE issue and holds exactly ONE slot ---------------
# The first cut joined name+description+prompt and took every `#N`. Measured on two real
# dispatches: 5 and 6 issues extracted from one agent each.

# transcript_dev_loop_agent_citing MANY — a dispatch DECLARING issue $1 in its name while its
# prompt cites the rest, exactly as a real brief does (blockers, prior art, sibling surfaces).
transcript_dev_loop_agent_citing() {
    local declared="$1"; shift
    local cites="$*"
    local f="$TEST_TMP/transcript.jsonl"
    {
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"skill1","name":"Skill","input":{"skill":"dev-loop"}}]}}'
        jq -nc --arg n "issue-$declared-work" \
               --arg p "Implement #$declared. See also $cites — do not touch them." \
            '{type:"assistant",message:{content:[{type:"tool_use",id:"agent1",name:"Agent",input:{name:$n,prompt:$p}}]}}'
    } >"$f"
    printf '%s\n' "$f"
}

@test "a brief citing other issues covers ONLY the one its name declares" {
    plan_of "4 5"
    run run_guard "$(transcript_dev_loop_agent_citing 4 '#5 #520 #433')"
    [ "$status" -eq 2 ]
    [[ "$output" == *"#5"* ]]
}

@test "citing an issue in the prompt does not silence the demand for it" {
    plan_of "5"
    run run_guard "$(transcript_dev_loop_agent_citing 4 '#5')"
    [ "$status" -eq 2 ]
    [[ "$output" == *"#5"* ]]
}

@test "one citing agent consumes ONE slot, not one per cited number" {
    # cap 2, one agent in flight citing four issues: one slot is spent, one is free, so the
    # next dispatchable issue must be DEMANDED, never reported as queued by the cap.
    export DISPATCH_MAX_CONCURRENT=2
    plan_of "4 5"
    run run_guard "$(transcript_dev_loop_agent_citing 4 '#5 #6 #7 #8')"
    [ "$status" -eq 2 ]
    [[ "$output" == *"#5"* ]]
    [[ ! "$output" == *"Queued by the concurrency cap"* ]]
}

@test "an in-flight agent whose name declares no issue is reported, never silently dropped" {
    plan_of "4"
    run run_guard "$(transcript_dev_loop_background_agent_undeclared)"
    [ "$status" -eq 2 ]
    [[ "$output" == *"declaring NO issue"* ]]
}

# --- #872: an undeclared name is attributed from the claim registry, then the prompt -------------

# transcript_named_dispatch NAME PROMPT TS_EPOCH — an unresolved dispatch with that name/prompt,
# stamped at TS_EPOCH.
transcript_named_dispatch() {
    local f="$TEST_TMP/transcript.jsonl"
    {
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"skill1","name":"Skill","input":{"skill":"dev-loop"}}]}}'
        jq -nc --arg n "$1" --arg p "$2" --arg ts "$(date -u -d "@$3" +%Y-%m-%dT%H:%M:%S.123Z)" \
            '{type:"assistant",timestamp:$ts,message:{content:[{type:"tool_use",id:"agent1",name:"Agent",input:{name:$n,prompt:$p}}]}}'
    } >"$f"
    printf '%s\n' "$f"
}

# claim_issue_at ISSUE EPOCH — a claim registered at EPOCH.
claim_issue_at() {
    printf '%s\t%s\t%s\n' "$2" "$1" "held.sh" >>"$TEST_TMP/.git/dispatch-claims.tsv"
}

@test "a claim made right before a dispatch named foo-44 covers #44" {
    plan_of "44 5"
    local now
    now="$(date +%s)"
    claim_issue_at 44 "$((now - 5))"
    run run_guard "$(transcript_named_dispatch foo-44 'do the work' "$now")"
    [ "$status" -eq 2 ]
    [[ "$output" == *"#5"* ]]
    [[ ! "$output" == *"declaring NO issue"* ]]
}

@test "a claim made AFTER the dispatch is not that dispatch's claim" {
    plan_of "44 5"
    local now
    now="$(date +%s)"
    claim_issue_at 44 "$((now + 30))"
    run run_guard "$(transcript_named_dispatch foo-44 'do the work' "$now")"
    [ "$status" -eq 2 ]
    [[ "$output" == *"declaring NO issue"* ]]
}

@test "a claim older than the adopt window is not that dispatch's claim" {
    plan_of "44 5"
    local now
    now="$(date +%s)"
    claim_issue_at 44 "$((now - 600))"
    run run_guard "$(transcript_named_dispatch foo-44 'do the work' "$now")"
    [ "$status" -eq 2 ]
    [[ "$output" == *"declaring NO issue"* ]]
}

@test "the #N on the first line of the prompt covers that issue; a later line does not" {
    plan_of "44 5"
    local now
    now="$(date +%s)"
    run run_guard "$(transcript_named_dispatch foo 'Implement #44 now' "$now")"
    [ "$status" -eq 2 ]
    [[ "$output" == *"#5"* ]]
    [[ ! "$output" == *"#44"* ]]
    [[ ! "$output" == *"declaring NO issue"* ]]
    plan_of "5"
    run run_guard "$(transcript_named_dispatch foo "Implement it
see #5" "$now")"
    [ "$status" -eq 2 ]
    [[ "$output" == *"declaring NO issue"* ]]
}

@test "three unnamed agents in ONE message take three different claims" {
    plan_of "41 42 43 5"
    local now ts f
    now="$(date +%s)"
    ts="$(date -u -d "@$now" +%Y-%m-%dT%H:%M:%S.123Z)"
    claim_issue_at 41 "$((now - 6))"
    claim_issue_at 42 "$((now - 5))"
    claim_issue_at 43 "$((now - 4))"
    f="$TEST_TMP/transcript.jsonl"
    {
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"skill1","name":"Skill","input":{"skill":"dev-loop"}}]}}'
        for i in 1 2 3; do
            jq -nc --arg ts "$(date -u -d "@$now" +%Y-%m-%dT%H:%M:%S.${i}00Z)" --arg id "agent$i" \
                '{type:"assistant",timestamp:$ts,message:{id:"msg1",content:[{type:"tool_use",id:$id,name:"Agent",input:{name:("w"+$id),prompt:"work"}}]}}'
        done
    } >"$f"
    run run_guard "$f"
    [ "$status" -eq 2 ]
    [[ "$output" == *"#5"* ]]
    [[ ! "$output" == *"#41"* ]]
    [[ ! "$output" == *"#42"* ]]
    [[ ! "$output" == *"#43"* ]]
}

@test "an unnamed agent in a LATER message does not re-adopt a spent claim" {
    plan_of "41 5"
    local now f
    now="$(date +%s)"
    claim_issue_at 41 "$((now - 90))"
    f="$TEST_TMP/transcript.jsonl"
    {
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"skill1","name":"Skill","input":{"skill":"dev-loop"}}]}}'
        jq -nc --arg ts "$(date -u -d "@$((now - 60))" +%Y-%m-%dT%H:%M:%S.100Z)" \
            '{type:"assistant",timestamp:$ts,message:{id:"m1",content:[{type:"tool_use",id:"agent1",name:"Agent",input:{name:"wa",prompt:"work"}}]}}'
        jq -nc --arg ts "$(date -u -d "@$now" +%Y-%m-%dT%H:%M:%S.100Z)" \
            '{type:"assistant",timestamp:$ts,message:{id:"m2",content:[{type:"tool_use",id:"agent2",name:"Agent",input:{name:"explore",prompt:"look around"}}]}}'
    } >"$f"
    run run_guard "$f"
    [ "$status" -eq 2 ]
    [[ "$output" == *"declaring NO issue"* ]]
}

@test "a bare issue mention on the first line is not ownership" {
    plan_of "880"
    run run_guard "$(transcript_named_dispatch foo 'Review PR #880 for style' "$(date +%s)")"
    [ "$status" -eq 2 ]
    [[ "$output" == *"declaring NO issue"* ]]
}

@test "a cross-repo ref like blueprintx#97 on the first line is not local #97" {
    plan_of "97"
    run run_guard "$(transcript_named_dispatch foo 'Port the blueprintx#97 fix' "$(date +%s)")"
    [ "$status" -eq 2 ]
    [[ "$output" == *"declaring NO issue"* ]]
}

# --- #871: a resumed agent that finished leaves the rescue list ------------------------------------
# A SendMessage resume keeps the agent's <task-id>; its later notifications carry the SendMessage's
# own <tool-use-id> (measured on real transcripts), never the original dispatch's.

# transcript_resumed_then STATUS — dispatch fails (task T), is SendMessage'd, and T then reports STATUS
# under the SendMessage's tool-use-id.
transcript_resumed_then() {
    local f
    f="$TEST_TMP/transcript.jsonl"
    {
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"skill1","name":"Skill","input":{"skill":"dev-loop"}}]}}'
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"agent1","name":"Agent","input":{"name":"issue-4-bg-agent","prompt":"work"}}]}}'
        echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"agent1","content":[{"type":"text","text":"Async agent launched successfully."}]}]}}'
        echo '{"type":"queue-operation","operation":"enqueue","content":"<task-notification>\n<task-id>T9</task-id>\n<tool-use-id>agent1</tool-use-id>\n<status>failed</status>\n</task-notification>"}'
        jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%S.123Z)" \
            '{type:"assistant",timestamp:$ts,message:{content:[{type:"tool_use",id:"sm1",name:"SendMessage",input:{to:"issue-4-bg-agent",message:"resume"}}]}}'
        jq -nc --arg s "$1" \
            '{type:"queue-operation",operation:"enqueue",content:("<task-notification>\n<task-id>T9</task-id>\n<tool-use-id>sm1</tool-use-id>\n<status>"+$s+"</status>\n</task-notification>")}'
    } >"$f"
    printf '%s\n' "$f"
}

@test "fail -> SendMessage resume -> completed: the agent is not listed and not in flight" {
    plan_of "4"
    run run_guard "$(transcript_resumed_then completed)"
    [ "$status" -eq 2 ]
    [[ "$output" == *"#4"* ]]
    [[ ! "$output" == *"RESCUE"* ]]
    [[ ! "$output" == *"bg-agent"* ]]
}

@test "fail -> SendMessage resume -> failed again: the agent is listed again" {
    plan_of "4"
    run run_guard "$(transcript_resumed_then failed)"
    [ "$status" -eq 2 ]
    [[ "$output" == *"RESCUE"* ]]
    [[ "$output" == *"issue-4-bg-agent"* ]]
}

# transcript_dev_loop_background_agent_undeclared — an unresolved dispatch with a name that
# carries no issue number at all.
transcript_dev_loop_background_agent_undeclared() {
    local f="$TEST_TMP/transcript.jsonl"
    {
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"skill1","name":"Skill","input":{"skill":"dev-loop"}}]}}'
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"agent1","name":"Agent","input":{"name":"explore-something","prompt":"look around the repo"}}]}}'
    } >"$f"
    printf '%s\n' "$f"
}

# --- BLOCKED-AUTH: locked GNOME keyring (dotfiles-linux-dev#1093) -----------------------------

fake_gdbus() {
    printf '#!/bin/bash\n%s\n' "$1" >"$BIN/gdbus"
}

@test "a locked keyring skips the planner, announces once (exit 1), then stays silent" {
    fake_gdbus 'echo "(<true>,)"'
    printf '#!/usr/bin/env python3\nopen(%s, "w").close()\n' "'$TEST_TMP/planner-ran'" >"$PLAN_STUB"
    chmod +x "$PLAN_STUB"
    local t
    t="$(transcript_dev_loop)"
    run run_guard "$t"
    [ "$status" -eq 1 ]
    [[ "$output" == *"BLOCKED-AUTH"* ]]
    [ ! -e "$TEST_TMP/planner-ran" ]
    run run_guard "$t"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "a locked keyring makes no gh call at all, the budget gate's rate-limit reads included" {
    fake_gdbus 'echo "(<true>,)"'
    printf '#!/bin/bash\necho "gh $*" >>"$GH_LOG"\nexit 1\n' >"$BIN/gh"
    run run_guard "$(transcript_dev_loop)"
    [ "$status" -eq 1 ]
    refute_gh_called
}

@test "an unlocked keyring leaves the planner path untouched" {
    fake_gdbus 'echo "(<false>,)"'
    stub_plan_broken
    run run_guard "$(transcript_dev_loop)"
    [ "$status" -eq 2 ]
    [[ "$output" == *"UNREADABLE"* ]]
}

@test "a planner BLOCKED-AUTH exclusion (locked mid-run) announces once, not UNREADABLE" {
    fake_gdbus 'echo "(<false>,)"'
    stub_plan '{"dispatchable":[],"excluded":[{"issue":4,"reason":"BLOCKED-AUTH: GNOME keyring locked"}]}'
    local t
    t="$(transcript_dev_loop)"
    run run_guard "$t"
    [ "$status" -eq 1 ]
    [[ "$output" == *"BLOCKED-AUTH"* ]]
    run run_guard "$t"
    [ "$status" -eq 0 ]
}

# --- the repo judged is the one the loop ran for, not the cwd (dotfiles-linux-dev#1125) -----------

# other_repo NAME -> a second checkout under DEV_LOOP_REPOS_ROOT. The payload's cwd stays in the
# first repo (TEST_TMP): the orchestrator having moved away from the loop's repo to read something.
other_repo() {
    export DEV_LOOP_REPOS_ROOT="$TEST_TMP/repos"
    mkdir -p "$DEV_LOOP_REPOS_ROOT/$1"
    git -C "$DEV_LOOP_REPOS_ROOT/$1" init -q -b main
    git -C "$DEV_LOOP_REPOS_ROOT/$1" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
}

# transcript_slash_dev_loop ARGS -> a transcript whose loop was started by `/dev-loop ARGS`.
transcript_slash_dev_loop() {
    local f="$TEST_TMP/transcript.jsonl"
    jq -nc --arg a "$1" '{type: "user", message: {content:
        ("<command-message>dev-loop</command-message>\n<command-name>/dev-loop</command-name>\n<command-args>" + $a + "</command-args>")}}' >"$f"
    printf '%s\n' "$f"
}

# plan_per_repo -> alpha has #111 dispatchable, anything else #222.
plan_per_repo() {
    cat >"$PLAN_STUB" <<'PY'
import os
issue = 111 if os.path.basename(os.getcwd()) == "alpha" else 222
print('{"dispatchable":[{"issue":%d,"surface":["x"]}],"excluded":[]}' % issue)
PY
}

@test "judges the repo named by /dev-loop, not the repo the orchestrator moved into" {
    other_repo alpha
    plan_per_repo
    run run_guard "$(transcript_slash_dev_loop alpha)"
    [ "$status" -eq 2 ]
    [[ "$output" == *"#111"* ]]
    [[ "$output" != *"#222"* ]]
    [[ "$output" == *"repo judged: $DEV_LOOP_REPOS_ROOT/alpha (from the /dev-loop invocation"* ]]
}

@test "a bare /dev-loop falls back to the cwd and the message says so" {
    other_repo alpha
    plan_per_repo
    run run_guard "$(transcript_slash_dev_loop "")"
    [ "$status" -eq 2 ]
    [[ "$output" == *"#222"* ]]
    [[ "$output" == *"repo judged: $TEST_TMP (cwd fallback: the last /dev-loop invocation named no repo)"* ]]
}

@test "a named path that is no git checkout is UNKNOWN, never a pass on the cwd repo" {
    other_repo alpha
    plan_per_repo
    run run_guard "$(transcript_slash_dev_loop "$TEST_TMP/no-such-repo")"
    [ "$status" -eq 2 ]
    [[ "$output" == *"UNKNOWN"* ]]
    [[ "$output" != *"#222"* ]]
}

@test "an issue whose surface is HELD by another issue claim is not demanded (#1188)" {
    plan_of "5"
    printf '%s\t9\tf5.sh\n' "$(date +%s)" >"$TEST_TMP/.git/dispatch-claims.tsv"
    run run_guard "$(transcript_dev_loop)"
    [ "$status" -eq 0 ]
}

@test "a HELD issue is dropped while a free sibling is still demanded (#1188)" {
    plan_of "5 6"
    printf '%s\t9\tf5.sh\n' "$(date +%s)" >"$TEST_TMP/.git/dispatch-claims.tsv"
    run run_guard "$(transcript_dev_loop)"
    [ "$status" -eq 2 ]
    [[ "$output" == *"  #6"* ]]
    [[ "$output" == *"excluded: #5 (surface held by #9)"* ]]
    [[ "$output" != *"  #5"* ]]
}

@test "a HELD exclusion is named even when every candidate is held and the guard passes (#1188)" {
    plan_of "5"
    printf '%s\t9\tf5.sh\n' "$(date +%s)" >"$TEST_TMP/.git/dispatch-claims.tsv"
    run run_guard "$(transcript_dev_loop)"
    [ "$status" -eq 0 ]
    [[ "$output" == *"excluded: #5 (surface held by #9)"* ]]
}
