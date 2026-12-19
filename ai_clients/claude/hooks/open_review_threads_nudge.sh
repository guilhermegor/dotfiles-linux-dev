#!/bin/bash
# Stop hook: refuse to end the turn while ANY open PR in this repo has review threads that are
# not finished — no reply, or replied and still open.
#
# This is the LOOP half, and it is a different job from `pr_merge_threads_guard.sh`.
#
# That guard blocks a bad merge. It is necessary and it is not sufficient, because blocking the
# exit does not drive the work: a reviewer posts findings minutes after a push, the agent has
# already moved on to another task, and nothing brings it back. The threads then sit open until
# a HUMAN notices and asks — which is precisely the dependency being removed. Measured across
# blueprintx PRs #180 and #182: three separate rounds of review findings, each one surfaced by
# the user asking, never by the loop noticing.
#
# A Stop hook is the right shape because "am I done?" is exactly the question whose answer the
# open threads change. Exit 2 feeds stderr back to the model and makes it continue, so the loop
# closes without anyone remembering anything.
#
# ⚠️ Repo-wide, not branch-scoped (dotfiles-linux-dev#397). The original version resolved the PR
# STRICTLY via `gh pr view` on the current branch, and that lookup fails open exactly where the
# orchestrator session lives: on a detached HEAD (every `worktree add --detach` used to inspect
# a PR) or on a branch that carries no PR of its own — which made this hook a structural no-op
# in the one session that runs `/dev-loop`. Measured: #317 carried an unanswered Major CodeRabbit
# finding through an entire round, surfaced only because `subagent_stop_sweep.sh` was run by
# hand — the exact human-asks path this hook exists to remove. Fix: keep the branch-PR lookup as
# the fast, cheap common case (a contributor session on a feature branch still pays for exactly
# one gate call, same as before #397); fall back to a repo-wide scan only when that lookup comes
# up empty (no PR for this branch/HEAD).
#
# ⚠️ Bound the cost of the fallback scan — it is up to one gate call per open PR (~23 measured on
# this repo), far heavier than the single-PR fast path:
#   - CAP: at most $OPEN_THREADS_NUDGE_MAX_PRS PRs (default 50) are ever queried in one scan.
#   - SHORT-CIRCUIT: the scan stops at the first non-clean PR it finds — the nudge only needs ONE
#     reason to block, never an exhaustive report (that report is `subagent_stop_sweep.sh`'s job,
#     reused here via the same gate, not re-derived).
#   - CACHE: the scan's verdict is cached per session under
#     `$CLAUDE_CONFIG_DIR/open-threads-nudge/`, for $OPEN_THREADS_NUDGE_CACHE_TTL seconds
#     (default 300), so a long session's many Stops don't re-run a full scan on every turn.
#
# ⚠️ A cached verdict names a PR whose STATE can change inside the TTL window (dotfiles-linux-dev#423).
# Measured on blueprintx 2026-09-20: PR #566 merged 61s after the scan that cached "CodeRabbit
# still running" against it, and the hook replayed that stale verdict on three more Stops over the
# next four minutes — a snapshot that was true when taken and false every time it was printed
# again. Do NOT fix this by shortening the TTL (trades a benign false positive for the rate-limit
# pressure the TTL exists to absorb — this account already hit the GitHub quota four times that
# day). Instead, a cache hit that is ABOUT TO PRODUCE A NUDGE spends exactly one extra `gh pr view`
# call re-confirming the named PR is still OPEN before printing — cost bounded by the number of
# PRs actually flagged (0-1), not by the scan size. A PR that has merged/closed since is dropped
# silently, the same fail-open shape the rest of this scan already uses.
#
# ⚠️ `stop_hook_active` MUST be honoured. Claude Code sets it when the stop was itself triggered
# by a hook; ignoring it means blocking the stop that this very hook caused, forever. The model
# gets one nudge per turn, not an inescapable loop.
#
# Fails OPEN on everything it cannot resolve (no gh, no jq, no network, no PR anywhere in the
# repo) — a nudge that fires on its own blindness is noise, and noise gets the hook deleted.
#
# ⚠️ dotfiles-linux-dev#491: `statusCheckRollup` mixes two node types that read alike and behave
# nothing alike. A `CheckRun` is work a runner is doing — QUEUED/IN_PROGRESS means it WILL reach
# a conclusion, so waiting is sound. A `StatusContext` is an assertion someone POSTED; its
# PENDING carries NO completion guarantee. The shared gate's own `running` filter already
# branches on `__typename`, but folds a merely-PENDING, non-required StatusContext into the same
# bucket as a real in-flight CheckRun — and CodeRabbit on this repo (under 10 stars, no
# auto-review) sits at PENDING for its whole life whenever nobody runs `@coderabbitai review`.
# Measured 2026-09-23: 4 of the last 8 merged PRs merged while still PENDING; the hook fired 3x
# in 15 minutes on #486 with nothing having changed. `review_thread_gate.sh` is held by sibling
# work, so this file re-queries the SAME statusCheckRollup with `isRequired` added (GitHub's
# `RequirableByPullRequest` interface, on both node types) and downgrades a non-required,
# still-PENDING StatusContext from "still running" to "pending (no completion expected)" — which
# does NOT block. A genuinely in-flight CheckRun, or a still-non-terminal REQUIRED context,
# keeps blocking exactly as before: the wait is bounded by relevance, not removed.
#
# ⚠️ dotfiles-linux-dev#490/#497 reconciliation: #497 (the shared gate's comment-channel fix) is no
# longer "sibling work" once merged, and its own author suggested folding this file's isRequired
# split into review_thread_gate.sh's `_gate_running_filter` to retire this second query.
# Deliberately NOT done: `subagent_stop_sweep.sh`'s `sweep_review_gate()` is a THIRD, unlisted
# caller of `gate_pr_thread_state` with a fixed `case "$GATE_STATUS" in clean|problems|running|
# unreadable)` — adding a new status value to the shared gate's contract (the pending/running
# split this file makes) would silently drop that PR from the board sweep's report, a caller
# neither #490 nor #491 touched or tested. The two features are orthogonal (comment-channel
# review-thread problems vs. checks running/pending-indefinite) and share only the roster-login
# lookup, which this file already reuses via the sourced `_gate_roster_logins` rather than
# re-deriving it — so keeping the second query here costs one extra `gh api graphql` call per
# gated PR, not a duplicated implementation.

