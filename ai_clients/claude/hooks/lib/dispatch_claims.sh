#!/bin/bash
# Agent-vs-agent claims registry (dotfiles-linux-dev#405 scope 1 and 5).
#
# The free-surface gate (lib/free_surface.sh) and the planner (lib/dispatch_plan.py) both see
# only PRs and worktrees. Two agents dispatched in the SAME batch are invisible to each other
# until one of them opens a PR — there is no shared state saying "I am writing this file right
# now". This file is that state: one line per claimed path, appended under `flock` so a whole
# batch of agents racing the same path produces exactly one winner.
#
# Contract:
#
#   claim_files ISSUE PATH...
#       Atomic check-and-append. Prints exactly one of:
#           CLAIMED                     — every path is now this issue's, exclusively
#           HELD:<holder>:<path>        — refused; <holder> is `open-pr` or `#<issue>`
#           UNKNOWN                     — could not be decided (no flock, no git dir)
#       Returns 0 only on CLAIMED. Re-claiming a path this same issue already holds is
#       idempotent (it refreshes the timestamp), so a resumed agent is never blocked by itself.
#
#   release_claims ISSUE
#       Drops every line for ISSUE. Called when the agent's PR opens (the PR now holds the
#       paths, and the gate can see it) or when the agent stops without one.
#
#   dispatch_claimed_issues
#       Newline-separated issue numbers holding a live claim — the per-issue `in_flight` half
#       of dispatch_free_surface_guard.sh's coverage rule.
#
#   refresh_pr_held_paths OWNER REPO
#       Runs gate_free_surface ONCE and writes its held-path union to the registry directory.
#
#   claim_review_ask
#       The shared, cross-agent primary-rung review-ask budget (dotfiles-linux-dev#548). Atomic
#       check-and-stamp, prints exactly one of:
#           GRANTED    — go ahead and post the @coderabbitai ask
#           BUSY       — another reader already spent this window's ask
#           UNKNOWN    — could not be decided (no flock, no git dir); treat like BUSY
#       Returns 0 only on GRANTED.
#
# ⚠️ ONE gate read per round, never one per agent (dotfiles-linux-dev#405 scope 5). Measured
# 2026-09-17: 8 agents dispatched in one batch each ran `gate_free_surface` inside their own
# claim step; it compares every branch against the default branch (33 branches, one API call
# each) and the shared 5000/h GitHub quota hit 0 within seconds, twice. Every claim then failed
# closed — correctly — and the whole wave stalled. So `claim_files` makes no API call on the
# normal path: it reads `pr-held-paths.tsv`, which the orchestrator refreshes once per round with
# `refresh_pr_held_paths`, plus the registry itself.
#
# The one exception (#1091): a path that cache NOMINATES as open-PR-held is confirmed against the
# open PRs over REST before it is refused — the cache is stale between refreshes, and a holder
# that merged since is not a holder. Free paths still cost nothing; a refusal costs 1 + N reads
# (open-PR list, then each PR's files), and an unreadable read is UNKNOWN, never the cache's word.
# ponytail: the live read sees OPEN PRs only, while the cache also unions pushed branches with no
# PR; such a branch-only holder is covered by the local claims and `elsewhere` files instead.
#
# Both files live in `$(git rev-parse --git-common-dir)` — shared by every worktree of the
# repo (which is the point: the racing agents each have their own worktree) and never tracked.
#
# Fails CLOSED everywhere: an undecidable claim prints UNKNOWN and returns non-zero, because a
# claim that cannot be proven exclusive must not be treated as granted — that is the input that
# produces two agents in one file.
set -u
_gb_dir="${BASH_SOURCE[0]%/*}" # no slash (sourced by bare filename): the dir is cwd
[[ "$_gb_dir" == "${BASH_SOURCE[0]}" ]] && _gb_dir=.
source "$_gb_dir/gh_budget.sh"

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	echo "lib/dispatch_claims.sh is meant to be sourced, not executed." >&2
	exit 1
fi

DISPATCH_CLAIMS_GIT=/usr/bin/git

# Concurrency cap. The cap THROTTLES, it never drops an issue: dispatch_free_surface_guard.sh
# reports everything over it as queued, and demands it as soon as a slot frees. 8 because the
# session limit killed agents twice on 2026-09-17 (dotfiles-linux-dev#405 scope 3).
DISPATCH_MAX_CONCURRENT="${DISPATCH_MAX_CONCURRENT:-8}"

# A claim whose agent died without calling release_claims would otherwise wedge its paths — and
# a registry that reads "everything is in flight" forever is the #404 defect (a guard that never
# fires) with a different cause. ponytail: a wall-clock TTL, not a liveness probe, because no
# bash hook can read another process's state; an agent takes ~10 minutes, so 2h is ~12x slack.
# Upgrade path: drop the TTL the day the harness exposes a running-agent registry.
DISPATCH_CLAIM_TTL="${DISPATCH_CLAIM_TTL:-7200}"