# dotfiles-linux-dev#1213: a thread that is resolved AND whose last comment is the operator's is
# never reported (the shared gate's `_gate_problems_filter` enforces it), even when the reply was
# short or an earlier reply was deleted. The repo-wide cwd fallback outside /dev-loop is KEPT, on
# purpose: it is the only coverage for a session on a branch with no PR, and it already fails
# open, caps the scan and caches the verdict; with the false positive above fixed, a finished
# review can no longer block Stop repeatedly.

set -u

# No jq: announce once per session, never block (#1169; exit 2 would loop, see lib/jq_missing_notice.sh).
if ! command -v jq >/dev/null 2>&1; then
	# shellcheck source=lib/jq_missing_notice.sh
	source "$(dirname "${BASH_SOURCE[0]}")/lib/jq_missing_notice.sh" 2>/dev/null || {
		echo "open_review_threads_nudge: jq not found and lib/jq_missing_notice.sh is not deployed; this Stop hook is OFF (run make ai_clients)." >&2
		exit 1
	}
	jq_missing_announce open_review_threads_nudge.sh
	exit $?
fi
command -v gh >/dev/null 2>&1 || exit 0

ROSTER_FILE='.review-bots.yaml'
: "${OPEN_THREADS_NUDGE_MAX_PRS:=50}"
: "${OPEN_THREADS_NUDGE_CACHE_TTL:=300}"
: "${OPEN_THREADS_NUDGE_CACHE_PRUNE_MULTIPLIER:=6}"
# Both knobs above feed `$(( ))` arithmetic that decides whether a cache entry is fresh
# (_repo_wide_scan) or prunable (_prune_stale_cache_entries), so a zero, negative, non-numeric or
# absurdly large override does not merely tune the cache -- it makes max_age 0 and deletes the
# entries the very same run is about to read, turning every repo-wide scan back into a full
# PR-list + gate fan-out (dotfiles-linux-dev#514 review). A value that is not a positive integer inside
# bash's arithmetic range therefore falls back to its default rather than silently disabling the
# cache. Validated here at the declaration, not at each use: the TTL has a second consumer in
# _repo_wide_scan's freshness check, and the review named only the multiplier.
[[ "$OPEN_THREADS_NUDGE_CACHE_TTL" =~ ^[1-9][0-9]{0,8}$ ]] || OPEN_THREADS_NUDGE_CACHE_TTL=300
[[ "$OPEN_THREADS_NUDGE_CACHE_PRUNE_MULTIPLIER" =~ ^[1-9][0-9]{0,8}$ ]] ||
	OPEN_THREADS_NUDGE_CACHE_PRUNE_MULTIPLIER=6

# GraphQL query + classification live in one shared place (dotfiles-linux-dev#167):
# the SubagentStop board sweep (subagent_stop_sweep.sh) calls the identical
# gate for every open PR, and a second hand-copy is exactly the risk this
# file's own header warns about (re-deriving a gate's verdict instead of
# calling it).
# shellcheck source=lib/review_thread_gate.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/review_thread_gate.sh"
# shellcheck source=lib/loop_repo.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/loop_repo.sh"
# shellcheck source=lib/dispatch_claims.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/dispatch_claims.sh"

# _status_check_query
# A SECOND, narrower GraphQL query than the gate's own -- adds `isRequired` (GitHub's
# RequirableByPullRequest interface) to both node types so this file can split a genuinely
# running CheckRun from an unbounded-PENDING StatusContext without touching the shared gate
# (dotfiles-linux-dev#491 -- review_thread_gate.sh is held by sibling work). Also requests `totalCount`
# and the same reviewer-identity fields the gate's own `_gate_running_filter` uses
# (`checkSuite.app.slug` / `creator.login`), caught by CodeRabbit review on PR #498: a page that
# cannot hold every context is indistinguishable from one that legitimately has nothing left
# running, and skipping the gate's roster scoping here would let an unrelated CI check (or an
# unrelated bot's check) override the gate's own reviewer-scoped verdict.
_status_check_query() {
	cat <<'GRAPHQL'
query($owner:String!, $repo:String!, $number:Int!) {
  repository(owner:$owner, name:$repo) {
    pullRequest(number:$number) {
      commits(last:1) {
        nodes {
          commit {
            statusCheckRollup {
              contexts(first:100) {
                totalCount
                nodes {
                  __typename
                  ... on CheckRun {
                    name
                    status
                    isRequired(pullRequestNumber:$number)
                    checkSuite { app { slug } }
                  }
                  ... on StatusContext {
                    context
                    state
                    isRequired(pullRequestNumber:$number)
                    creator { login }
                  }
                }
              }
            }
          }
        }
      }
    }
  }
}
GRAPHQL
}