# The token every UNDECLARED report is matched on — the shell half of a one-word contract whose
# other half is dispatch_plan.py's UNDECLARED_TOKEN (it emits, the guard greps). An issue with no
# declared surface is REPORTED, never assumed free. The CONVENTION itself (a fenced ```surface
# block today; a scope label once blueprintx#314 lands) is named in exactly one place, and it is
# not here: dispatch_plan.py's SURFACE_LABEL_PREFIX, the file that actually reads the issue.
# shellcheck disable=SC2034  # read by dispatch_free_surface_guard.sh, which sources this file
DISPATCH_UNDECLARED_TOKEN="UNDECLARED"

# dispatch_state_dir [REPO_DIR]
# The git common dir — shared by every worktree, never tracked. Empty output + non-zero when
# REPO_DIR is not a repo.
dispatch_state_dir() {
	local repo_dir="${1:-$PWD}" dir
	dir="$($DISPATCH_CLAIMS_GIT -C "$repo_dir" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)"
	[ -n "$dir" ] || return 1
	printf '%s\n' "$dir"
}

dispatch_claims_file() {
	local dir
	dir="$(dispatch_state_dir "${1:-$PWD}")" || return 1
	printf '%s/dispatch-claims.tsv\n' "$dir"
}

# No REPO_DIR parameter, unlike dispatch_claims_file: every caller works in the repo it is
# claiming for, and dispatch_state_dir already defaults to $PWD — a forwarded "${1:-$PWD}" was
# byte-for-byte the same call with an argument nobody passed (SC2120).
dispatch_pr_held_file() {
	local dir
	dir="$(dispatch_state_dir)" || return 1
	printf '%s/pr-held-paths.tsv\n' "$dir"
}

# dispatch_claims_lock
# A lock file of its own, never the registry. Locking the registry itself looks right and is
# broken: a writer replaces it by `mv` (the only way to rewrite it atomically), so the next
# claimer opens and locks the NEW inode while the current holder still holds the old one — two
# agents inside the critical section, which is exactly the race being prevented. This file is
# only ever locked, never rewritten, so every racer locks the same inode.
# Takes no REPO_DIR either, for the same reason as dispatch_pr_held_file above.
dispatch_claims_lock() {
	local dir
	dir="$(dispatch_state_dir)" || return 1
	printf '%s/dispatch-claims.lock\n' "$dir"
}

dispatch_elsewhere_file() {
	local dir
	dir="$(dispatch_state_dir)" || return 1
	printf '%s/elsewhere-held-paths.tsv\n' "$dir"
}

# _dispatch_forge_backoff ATTEMPT
_dispatch_forge_backoff() {
	case "$1" in
	1) echo 60 ;;
	2) echo 120 ;;
	3) echo 300 ;;
	*) echo 600 ;;
	esac
}

# _dispatch_forge_call KIND ARG
# gh first, then the REST API with the token; non-zero only when both fail.
# KIND is `get` (ARG = REST path of one object), `list` (ARG = REST path of an array, every page
# followed — a stream of arrays on stdout) or `graphql` (ARG = query).
_dispatch_forge_call() {
	local kind="$1" arg="$2" token="${GH_TOKEN:-${GITHUB_TOKEN:-}}" page=1 out
	if [ "$kind" = graphql ]; then
		gh_budget_log_spend 0 # one GraphQL request; cost unexposed (#922)
		gh api graphql -f query="$arg" 2>/dev/null && return 0
		[ -n "$token" ] || return 1
		# The header goes in on stdin (`-H @-`), never argv: argv is readable by every local user.
		gh_budget_log_spend 0 # one GraphQL request; cost unexposed (#922)
		curl -fsS -H @- -X POST \
			-d "$(jq -n --arg q "$arg" '{query:$q}')" https://api.github.com/graphql \
			<<<"Authorization: Bearer $token" 2>/dev/null
	elif [ "$kind" = list ]; then
		gh api "$arg" --paginate 2>/dev/null && return 0
		[ -n "$token" ] || return 1
		local sep='?'
		[[ "$arg" == *\?* ]] && sep='&' # ARG may already carry a query (`pulls?state=open`)
		while ((page <= 100)); do
			out="$(curl -fsS -H @- "https://api.github.com/$arg${sep}per_page=100&page=$page" \
				<<<"Authorization: Bearer $token" 2>/dev/null)" || return 1
			printf '%s\n' "$out"
			jq -e 'length >= 100' <<<"$out" >/dev/null || return 0
			page=$((page + 1))
		done
		return 1
	else
		gh api "$arg" 2>/dev/null && return 0
		[ -n "$token" ] || return 1
		curl -fsS -H @- "https://api.github.com/$arg" <<<"Authorization: Bearer $token" 2>/dev/null
	fi
}