# _classify_checks OWNER REPO NUMBER
# Sets RUNNING_DETAIL (a non-terminal, roster-scoped CheckRun, or a still-non-terminal REQUIRED
# roster-scoped StatusContext -- either is worth blocking on) and PENDING_DETAIL (a non-required,
# roster-scoped StatusContext sitting at PENDING/EXPECTED -- nothing promises it ever resolves).
# Reuses `_gate_roster_logins` (from the sourced review_thread_gate.sh) so the roster read and its
# `__NO_ROSTER__`/`github-actions` handling can never drift from the gate's own scoping.
# Leaves both empty when the page is truncated (totalCount exceeds the returned nodes -- a check
# beyond this page could be the real running one) or on any other read error: this call is
# advisory on top of the gate's own "running" verdict, never the sole source of truth, so a
# failure here falls back to the gate's original wording (_reclassify_running below) instead of
# inventing a new failure mode.
_classify_checks() {
	local owner="$1" repo="$2" number="$3" json roster total have
	RUNNING_DETAIL=""
	PENDING_DETAIL=""
	gh_budget_log_spend 0 # one GraphQL request; cost unexposed (#922)
	json="$(gh api graphql -f query="$(_status_check_query)" \
		-F owner="$owner" -F repo="$repo" -F number="$number" 2>/dev/null)" || return 0
	printf '%s' "$json" | jq -e '.errors' >/dev/null 2>&1 && return 0

	total="$(printf '%s' "$json" | jq -r \
		'.data.repository.pullRequest.commits.nodes[0].commit.statusCheckRollup.contexts.totalCount // 0' \
		2>/dev/null)"
	have="$(printf '%s' "$json" | jq -r \
		'.data.repository.pullRequest.commits.nodes[0].commit.statusCheckRollup.contexts.nodes | length' \
		2>/dev/null)"
	[[ "$total" =~ ^[0-9]+$ ]] || total=0
	[[ "$have" =~ ^[0-9]+$ ]] || have=0
	[ "$total" -gt "$have" ] && return 0

	roster="$(_gate_roster_logins "$ROSTER_FILE")"

	# ⚠️ `. as $n` MUST come before any `$bots | index(...)` call: `index()` evaluates its
	# argument with `.` rebound to $bots (its own input), not to the node -- the exact fault
	# review_thread_gate.sh's own `_gate_running_filter` comment warns about ("Cannot index array
	# with string ..."). Binding the node to $n first, then reading $n.checkSuite/$n.creator
	# inside index()'s argument, is what keeps the lookup pointed at the node.
	RUNNING_DETAIL="$(printf '%s' "$json" | jq -r --arg roster "$roster" '
		($roster | split("\n") | map(select(length > 0)) | map(ascii_downcase)
		 | map(select(. != "github-actions"))) as $bots
		| [.data.repository.pullRequest.commits.nodes[0].commit.statusCheckRollup.contexts.nodes[]?
		 | . as $n
		 | if $n.__typename == "CheckRun" and $n.status != "COMPLETED"
		        and (($bots | index(($n.checkSuite.app.slug // "") | ascii_downcase)) != null)
		   then $n.name
		   elif $n.__typename == "StatusContext"
		        and ($n.state == "PENDING" or $n.state == "EXPECTED")
		        and $n.isRequired
		        and (($bots | index(($n.creator.login // "") | ascii_downcase)) != null)
		   then $n.context
		   else empty end]
		| join(", ")' 2>/dev/null)"

	PENDING_DETAIL="$(printf '%s' "$json" | jq -r --arg roster "$roster" '
		($roster | split("\n") | map(select(length > 0)) | map(ascii_downcase)
		 | map(select(. != "github-actions"))) as $bots
		| [.data.repository.pullRequest.commits.nodes[0].commit.statusCheckRollup.contexts.nodes[]?
		 | . as $n
		 | select($n.__typename == "StatusContext"
		          and ($n.state == "PENDING" or $n.state == "EXPECTED")
		          and ($n.isRequired | not)
		          and (($bots | index(($n.creator.login // "") | ascii_downcase)) != null))
		 | $n.context]
		| join(", ")' 2>/dev/null)"
}

# _reclassify_running OWNER REPO NUMBER
# Call only when GATE_STATUS=="running". Re-derives the split above and downgrades the verdict
# to "pending_indefinite" when nothing left waiting on is a genuine CheckRun or a required
# context. Leaves GATE_STATUS/GATE_DETAIL exactly as the gate set them when the re-query itself
# comes back empty (a transient read failure) -- see _classify_checks.
_reclassify_running() {
	local owner="$1" repo="$2" number="$3"
	[ "$GATE_STATUS" = "running" ] || return 0

	_classify_checks "$owner" "$repo" "$number"

	if [ -n "$RUNNING_DETAIL" ]; then
		GATE_DETAIL="$RUNNING_DETAIL"
	elif [ -n "$PENDING_DETAIL" ]; then
		GATE_STATUS="pending_indefinite"
		GATE_DETAIL="$PENDING_DETAIL"
	fi
}

# DISPATCH_NAME_ISSUE_RE duplicated on purpose rather than sourced from
# dispatch_free_surface_guard.sh — same precedent that file's own header already sets for
# review_fanout_guard.sh's REVIEW_DISPATCH_NAME_RE: two Stop hooks answering "what is this
# agent for?" must not drift by coupling through one script whose `main` would also need
# guarding against a second, unwanted execution on source.
_delegate_name_re='^issue-([0-9]+)(-|$)'

# _delegated_agent_for_path TRANSCRIPT PATH
# Prints "issue-<N>" when a live (unresolved), same-session Agent dispatch declares issue N in
# its Agent `name`, AND issue N's own ```surface block (read live, never cached) covers PATH.
# Prints nothing on ANY read failure — including no transcript, no matching dispatch, an
# unreadable issue body, or no covering surface entry. That is the fail-CLOSED default
# dotfiles-linux-dev#516 requires: "if agent liveness or ownership cannot be read, block."
#
# "Live" mirrors dispatch_free_surface_guard.sh's inflight_dispatch_issues(): no tool_result yet
# (silence reads as running), or a background dispatch whose <task-notification> has not yet
# reported completed/failed. A COMPLETED or FAILED dispatch is not delegated work in flight —
# resolving on the strength of an agent that already finished (or died) would be exactly the
# override-flag risk the issue calls out.
_delegated_agent_for_path() {
	local transcript="$1" target="$2" ids id result status name issue body line in_block matched
	[ -r "$transcript" ] || return 1

	ids="$(jq -r 'select(.message.content != null) | .message.content[]?
		| select(.type == "tool_use" and .name == "Agent") | .id' "$transcript" 2>/dev/null)"
	[ -n "$ids" ] || return 1

	while read -r id; do
		[ -n "$id" ] || continue

		result="$(jq -r --arg id "$id" 'select(.message.content != null)
			| .message.content[]?
			| select(.type == "tool_result" and .tool_use_id == $id)
			| .content
			| if type == "string" then . else ([.[]? | .text // ""] | join("\n")) end' \
			"$transcript" 2>/dev/null)"
		if [ -n "$result" ]; then
			case "$result" in
			*"Async agent launched successfully"*)
				status="$(jq -r --arg needle "<tool-use-id>${id}</tool-use-id>" '
					.. | strings | select(contains($needle))
					| capture("<status>(?<s>completed|failed)</status>").s' \
					"$transcript" 2>/dev/null | tail -1)"
				[ "$status" = "completed" ] && continue
				[ "$status" = "failed" ] && continue
				;;
			*) continue ;;
			esac
		fi

		name="$(jq -r --arg id "$id" 'select(.message.content != null)
			| .message.content[]?
			| select(.type == "tool_use" and .id == $id)
			| .input.name // ""' "$transcript" 2>/dev/null | head -1)"
		[[ "$name" =~ $_delegate_name_re ]] || continue
		issue="${BASH_REMATCH[1]}"

		body="$(gh issue view "$issue" --json body --jq .body 2>/dev/null)" || continue
		[ -n "$body" ] || continue

		in_block=0
		matched=0
		while IFS= read -r line; do
			# Normalise BEFORE testing fence markers or matching entries — a CRLF issue body
			# (common from the GitHub web editor) leaves a trailing \r that `read -r` does not
			# strip, and a leading/trailing-space entry, so an otherwise-covering surface token
			# would silently fail to match without this (CodeRabbit finding on PR #574, dotfiles-
			# dev#516). Mirrors dispatch_plan.py's `declared_surface()`, which strips both via
			# Python's `str.strip()` -- the two parsers must not disagree on the same issue body.
			line="${line%$'\r'}"
			line="${line#"${line%%[![:space:]]*}"}"
			line="${line%"${line##*[![:space:]]}"}"
			if [ "$in_block" -eq 0 ]; then
				[[ "$line" == '```surface'* ]] && in_block=1
				continue
			fi
			[[ "$line" == '```'* ]] && break
			[ -n "$line" ] || continue
			# Deliberate glob match, mirroring dispatch_plan.py's fnmatch against a declared
			# surface token — the RHS is a pattern, not a literal, on purpose.
			# shellcheck disable=SC2053
			if [[ "$target" == $line ]]; then
				matched=1
				break
			fi
		done <<<"$body"

		if [ "$matched" -eq 1 ]; then
			printf 'issue-%s\n' "$issue"
			return 0
		fi
	done <<<"$ids"

	return 1
}

_REPLIED_SUFFIX=": replied — still needs RESOLVING"

# _apply_delegation_filter TRANSCRIPT
# Downgrades a "problems" line to informational when its thread already carries a substantive
# non-roster reply (the gate's own "replied — still needs RESOLVING" wording) AND a live,
# same-session agent's declared surface covers that thread's path (dotfiles-linux-dev#516). A thread
# with NO reply yet ("needs a REPLY") is never touched — delegation presumes the orchestrator
# already verified and handed off, which is exactly the "reply exists" signal the issue warns is
# NOT enough on its own; requiring the RESOLVING wording keeps liveness+ownership as the deciding
# factor instead of a reply alone. GATE_STATUS becomes "delegated" only when EVERY remaining
# finding is covered — a single non-delegated finding still blocks the whole verdict.
_apply_delegation_filter() {
	local transcript="$1" line path agent
	local still_blocking="" annotated="" any_delegated=0

	[ "$GATE_STATUS" = "problems" ] || return 0
	[ -n "$transcript" ] || return 0

	while IFS= read -r line; do
		[ -n "$line" ] || continue
		if [[ "$line" == *"$_REPLIED_SUFFIX" ]]; then
			path="${line#  }"
			path="${path%"$_REPLIED_SUFFIX"}"
			agent="$(_delegated_agent_for_path "$transcript" "$path")"
			if [ -n "$agent" ]; then
				any_delegated=1
				annotated="$annotated
  ${path}: delegated to ${agent} (in flight, declared surface covers this path) — not blocking"
				continue
			fi
		fi
		still_blocking="$still_blocking
$line"
		annotated="$annotated
$line"
	done <<<"$GATE_DETAIL"

	[ "$any_delegated" -eq 1 ] || return 0

	still_blocking="$(printf '%s\n' "$still_blocking" | sed '/^$/d')"
	annotated="$(printf '%s\n' "$annotated" | sed '/^$/d')"

	[ -z "$still_blocking" ] && GATE_STATUS="delegated"
	GATE_DETAIL="$annotated"
}

# _unresolved_thread_ids OWNER REPO NUMBER
# One id per unresolved review thread. Non-zero on a failed read, a malformed body, or a PR with
# more threads than one page (completeness cannot be shown). Thread node ids exist only in GraphQL.
_unresolved_thread_ids() {
	local out
	out="$(gh api graphql -F owner="$1" -F repo="$2" -F number="$3" -f query='
query ParkedThreadIds($owner:String!, $repo:String!, $number:Int!) {
  repository(owner:$owner, name:$repo) {
    pullRequest(number:$number) {
      reviewThreads(first:100) { totalCount nodes { id isResolved } }
    }
  }
}' 2>/dev/null)" || return 1
	printf '%s' "$out" | jq -er '.data.repository.pullRequest.reviewThreads
		| select((.nodes | type) == "array" and .totalCount == (.nodes | length))
		| .nodes[] | select(.isResolved | not) | .id' 2>/dev/null
}

# _apply_parked_owner OWNER REPO NUMBER
# Findings parked on the owner (dotfiles-linux-dev#1139, lib/dispatch_claims.sh): when the verdict is
# `problems` and EVERY finding line is covered by a live `thread` entry for this PR, turn it into
# `parked` (reported once per session, never blocking). A thread's fix can be staged behind an
# owner-only commit, and replying before it is pushed would turn the review gate green on a head
# without the fix (#825), so the agent can do nothing and the guard re-blocking only trains
# the operator to ignore it.
#
# Coverage is by thread ID. The gate's detail lines name a path, never an id, so for a PR with a
# live entry this reads the PR's unresolved thread ids itself (one GraphQL read, only then): every
# unresolved thread must have a live entry `<pr>#<id>`, and the finding lines must not outnumber
# those parked threads (that catches a non-thread finding, or a resolved-but-unanswered thread).
# A parked thread that was since resolved or answered therefore cannot vouch for a new one.
# Live means the entry's anchor equals the PR head read NOW. Every unreadable step (state file,
# head, thread ids, a truncated page) leaves the verdict untouched, i.e. fails closed.
_apply_parked_owner() {
	local owner="$1" name="$2" number="$3" head lines ids id parked=0 findings pf
	[ "$GATE_STATUS" = "problems" ] || return 0
	pf="$(dispatch_parked_file)" || return 0
	[ -e "$pf" ] || return 0 # nothing declared: no extra call for the common case
	head="$(gh pr view "$number" --repo "$owner/$name" --json headRefOid --jq .headRefOid 2>/dev/null)"
	lines="$(parked_owner_lookup thread "${number}#" "$head")" || return 0
	ids="$(_unresolved_thread_ids "$owner" "$name" "$number")" || return 0
	# A push between the head read and the id read would leave an entry anchored to the old head
	# vouching for threads on the new one; an unreadable re-read is empty and fails closed too.
	[ "$(gh pr view "$number" --repo "$owner/$name" --json headRefOid --jq .headRefOid 2>/dev/null)" = "$head" ] || return 0
	while read -r id; do
		[ -n "$id" ] || continue
		printf '%s\n' "$lines" | cut -f2 | grep -qxF -- "${number}#${id}" || return 0
		parked=$((parked + 1))
	done <<<"$ids"
	findings="$(printf '%s\n' "$GATE_DETAIL" | grep -c .)"
	[ "$parked" -ge "$findings" ] || return 0
	GATE_STATUS="parked"
	GATE_DETAIL="$(printf '%s\n' "$lines" | awk -F'\t' '{ print "  " $2 ": " $4 " (backup: " $5 ")" }')"
}

# _emit_verdict NUMBER PREFIX
# Prints the human-facing message for the current $GATE_STATUS/$GATE_DETAIL (set by a prior
# gate_pr_thread_state call) and returns the exit code the hook should use. A non-empty PREFIX
# marks a repo-wide finding, so the message never reads as if it came from the branch's own PR.
_emit_verdict() {
	local number="$1" prefix="$2"

	case "$GATE_STATUS" in
	unreadable)
		{
			echo "${prefix}PR #${number}: could NOT read the review threads (GitHub API unreachable"
			echo "after 3 attempts) — so their state is UNKNOWN, not clean."
			echo
			echo "Do not report this PR as finished on the strength of a check that never ran."
			echo "Re-read the threads when the API answers again."
		} >&2
		return 2
		;;
	running)
		# ⚠️ "Zero open threads" is only a VERDICT once the reviewers have finished. Measured on
		# blueprintx#186, threads read 0 and a CodeRabbit re-review opened SIX new ones thirty
		# seconds later — and the turn had already been reported as clean.
		{
			echo "${prefix}PR #${number}: every review thread is answered and resolved RIGHT NOW, but"
			echo "checks are still running — so that reading is a snapshot, not a verdict."
			echo
			echo "  still running: ${GATE_DETAIL}"
			echo
			echo "A reviewer bot posts its findings when its own check finishes. Wait for the"
			echo "checks to go terminal and re-read the threads before reporting this PR as clean."
		} >&2
		return 2
		;;
	pending_indefinite)
		# Not a verdict to wait out — a StatusContext PENDING with isRequired=false carries no
		# completion guarantee at all (dotfiles-linux-dev#491). Reported, never waited on.
		{
			echo "${prefix}PR #${number}: pending (no completion expected): ${GATE_DETAIL} —"
			echo "not a required context, so nothing promises it will ever resolve. Not blocking."
		} >&2
		return 0
		;;
	unreviewed)
		# Not a thread finding, and this hook only ever blocked on thread findings. The gate
		# gained this status with #505; the catch-all below would have reported "still has
		# unfinished review threads" for a PR with none, which is simply untrue. Reported so
		# the gap stays visible, never blocking -- an unreviewed PR is the reviewer-slot step's
		# problem, not a reason to refuse to end a turn.
		{
			echo "${prefix}PR #${number}: no reviewer has reported on this head yet — so its"
			echo "threads being empty is not yet a verdict. Not blocking."
		} >&2
		return 0
		;;
	clean)
		return 0
		;;
	parked)
		# Said once per session. exit 1 (via the return) surfaces stderr; 0 would discard it.
		parked_owner_announce_once "$NUDGE_SESSION_ID" threads "$GATE_DETAIL" || return 0
		# #1141: a repo-wide detail can span several PRs (`  <pr>#<thread>: ...` lines).
		local parked_prs scope
		parked_prs="$(printf '%s\n' "$GATE_DETAIL" | sed -n 's/^ *\([0-9][0-9]*\)#.*/\1/p' | sort -u | grep -c .)"
		scope="PR #${number}"
		[ "$parked_prs" -le 1 ] || scope="${parked_prs} PRs (first #${number})"
		{
			echo "${prefix}${scope}: every unfinished review thread is parked on the owner, not blocking:"
			echo
			printf '%s\n' "$GATE_DETAIL"
			echo
			echo "Said once per session. The declaration expires when the PR head moves"
			echo "(parked-owner.tsv, dotfiles-linux-dev#1139); a new finding blocks as usual."
		} >&2
		return 1
		;;
	delegated)
		# dotfiles-linux-dev#516: every remaining finding is answered-but-unresolved AND covered by a
		# live, same-session agent's declared surface. The orchestrator cannot resolve these
		# itself — the branch is checked out in the owning agent's worktree — so this is the
		# "correct work already happening" case the issue exists to stop re-blocking on.
		{
			echo "${prefix}PR #${number}: every remaining review-thread finding is delegated to a"
			echo "live, same-session agent whose declared file surface covers it — not blocking."
			echo
			printf '%s\n' "$GATE_DETAIL"
			echo
			echo "Re-check once that agent opens its PR; do not resolve these threads yourself."
		} >&2
		return 0
		;;
	problems | *)
		{
			echo "${prefix}PR #${number} still has unfinished review threads — do not stop here."
			echo
			printf '%s\n' "$GATE_DETAIL"
			echo
			echo "For each: verify the finding against the code (some are wrong — refute those with"
			echo "measurement), reply with what changed and why, then resolve the conversation."
			echo
			echo "Checked live. The CI check cannot be trusted for this: it is evaluated on push and"
			echo "on new comments, and NOTHING re-runs it when a thread is resolved."
		} >&2
		return 2
		;;
	esac
}

# _prune_stale_cache_entries DIR
# Deletes every cache file older than OPEN_THREADS_NUDGE_CACHE_TTL *
# OPEN_THREADS_NUDGE_CACHE_PRUNE_MULTIPLIER seconds (dotfiles-linux-dev#504). Entries are keyed by
# session id and a session never returns, so the deploy-time clear (install_hooks() ->
# invalidate_hook_caches(), #507) only handles the "logic changed" half -- a long-lived install
# still accumulates one file per session forever otherwise (measured: 11 entries, 3 repos, 5
# sessions, oldest several days stale). The multiplier (default 6, i.e. 30 min at the default
# 300s TTL) is deliberately looser than the TTL itself: an active session's entry is rewritten
# on every scan that finds its cache expired, so only a session that has genuinely gone quiet for
# several TTL windows is a prune candidate -- pruning at exactly 1x TTL would race a session whose
# Stop hook simply fires less often than the TTL. A file with an unreadable/missing `ts` is
# treated as maximally stale and pruned the same way, never kept on the strength of a parse error.
_prune_stale_cache_entries() {
	local dir="$1" max_age now f ts age
	[ -d "$dir" ] || return 0
	max_age=$((OPEN_THREADS_NUDGE_CACHE_TTL * OPEN_THREADS_NUDGE_CACHE_PRUNE_MULTIPLIER))
	now="$(date +%s)"
	for f in "$dir"/*; do
		[ -f "$f" ] || continue
		ts="$(jq -r '.ts // 0' "$f" 2>/dev/null)"
		[[ "$ts" =~ ^[0-9]+$ ]] || ts=0
		age=$((now - ts))
		# A future-dated ts (a backward clock correction, a copied cache dir) yields a NEGATIVE
		# age, which is not "very fresh" -- _repo_wide_scan already refuses such a file as a
		# cache hit, so keeping it here leaves an entry nothing will ever use and nothing will
		# ever delete while the clock stays behind it, defeating the growth bound this function
		# exists to enforce (dotfiles-linux-dev#514 review). Unusable and unprunable is the worst of
		# both, so an age outside [0, max_age) is pruned in either direction.
		if [ "$age" -lt 0 ] || [ "$age" -ge "$max_age" ]; then
			rm -f "$f"
		fi
	done
}

# _scan_cache_path SESSION_ID OWNER NAME
# Prints the cache file path, or fails (empty stdout, non-zero return) when there is no session
# id to key it by, or the cache directory cannot be created — either way the caller treats that
# as "no cache available" and scans fresh instead of erroring.
_scan_cache_path() {
	local session_id="$1" owner="$2" name="$3" dir
	[ -n "$session_id" ] || return 1
	dir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/open-threads-nudge"
	mkdir -p "$dir" 2>/dev/null || return 1
	_prune_stale_cache_entries "$dir"
	printf '%s/%s-%s_%s\n' "$dir" "$session_id" "$owner" "$name"
}

# _recheck_cached_pr OWNER NAME TRANSCRIPT CACHE_FILE SCAN_TS
# dotfiles-linux-dev#920: a cache hit about to nudge re-runs the gate for that ONE PR, because a PR
# still open can have had its threads answered inside the TTL (layouts-cvm#66: the stale verdict
# was replayed on three more Stops). Returns 0 when the verdict stands (blocking, refreshed detail
# kept under the original scan time; an unreadable re-check keeps the cached verdict, the existing
# fail-open behaviour). Returns 1 when the PR no longer blocks: the entry is dropped and the
# caller does a fresh scan. One gate call per Stop at most; TTL untouched (#423).
_recheck_cached_pr() {
	local owner="$1" name="$2" transcript="$3" cache="$4" scan_ts="$5"
	local old_status="$GATE_STATUS" old_detail="$GATE_DETAIL"

	gate_pr_thread_state "$owner" "$name" "$REPORT_NUMBER" "$ROSTER_FILE"
	if [ "$GATE_STATUS" = "unreadable" ]; then
		GATE_STATUS="$old_status"
		GATE_DETAIL="$old_detail"
		return 0
	fi
	[ "$GATE_STATUS" = "running" ] && _reclassify_running "$owner" "$name" "$REPORT_NUMBER"
	[ "$GATE_STATUS" = "problems" ] && _apply_delegation_filter "$transcript"
	# A cached blocking PR that is parked now falls to the branch below (entry dropped, rescan),
	# so it cannot shadow an unparked finding on a later PR.
	_apply_parked_owner "$owner" "$name" "$REPORT_NUMBER"

	case "$GATE_STATUS" in
	running | problems) ;;
	*)
		# Not blocking any more (clean, unreviewed, pending_indefinite, or delegated -- liveness is
		# never cached, #516). Caching "clean" here would hide every PR the original scan never
		# reached, so drop the entry and let the caller rescan.
		rm -f "$cache"
		REPORT_NUMBER=""
		GATE_STATUS="clean"
		GATE_DETAIL=""
		return 1
		;;
	esac
	# Keep the ORIGINAL scan time: re-stamping on every blocking Stop would defer the next
	# repo-wide scan indefinitely.
	jq -nc --arg n "$REPORT_NUMBER" --arg s "$GATE_STATUS" --arg d "$GATE_DETAIL" \
		--argjson ts "$scan_ts" \
		'{ts: $ts, number: (if ($n | length) > 0 then $n else null end), status: $s, detail: $d}' \
		>"$cache" 2>/dev/null || true
}

# _repo_wide_scan OWNER NAME SESSION_ID TRANSCRIPT
# Sets GATE_STATUS/GATE_DETAIL/REPORT_NUMBER to the FIRST non-clean open PR found (REPORT_NUMBER
# stays empty and GATE_STATUS=clean when every scanned PR is clean, or there are none), reusing
# a same-session cache when it is still fresh. Returns 1 only when the PR list itself could not
# be read — the caller's fail-open case.
_repo_wide_scan() {
	local owner="$1" name="$2" session_id="$3" transcript="$4" cache now ts age cached prs n state
	local saw_delegated=0 parked_n="" parked_detail=""

	cache="$(_scan_cache_path "$session_id" "$owner" "$name" 2>/dev/null)" || cache=""
	if [ -n "$cache" ] && [ -r "$cache" ]; then
		now="$(date +%s)"
		cached="$(cat "$cache" 2>/dev/null)"
		ts="$(printf '%s' "$cached" | jq -r '.ts // 0' 2>/dev/null)"
		[[ "$ts" =~ ^[0-9]+$ ]] || ts=0
		age=$((now - ts))
		if [ "$age" -ge 0 ] && [ "$age" -lt "$OPEN_THREADS_NUDGE_CACHE_TTL" ]; then
			REPORT_NUMBER="$(printf '%s' "$cached" | jq -r '.number // empty' 2>/dev/null)"
			GATE_STATUS="$(printf '%s' "$cached" | jq -r '.status // "clean"' 2>/dev/null)"
			GATE_DETAIL="$(printf '%s' "$cached" | jq -r '.detail // empty' 2>/dev/null)"

			# The cache can outlive the PR's own state (dotfiles-linux-dev#423) -- a merge inside the
			# TTL leaves a verdict naming a PR that is no longer open. Pay for exactly one live
			# re-check, and only when the cache is about to produce a nudge (REPORT_NUMBER set).
			if [ -n "$REPORT_NUMBER" ]; then
				state="$(gh pr view "$REPORT_NUMBER" --repo "$owner/$name" \
					--json state --jq .state 2>/dev/null)"
				if [ "$state" != "OPEN" ]; then
					REPORT_NUMBER=""
					GATE_STATUS="clean"
					GATE_DETAIL=""
					return 0
				fi
				_recheck_cached_pr "$owner" "$name" "$transcript" "$cache" "$ts" && return 0
				# Returned 1: the flagged PR no longer blocks, and the scan that cached it stopped
				# AT it, so the PRs after it were never read. Fall through to a fresh scan.
			else
				return 0
			fi
		fi
	fi

	prs="$(gh pr list --repo "$owner/$name" --state open --json number \
		--limit "$OPEN_THREADS_NUDGE_MAX_PRS" --jq '.[].number' 2>/dev/null)" || return 1

	REPORT_NUMBER=""
	GATE_STATUS="clean"
	GATE_DETAIL=""
	while read -r n; do
		[ -n "$n" ] || continue
		gate_pr_thread_state "$owner" "$name" "$n" "$ROSTER_FILE"
		# An unreadable answer fails OPEN here, and is never cached. The two paths differ
		# deliberately: the branch-scoped path above fails CLOSED because that PR is this
		# session's own work, while a transient GraphQL failure on some unrelated PR must not
		# block this stop — and caching it would extend one blip across the whole TTL.
		if [ "$GATE_STATUS" = "unreadable" ]; then
			return 1
		fi
		if [ "$GATE_STATUS" = "running" ]; then
			_reclassify_running "$owner" "$name" "$n"
		fi
		if [ "$GATE_STATUS" = "problems" ]; then
			_apply_delegation_filter "$transcript"
			_apply_parked_owner "$owner" "$name" "$n"
		fi
		# #1139: every finding on this PR is parked on the owner. Same "not the finding this scan
		# looks for" shape as delegated, so a parked PR cannot hide a real finding on a later one;
		# it is reported (once) only when nothing else blocks. Never cached, like delegated: the
		# entry's liveness is the PR head NOW. ponytail: a parked PR costs a full re-scan per
		# turn; cache it keyed by head if the GraphQL spend ever shows it.
		if [ "$GATE_STATUS" = "parked" ]; then
			saw_delegated=1
			# Accumulate every parked PR: the once-per-session marker hashes this text, so a
			# second parked PR is announced with the first, never hidden behind it.
			[ -n "$parked_n" ] || parked_n="$n"
			parked_detail="${parked_detail:+$parked_detail$'\n'}$GATE_DETAIL"
			continue
		fi
		# A non-required, indefinitely-PENDING status is not a reason to stop the scan here --
		# it never blocks, so it must not be mistaken for the one finding this scan is looking
		# for (dotfiles-linux-dev#491). Keep looking at the rest of the open PRs.
		if [ "$GATE_STATUS" = "pending_indefinite" ]; then
			continue
		fi
		# Same reasoning one status along: "nobody has reviewed PR #N yet" is not the open-thread
		# finding this scan looks for, and stopping the scan on it would hide a real finding on a
		# later PR behind an unreviewed earlier one.
		if [ "$GATE_STATUS" = "unreviewed" ]; then
			continue
		fi
		# dotfiles-linux-dev#516: every finding on this PR was delegated to a live, same-session agent
		# whose declared surface covers it -- same "not the finding this scan looks for" shape as
		# pending_indefinite/unreviewed above.
		if [ "$GATE_STATUS" = "delegated" ]; then
			saw_delegated=1
			continue
		fi
		if [ "$GATE_STATUS" != "clean" ]; then
			REPORT_NUMBER="$n"
			break
		fi
	done <<<"$prs"

	if [ -z "$REPORT_NUMBER" ] && [ -n "$parked_n" ]; then
		REPORT_NUMBER="$parked_n"
		GATE_STATUS="parked"
		GATE_DETAIL="$parked_detail"
	fi

	# dotfiles-linux-dev#516 (CodeRabbit review on PR #574): a "delegated" PR is excused only while its
	# agent is LIVE, and liveness is exactly the kind of fact a cache must not extend past its own
	# read -- the agent can complete or fail inside the TTL, and the cache-hit path above only
	# re-verifies PR openness, never re-derives delegation. Skipping the write here forces the
	# NEXT scan (whenever it happens) to re-check liveness fresh instead of replaying a stale
	# "clean" verdict for up to $OPEN_THREADS_NUDGE_CACHE_TTL seconds.
	if [ -n "$cache" ] && [ "$saw_delegated" -eq 0 ]; then
		jq -nc --arg n "$REPORT_NUMBER" --arg s "$GATE_STATUS" --arg d "$GATE_DETAIL" \
			--argjson ts "$(date +%s)" \
			'{ts: $ts, number: (if ($n | length) > 0 then $n else null end), status: $s, detail: $d}' \
			>"$cache" 2>/dev/null || true
	fi
	return 0
}

# _emit_labelled_verdict NUMBER PREFIX
# _emit_verdict with the repo judged named first (#1125): a verdict about the wrong repo reads as
# an answer, so every message says which repo it is about and where that came from. Silent
# verdicts (exit 0 with no message) stay silent.
_emit_labelled_verdict() {
	local err rc
	err="$(_emit_verdict "$@" 2>&1 >/dev/null)"
	rc=$?
	if [ -n "$err" ]; then
		{
			echo "open_review_threads_nudge: $LOOP_REPO_LABEL"
			echo
			printf '%s\n' "$err"
		} >&2
	fi
	return "$rc"
}

main() {
	local payload active number repo owner name session_id transcript

	payload="$(cat)"

	# Never block a stop that a hook already caused.
	active="$(printf '%s' "$payload" | jq -r '.stop_hook_active // false' 2>/dev/null)"
	[[ "$active" == "true" ]] && exit 0

	# dotfiles-linux-dev#516: the transcript is what makes "delegated to a live, same-session agent"
	# decidable at all -- empty is fine, _apply_delegation_filter/_delegated_agent_for_path both
	# fail closed (never delegated) on it.
	transcript="$(printf '%s' "$payload" | jq -r '.transcript_path // empty' 2>/dev/null)"
	NUDGE_SESSION_ID="$(printf '%s' "$payload" | jq -r '.session_id // empty' 2>/dev/null)"

	# The repo the loop ran for, never the ambient cwd alone (#1125): every git/gh call below
	# resolves its repo from the working directory, so move there once. loop_repo_resolve falls
	# back to the cwd, and says so.
	loop_repo_resolve "$transcript" "$PWD" || { loop_repo_unknown_message open_review_threads_nudge; exit 2; }
	cd "$LOOP_REPO_DIR" || exit 0

	git rev-parse --is-inside-work-tree >/dev/null 2>&1 || exit 0

	# Fast path: the current branch's own open PR. Unchanged from before #397 — a contributor
	# session on a feature branch still pays for exactly one gate call.
	number="$(gh pr view --json number,state -q 'select(.state=="OPEN") | .number' 2>/dev/null)"
	if [[ "$number" =~ ^[0-9]+$ ]]; then
		repo="$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null)" || exit 0
		owner="${repo%%/*}"
		name="${repo##*/}"
		[[ -n "$owner" && -n "$name" ]] || exit 0

		# ⚠️ FAIL CLOSED on an unreadable answer — see gate_pr_thread_state's own retry/partial-body
		# handling. Measured 2026-08-17: a run of HTTP 503s swallowed a thread reply, and the thread
		# then sat resolved with no reasoning recorded.
		gate_pr_thread_state "$owner" "$name" "$number" "$ROSTER_FILE"
		[ "$GATE_STATUS" = "running" ] && _reclassify_running "$owner" "$name" "$number"
		[ "$GATE_STATUS" = "problems" ] && _apply_delegation_filter "$transcript"
		_apply_parked_owner "$owner" "$name" "$number"
		_emit_labelled_verdict "$number" ""
		exit $?
	fi

	# No PR for this branch/HEAD (detached, or a branch with none) — the exact session shape
	# #397 reports as silent. Fall back to a repo-wide scan instead of exiting clean here.
	repo="$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null)" || exit 0
	owner="${repo%%/*}"
	name="${repo##*/}"
	[[ -n "$owner" && -n "$name" ]] || exit 0
	session_id="$(printf '%s' "$payload" | jq -r '.session_id // empty' 2>/dev/null)"

	_repo_wide_scan "$owner" "$name" "$session_id" "$transcript" || exit 0
	[ -n "$REPORT_NUMBER" ] || exit 0

	_apply_parked_owner "$owner" "$name" "$REPORT_NUMBER"
	_emit_labelled_verdict "$REPORT_NUMBER" "[repo-wide scan, no PR for this branch/HEAD] "
	exit $?
}

main "$@"