# _dispatch_elsewhere_issues SLUG: In-progress cards and pushed -<issue> branches, minus local worktrees.
# Every read is validated before it is parsed: a failed fetch piped into jq is an empty success, and
# an empty list published as "nothing is held elsewhere" is the exact failure this file guards against.
# Pages are followed to the end; a card with more project items than one page fails the read closed.
_dispatch_elsewhere_issues() {
	local slug="$1" owner="${1%%/*}" repo="${1##*/}" cards="" page branches local_issues after="" cursor pages=0
	while :; do
		page="$(_dispatch_forge_call graphql "{repository(owner:\"$owner\",name:\"$repo\"){issues(states:OPEN,first:100$after){pageInfo{hasNextPage endCursor}nodes{number projectItems(first:20){pageInfo{hasNextPage}nodes{fieldValueByName(name:\"Status\"){... on ProjectV2ItemFieldSingleSelectValue{name}}}}}}}}")" || return 1
		jq -e '.data.repository.issues.nodes | type == "array"' <<<"$page" >/dev/null || return 1
		jq -e 'any(.data.repository.issues.nodes[]; .projectItems.pageInfo.hasNextPage == true) | not' <<<"$page" >/dev/null || return 1
		cards+="$(jq -r '.data.repository.issues.nodes[]
			| select(any(.projectItems.nodes[]?; .fieldValueByName.name == "In progress")) | .number' <<<"$page")"$'\n'
		jq -e '.data.repository.issues.pageInfo.hasNextPage == true' <<<"$page" >/dev/null || break
		cursor="$(jq -r '.data.repository.issues.pageInfo.endCursor // empty' <<<"$page")"
		pages=$((pages + 1))
		{ [ -n "$cursor" ] && ((pages < 100)); } || return 1
		after=",after:\"$cursor\""
	done
	branches="$(_dispatch_forge_call list "repos/$slug/branches")" || return 1
	jq -es 'length > 0 and all(.[]; type == "array")' <<<"$branches" >/dev/null || return 1
	local_issues="$($DISPATCH_CLAIMS_GIT worktree list --porcelain 2>/dev/null |
		sed -n 's#^branch refs/heads/.*-\([0-9][0-9]*\)$#\1#p')"
	{
		printf '%s' "$cards"
		jq -r '.[].name' <<<"$branches" | sed -n 's#.*-\([0-9][0-9]*\)$#\1#p'
	} | sed '/^$/d' | sort -un | awk 'NR == FNR { skip[$1]; next } !($1 in skip)' \
		<(printf '%s\n' "$local_issues") -
}

# _dispatch_forge_mark_pending PENDING ATTEMPTS NOW
_dispatch_forge_mark_pending() {
	printf '%s\t%s\n' "$(($2 + 1))" "$3" >"$1"
}

# refresh_elsewhere_held_paths OWNER REPO
# One forge read per round; claim_files stays API-free. Fallback and conflict rules: docs/.
# The new file is built under a name of its own (two worktrees can refresh at once) and is
# published, and forge-pending cleared, only after every read and the final move succeeded.
refresh_elsewhere_held_paths() {
	local slug="$1/$2" dir file pending attempts=0 last issues n raw body now tmp
	dir="$(dispatch_state_dir)" || return 1
	file="$dir/elsewhere-held-paths.tsv"
	pending="$dir/forge-pending"
	now="$(date +%s)"
	if [ -s "$pending" ]; then
		IFS=$'\t' read -r attempts last <"$pending"
		if ((now - last < $(_dispatch_forge_backoff "$attempts"))); then
			echo BACKOFF
			return 1
		fi
	fi
	issues="$(_dispatch_elsewhere_issues "$slug")" || {
		_dispatch_forge_mark_pending "$pending" "$attempts" "$now"
		return 1
	}
	tmp="$(mktemp "$file.XXXXXX")" || return 1
	while read -r n; do
		[ -n "$n" ] || continue
		{ raw="$(_dispatch_forge_call get "repos/$slug/issues/$n")" &&
			body="$(jq -er '.body // ""' <<<"$raw")"; } || {
			rm -f "$tmp"
			_dispatch_forge_mark_pending "$pending" "$attempts" "$now"
			return 1
		}
		# A token of only `*`/`?`/`/` has no literal path component and would hold every path
		# (#725): drop it here, once per token, and report it (same predicate as dispatch_plan.py).
		printf '%s\n' "$body" | awk -v n="$n" '/^```surface/{f=1;next} /^```/{f=0} f{gsub(/^[ \t\r]+|[ \t\r]+$/, "")}
			f && NF { if ($0 ~ /^[*?\/]*$/) { print "dispatch_claims: rejected surface token \047" $0 "\047 of #" n " (no literal path component)" > "/dev/stderr"; next } print n "\t" $0 }' \
			>>"$tmp"
	done <<<"$issues"
	mv -f "$tmp" "$file" || {
		rm -f "$tmp"
		_dispatch_forge_mark_pending "$pending" "$attempts" "$now"
		return 1
	}
	rm -f "$pending"
	_dispatch_report_conflicts "$file"
	return 0
}

# _dispatch_elsewhere_holders FILE PATH
# Distinct issues whose declared surface covers PATH: literally, or as a glob under the same
# fnmatch rule dispatch_plan.py applies to a surface token (`*` crosses `/`).
_dispatch_elsewhere_holders() {
	local n tok
	while IFS=$'\t' read -r n tok; do
		# Normally dropped (and reported) at write time; this covers a file written before that (#725).
		[[ "$tok" =~ ^[*?/]*$ ]] && continue
		# shellcheck disable=SC2053  # tok is a glob on purpose
		[[ "$2" == "$tok" || "$2" == $tok ]] && echo "$n"
	done <"$1" | sort -un
}

# _dispatch_report_conflicts FILE
# One CONFLICT line per (live local claim, other issue holding that path elsewhere).
_dispatch_report_conflicts() {
	local claims live issue path h
	claims="$(dispatch_claims_file)" || return 0
	live="$(_dispatch_live_claims "$claims")"
	[ -n "$live" ] || return 0
	while IFS=$'\t' read -r _ issue path; do
		for h in $(_dispatch_elsewhere_holders "$1" "$path"); do
			[ "$h" = "$issue" ] || printf 'CONFLICT:#%s:#%s:%s\n' "$issue" "$h" "$path"
		done
	done <<<"$live"
	return 0
}

# _dispatch_live_claims FILE
# FILE's lines with the expired ones dropped. Pruning on every read AND rewriting on every
# write keeps the TTL from needing a sweeper of its own.
_dispatch_live_claims() {
	local file="$1" now
	[ -s "$file" ] || return 0
	now="$(date +%s)"
	awk -F'\t' -v now="$now" -v ttl="$DISPATCH_CLAIM_TTL" \
		'NF == 3 && $1 ~ /^[0-9]+$/ && ($1 + ttl) > now' "$file"
}

# dispatch_live_claims [REPO_DIR]
# The public read of the registry: one `issue<TAB>path` line per live claim, never the epoch. This
# is the only reader a caller outside this file may use — the line format and the TTL rule stay
# here, so dispatch_plan.py (which calls this through bash) and both Stop guards share one
# definition of "live" (#1191). Non-zero when REPO_DIR is not a repo; an unreadable registry is
# empty output: nothing is known held.
dispatch_live_claims() {
	local claims
	claims="$(dispatch_claims_file "${1:-$PWD}")" || return 1
	_dispatch_live_claims "$claims" 2>/dev/null | cut -f2,3
	return 0
}

# dispatch_apply_held_claims CWD PLAN
# PLAN with every dispatchable issue whose surface holds a path that ANOTHER issue has live in
# the claims registry moved to `excluded` as `surface held by #<holder>` — claim_files's own
# HELD verdict, read-only, never claiming (dotfiles-linux-dev#1188). An unreadable registry
# returns PLAN unchanged: fail toward listing. Needs jq, which every caller already requires.
dispatch_apply_held_claims() {
	local live
	live="$(dispatch_live_claims "$1")" || { printf '%s' "$2"; return; }
	[ -n "$live" ] || { printf '%s' "$2"; return; }
	printf '%s' "$2" | jq -c --arg live "$live" '
		($live | split("\n") | map(split("\t") | select(length == 2) | {n: .[0], p: .[1]})) as $c
		| [(.dispatchable // [])[] | . as $x
			| {x: $x, h: ([$c[] | select(.n != ($x.issue | tostring) and (.p as $p | ($x.surface // []) | index($p)))] | first)}] as $r
		| .dispatchable = [$r[] | select(.h == null) | .x]
		| .excluded += [$r[] | select(.h != null) | {issue: .x.issue, reason: ("surface held by #" + .h.n)}]' 2>/dev/null ||
		printf '%s' "$2"
}

# _dispatch_cache_holds PR_HELD_FILE PATH — is PATH in the cached open-PR union?
_dispatch_cache_holds() {
	[ -s "$1" ] && cut -f2 "$1" | grep -qxF -- "$2"
}

# _dispatch_pr_slug — OWNER/REPO whose open PRs are read live: DISPATCH_PR_REPO, else the cwd's
# `origin` (github.com, https or ssh). Non-zero when neither names one.
_dispatch_pr_slug() {
	local url slug
	if [ -n "${DISPATCH_PR_REPO:-}" ]; then
		slug="$DISPATCH_PR_REPO"
	else
		url="$($DISPATCH_CLAIMS_GIT remote get-url origin 2>/dev/null)" || return 1
		slug="$(sed -E 's#\.git$##; s#^(git@github\.com:|(https?|ssh)://([^@/]+@)?github\.com[:/])##' <<<"$url")"
	fi
	[[ "$slug" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || return 1
	printf '%s\n' "$slug"
}

# _dispatch_open_pr_files SLUG
# Paths changed by every open PR of SLUG, read LIVE over REST (dotfiles-linux-dev#1091). Prints
# nothing and succeeds when no PR is open. Non-zero when any read fails or comes back malformed:
# an empty or non-array body is never "no open PRs", or a failed read would unfreeze every path.
_dispatch_open_pr_files() {
	local slug="$1" prs n page names files=""
	prs="$(_dispatch_forge_call list "repos/$slug/pulls?state=open")" || return 1
	jq -es 'length > 0 and all(.[]; type == "array" and all(.[]; (.number | type) == "number"))' <<<"$prs" >/dev/null || return 1
	for n in $(jq -r '.[].number' <<<"$prs"); do
		page="$(_dispatch_forge_call list "repos/$slug/pulls/$n/files")" || return 1
		# Every record needs a string filename (a `{}` would extract to `null`), and 3000 files is
		# GitHub's hard cap on this endpoint: a list that long may be truncated, so completeness
		# cannot be established (#1102).
		jq -es 'length > 0 and all(.[]; type == "array" and all(.[]; (.filename | type) == "string")) and ([.[][]] | length) < 3000' <<<"$page" >/dev/null || return 1
		names="$(jq -r '.[].filename' <<<"$page")" || return 1
		files+="$names"$'\n'
	done
	printf '%s' "$files"
}

# _dispatch_holder NOMINATED_PATHS LIVE_CLAIMS ISSUE PATH OPEN_PR_FILES
# Who holds PATH against ISSUE, or empty when nobody does. An open PR wins the report because
# it is the older, non-negotiable claim; a path this same ISSUE already holds is not a holder.
# NOMINATED_PATHS is the nomination claim_files already read, never a second read of the cache file
# (a refresh can replace it between the two reads). The cache only NOMINATES an open-PR holder; OPEN_PR_FILES (the live read) confirms it, so a PR
# that merged since the last refresh cannot refuse a claim (#1091).
_dispatch_holder() {
	local nominated="$1" live="$2" issue="$3" path="$4" open_files="$5"
	if printf '%s\n' "$nominated" | grep -qxF -- "$path" && printf '%s\n' "$open_files" | grep -qxF -- "$path"; then
		printf 'open-pr\n'
		return 0
	fi
	local elsewhere h
	elsewhere="$(dispatch_elsewhere_file)" || elsewhere=""
	if [ -s "$elsewhere" ]; then
		h="$(_dispatch_elsewhere_holders "$elsewhere" "$path" | grep -vxF -- "$issue" | head -n 1)"
		[ -z "$h" ] || {
			printf 'elsewhere#%s\n' "$h"
			return 0
		}
	fi
	printf '%s\n' "$live" | awk -F'\t' -v p="$path" -v me="$issue" \
		'$3 == p && $2 != me { print "#" $2; exit }'
}

# claim_files ISSUE PATH...
claim_files() {
	local issue="$1"
	shift
	[ "$#" -gt 0 ] || {
		echo "UNKNOWN"
		return 1
	}
	command -v flock >/dev/null 2>&1 || {
		echo "UNKNOWN"
		return 1
	}

	local claims pr_held lock live holder path now slug
	claims="$(dispatch_claims_file)" || {
		echo "UNKNOWN"
		return 1
	}
	pr_held="$(dispatch_pr_held_file)" || {
		echo "UNKNOWN"
		return 1
	}
	lock="$(dispatch_claims_lock)" || {
		echo "UNKNOWN"
		return 1
	}

	# The cache is stale until the next refresh, so a path it nominates is confirmed against the
	# open PRs live (#1091) — BEFORE the lock, so network latency never eats other racers'
	# DISPATCH_CLAIM_LOCK_WAIT. A path no cache line nominates costs no call at all, and an
	# unreadable live read is UNKNOWN, never the cache's word.
	local open_files="" nominated=""
	for path in "$@"; do
		_dispatch_cache_holds "$pr_held" "$path" && nominated+="$path"$'\n'
	done
	if [ -n "$nominated" ]; then
		slug="$(_dispatch_pr_slug)" && open_files="$(_dispatch_open_pr_files "$slug")" || {
			echo "UNKNOWN"
			return 1
		}
	fi

	# The lock is held across the read AND the append — that single critical section is the
	# whole mechanism. A check outside the lock followed by an append inside it grants the same
	# path to every racer, which is the bug this file exists to prevent.
	(
		flock -w "${DISPATCH_CLAIM_LOCK_WAIT:-10}" 9 || {
			echo "UNKNOWN"
			exit 1
		}

		live="$(_dispatch_live_claims "$claims")"
		for path in "$@"; do
			holder="$(_dispatch_holder "$nominated" "$live" "$issue" "$path" "$open_files")"
			if [ -n "$holder" ]; then
				printf 'HELD:%s:%s\n' "$holder" "$path"
				exit 1
			fi
		done

		now="$(date +%s)"
		{
			printf '%s\n' "$live" | awk -F'\t' -v me="$issue" 'NF == 3 && $2 != me'
			for path in "$@"; do
				printf '%s\t%s\t%s\n' "$now" "$issue" "$path"
			done
		} >"$claims.tmp"
		mv -f "$claims.tmp" "$claims"
		echo "CLAIMED"
	) 9>>"$lock"
}

# release_claims ISSUE
release_claims() {
	local issue="$1" claims lock
	command -v flock >/dev/null 2>&1 || return 1
	claims="$(dispatch_claims_file)" || return 1
	lock="$(dispatch_claims_lock)" || return 1
	[ -e "$claims" ] || return 0
	(
		flock -w "${DISPATCH_CLAIM_LOCK_WAIT:-10}" 9 || exit 1
		_dispatch_live_claims "$claims" | awk -F'\t' -v me="$issue" 'NF == 3 && $2 != me' >"$claims.tmp"
		mv -f "$claims.tmp" "$claims"
	) 9>>"$lock"
}

# dispatch_claimed_issues [REPO_DIR]
dispatch_claimed_issues() {
	local claims
	claims="$(dispatch_claims_file "${1:-$PWD}")" || return 1
	_dispatch_live_claims "$claims" | cut -f2 | sort -un
}

# The shared, cross-agent half of dev-loop.md step 4b item 4's "one ask per invocation on the
# primary rung" cap (dotfiles-linux-dev#548). That prose binds only the reader of the skill file — a
# dispatched subagent that asks for review on its own PR is invisible to it, so N subagents each
# asking once is an N-ask burst against CodeRabbit's one ACCOUNT-level quota. Measured 2026-09-27:
# four asks in five minutes (one orchestrator tick, three subagents) pushed the reviewer window
# from 11:22Z to 12:21Z although the orchestrator itself asked zero times that round.
#
# Scope is PER REPO, not per PR — the account quota the cap defends does not care which PR the
# ask was for, only how many landed. TTL is the step's own dedicated-tick cadence (`8,28,48 * * *
# * *` in dev-loop.md) rather than a fresh constant: a second ask inside the SAME tick window is
# the burst this cap exists to stop, and a later tick asking again is the legitimate re-spend
# dotfiles-linux-dev#477 already carved out for a BUSY/UNKNOWN slot.
DISPATCH_REVIEW_ASK_TTL="${DISPATCH_REVIEW_ASK_TTL:-1200}"
# A non-integer TTL (`abc`, `10m`) makes the `((…))` check below fail, which falls through to
# GRANTED — fail-open on the very budget this cap defends. Reset it rather than trust it.
[[ "$DISPATCH_REVIEW_ASK_TTL" =~ ^[0-9]+$ ]] || DISPATCH_REVIEW_ASK_TTL=1200

dispatch_review_ask_file() {
	local dir
	dir="$(dispatch_state_dir)" || return 1
	printf '%s/dispatch-review-ask.tsv\n' "$dir"
}

# claim_review_ask
# Atomic check-and-stamp for the shared one-ask budget. Prints exactly one of:
#     GRANTED   — no ask was recorded within DISPATCH_REVIEW_ASK_TTL; the stamp is now this
#                 call's — go ahead and post the @coderabbitai ask.
#     BUSY      — another reader (orchestrator or subagent) already spent this window's ask.
#     UNKNOWN   — could not be decided (no flock, no git dir); treat exactly like BUSY, never ask.
# Returns 0 only on GRANTED. Reuses claim_files's own lock (dispatch_claims_lock) rather than a
# second lock file of its own — a dedicated lock would let a claim_files writer and a
# claim_review_ask writer interleave across the two registries independently, which is the same
# race the single critical section above exists to prevent, just against a different pair of
# files.
claim_review_ask() {
	command -v flock >/dev/null 2>&1 || {
		echo "UNKNOWN"
		return 1
	}
	local file lock
	file="$(dispatch_review_ask_file)" || {
		echo "UNKNOWN"
		return 1
	}
	lock="$(dispatch_claims_lock)" || {
		echo "UNKNOWN"
		return 1
	}

	(
		flock -w "${DISPATCH_CLAIM_LOCK_WAIT:-10}" 9 || {
			echo "UNKNOWN"
			exit 1
		}

		local now stamp
		now="$(date +%s)"
		stamp=""
		if [ -s "$file" ]; then
			stamp="$(cat "$file" 2>/dev/null)"
		fi
		if [[ "$stamp" =~ ^[0-9]+$ ]] && ((now - stamp < DISPATCH_REVIEW_ASK_TTL)); then
			echo "BUSY"
			exit 1
		fi

		printf '%s\n' "$now" >"$file.tmp"
		mv -f "$file.tmp" "$file"
		echo "GRANTED"
	) 9>>"$lock"
}

# Parked on the owner (dotfiles-linux-dev#1139). Two Stop guards (uncommitted_worktree_guard.sh,
# open_review_threads_nudge.sh) re-blocked every turn on work only the owner can finish: a staged
# commit behind an owner-only gate, and the review thread whose fix is that commit. Neither could
# tell "abandoned" from "parked", so a guard cried wolf until the operator stopped reading it.
# This is the declaration, as DATA beside the claims registry, never session knowledge:
#
#   parked-owner.tsv, one line per parked item, six tab-separated fields:
#     kind     `worktree` or `thread`
#     target   worktree: its absolute toplevel path; thread: `<pr>#<thread-id>`
#     anchor   worktree: its HEAD sha; thread: the PR head sha, both at the moment of parking
#     reason   why it waits on the owner (tabs/newlines flattened to spaces)
#     backup   durable path holding the work (a patch, a branch)
#     epoch    when it was parked
#   A `worktree` line made by park_owner from a real checkout carries a seventh field,
#   `d:<path>\x1f<path>...`: the dirty paths at the moment of parking (#1141). The Stop guard
#   blocks on any dirty path outside that set, so unrelated dirt cannot hide behind the parked
#   work. A six-field line (a `thread`, or a worktree git could not be read in) has no set.
#
# An entry expires by ANCHOR, not by clock: once the worktree HEAD or the PR head no longer equals
# the anchor, the entry is ignored, because the owner acting (or anyone pushing) changed what was
# parked. Same lock as claim_files, for the reason claim_review_ask documents.
dispatch_parked_file() {
	local dir
	dir="$(dispatch_state_dir)" || return 1
	printf '%s/parked-owner.tsv\n' "$dir"
}

# parked_dirty_set DIR
# `d:` plus the dirty paths of DIR (tracked changes vs HEAD, staged or not, and untracked files)
# joined by 0x1f; empty when DIR is no readable checkout. Real git, never the rtk proxy.
parked_dirty_set() {
	local dir="${1:-}" paths
	paths="$({
		/usr/bin/git -C "$dir" diff --name-only -z HEAD 2>/dev/null
		# Index-only change (staged, worktree copy back at HEAD): in neither diff HEAD nor others.
		/usr/bin/git -C "$dir" diff --cached --name-only -z HEAD 2>/dev/null
		/usr/bin/git -C "$dir" ls-files --others --exclude-standard -z 2>/dev/null
	} | tr '\0' '\037')" || return 0
	[ -n "$(/usr/bin/git -C "$dir" rev-parse --git-dir 2>/dev/null)" ] || return 0
	printf 'd:%s' "$paths"
}

# park_owner KIND TARGET ANCHOR REASON BACKUP
# Prints PARKED (return 0) or UNKNOWN (return 1: a field is empty, no flock, no git dir).
# Re-parking a KIND+TARGET replaces its line. ANCHOR must be a hex sha of 7-64 chars: anything
# else (a tab, a newline) would make the line fail the six-field check and be silently ignored.
park_owner() {
	local kind="${1:-}" target="${2:-}" anchor="${3:-}" reason="${4:-}" backup="${5:-}"
	local file lock f
	for f in "$target" "$anchor" "$reason" "$backup"; do
		[ -n "$f" ] || kind=""
	done
	[[ "$anchor" =~ ^[0-9a-f]{7,64}$ ]] || kind=""
	[[ "$kind" == worktree || "$kind" == thread ]] || {
		echo "UNKNOWN"
		return 1
	}
	command -v flock >/dev/null 2>&1 || {
		echo "UNKNOWN"
		return 1
	}
	file="$(dispatch_parked_file)" && lock="$(dispatch_claims_lock)" || {
		echo "UNKNOWN"
		return 1
	}
	# Flatten, never `<<<` (a herestring's trailing newline would become a trailing space).
	target="$(printf '%s' "$target" | tr '\t\n\r' '   ')"
	reason="$(printf '%s' "$reason" | tr '\t\n\r' '   ')"
	backup="$(printf '%s' "$backup" | tr '\t\n\r' '   ')"
	local dirty=""
	[[ "$kind" != worktree ]] || dirty="$(parked_dirty_set "$target")"
	(
		flock -w "${DISPATCH_CLAIM_LOCK_WAIT:-10}" 9 || {
			echo "UNKNOWN"
			exit 1
		}
		# Read the old lines BEFORE touching anything: a failed read must keep the old file,
		# never replace it with only the new line. An absent registry is a valid empty one.
		local kept=""
		if [ -e "$file" ]; then
			[ -f "$file" ] || {
				echo "UNKNOWN"
				exit 1
			}
			# ENVIRON, never -v: awk -v would interpret a backslash in the target.
			kept="$(PK="$kind" PT="$target" awk -F'\t' '!($1 == ENVIRON["PK"] && $2 == ENVIRON["PT"])' "$file" 2>/dev/null)" || {
				echo "UNKNOWN"
				exit 1
			}
		fi
		{
			[ -z "$kept" ] || printf '%s\n' "$kept"
			printf '%s\t%s\t%s\t%s\t%s\t%s%s\n' "$kind" "$target" "$anchor" "$reason" "$backup" \
				"$(date +%s)" "${dirty:+$'\t'$dirty}"
		} >"$file.tmp" && mv -f "$file.tmp" "$file" || {
			rm -f "$file.tmp"
			echo "UNKNOWN"
			exit 1
		}
		echo "PARKED"
	) 9>>"$lock"
}

# parked_owner_lookup KIND TARGET ANCHOR
# ANCHOR is the CURRENT worktree HEAD / PR head. Prints every live matching line and returns 0;
# returns 1 when nothing is parked (also: an empty argument, which must never match) and 2 when the
# file exists but cannot be read, so a caller can fail CLOSED on 2. A TARGET ending in `#` matches
# every thread of that PR (`1321#`). No lock: a writer replaces the file by mv, so a reader sees
# the old file or the new one, never half of either.
parked_owner_lookup() {
	local kind="${1:-}" target="${2:-}" anchor="${3:-}" file out
	[ -n "$kind" ] && [ -n "$target" ] && [ -n "$anchor" ] || return 1
	file="$(dispatch_parked_file)" || return 1
	[ -e "$file" ] || return 1
	[ -f "$file" ] && [ -r "$file" ] || return 2
	# ENVIRON, never -v: awk -v would interpret backslashes inside a path.
	out="$(PK="$kind" PT="$target" PA="$anchor" awk -F'\t' '
		BEGIN { k = ENVIRON["PK"]; t = ENVIRON["PT"]; a = ENVIRON["PA"]; pre = (substr(t, length(t)) == "#") }
		(NF == 6 || NF == 7) && $1 == k && $3 == a && ($2 == t || (pre && substr($2, 1, length(t)) == t))' "$file")" || return 2
	[ -n "$out" ] || return 1
	printf '%s\n' "$out"
}

# parked_owner_announce_once SESSION_ID LABEL LINES
# The once-per-session half, same marker idea as round_dispatch_guard.sh's announce_no_planner: the
# marker is keyed by session AND by the parked lines, so a second, different parked item is still
# said out loud once. Returns 0 when this call is the first (the caller prints, then exits 1,
# because exit 0 discards stderr), 1 when it was already said.
parked_owner_announce_once() {
	local session="${1:-nosession}" label="$2" lines="$3" marker
	marker="${TMPDIR:-/tmp}/parked_owner.${label}.${session//[^A-Za-z0-9_-]/_}.$(printf '%s' "$lines" | cksum | cut -d' ' -f1).announced"
	# Markers are per session and never reused, so anything older than a day is dead weight.
	find "${TMPDIR:-/tmp}" -maxdepth 1 -name 'parked_owner.*.announced' -mtime +1 -delete 2>/dev/null
	[ -e "$marker" ] && return 1
	: >"$marker" 2>/dev/null
	return 0
}

# refresh_pr_held_paths OWNER REPO
# The ONE gate read per round (scope 5). Requires lib/free_surface.sh to be sourced already —
# it is the gate's own file and this one does not duplicate it. Writes `<holder>\t<path>`.
#
# ponytail: the holder column is the literal `open-pr`, not a PR number — gate_free_surface
# returns a flat, deduped union across every open PR and every pushed-branch-without-a-PR, with
# no per-PR attribution. A refused agent needs the PATH (that is what it cannot write);
# `gh pr list --search <path>` finds the number. Upgrade path: per-PR attribution inside
# _free_held_paths, if a caller ever needs the number itself.
refresh_pr_held_paths() {
	local owner="$1" repo="$2" pr_held
	declare -F gate_free_surface >/dev/null 2>&1 || return 1
	pr_held="$(dispatch_pr_held_file)" || return 1
	gate_free_surface "$owner" "$repo" || return 1
	printf '%s\n' "$FREE_HELD_PATHS" | sed '/^$/d' | sed 's/^/open-pr\t/' >"$pr_held.tmp"
	mv -f "$pr_held.tmp" "$pr_held"
}
