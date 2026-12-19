"""Compute the non-colliding dispatch set for round_dispatch_guard.sh (dotfiles-linux-dev#433).

Invoked with NO arguments, from the current working directory — a checkout of the target
repo, the same convention round_dispatch_guard.sh's own ``python3 "$PLANNER"`` call relies
on (it never ``cd``s anywhere first). Prints exactly one JSON object to stdout::

    {"dispatchable": [{"issue": 433, "surface": ["a/b.py"]}],
     "excluded":     [{"issue": 426, "reason": "..."}]}

Collision is agent-vs-agent, never agent-vs-open-PR (dotfiles-linux-dev#433; review findings on PR
#476). The held set fed to ``free_classify_files`` (``lib/free_surface.sh``, #340) is built by
``gate_live_agent_surface`` (same file, dotfiles-linux-dev#572) — called via a subprocess, the same way
``run_gate()`` below shells out to ``gate_free_surface`` — never from ``gate_free_surface``'s own
``FREE_HELD_PATHS``, which unions every open PR's files regardless of whether an agent is still
live on it (a frozen/idle open PR would otherwise suppress dispatch of an unrelated candidate).
Before #572 this script re-walked ``git worktree list`` itself, a second, independently-drifting
copy of the same "which branches are live agents" notion ``hooks/lib/worktree_fanout.sh`` and
``free_surface.sh`` both already owned — and one that never gained #551's forge-confirmed
dead-worktree exclusion, so a merged/closed PR's worktree kept suppressing dispatch here long
after ``free_surface.sh`` learned better. ``gate_free_surface`` is still called for its OTHER
answer: the claimed-issue check (``FREE_UNCLAIMED_ISSUES``) is deliberately
agent-vs-{open,merged}-PR, a different question ("is this issue already being delivered") that
this script leaves untouched. Collapsing ``would-need-a-held-file`` into ``held`` was the specific
bug that hid 97% of a free directory behind a directory-level summary (#340); the mapping below
keeps all three classify states apart on purpose.

An issue's file surface is declared as a fenced ```surface block in its body — the
convention dotfiles-linux-dev#426 formalises with an issue-template requirement; here it is
read, not enforced. An issue with no such block, or an empty one, is reported UNDECLARED,
never "collides with nothing": it is excluded with its own named reason (``UNDECLARED_REASON``,
which leads with the token so a consumer can tell it apart by prefix, not by prose), same as one
whose surface is held.

A glob token in a declared surface is matched against the local checkout tree AND the
live-agent held-paths set (dotfiles-linux-dev#433 finding 3): a live agent's own branch can hold a
file matching the token that never reaches this checkout, and would otherwise read as free.

Because each issue is classified independently, two issues can both come back individually
free while declaring an overlapping path (dotfiles-linux-dev#433 finding 4). ``select_disjoint`` runs
a second, deterministic GREEDY pass — smallest surface first, ties by issue number — reserving
each selected candidate's paths before the next is considered. This is not an optimal
maximum-cardinality solver; #433 explicitly does not require one.

A PR that NAMES an issue (``#N`` in its title or body) without GitHub counting it in
``closingIssuesReferences`` is a third signal, distinct from both "claimed" and "held"
above (dotfiles-linux-dev#413): ``closingIssuesReferences`` only answers "will merging this PR
close issue N", never "does this PR's own text talk about issue N at all" — a missing
``Closes`` line or a deliberate stacked follow-up both look identical to the unclaimed
check, and either way dispatching N risks a duplicate PR against real, in-review work.
Measured on #361/PR#514: ``closingIssuesReferences`` was empty while the PR body named
#361 five times, and the free-surface gate reported #361 as free. ``mentioned_without_
closing`` catches this with its own ``gh pr list`` read (title+body text, never a branch
name) and excludes the issue with the referencing PR named, rather than silently
offering it as a candidate.

Fails LOUD, not closed-and-quiet, on anything that breaks the read itself (``gh`` missing, not
authenticated, a malformed response, or an open-issue count at/above the 500-issue cap
``gate_free_surface``'s own claimed-issue read shares — dotfiles-linux-dev#433 finding 2, LATENT on
this repo's ~33 open issues): an uncaught exception prints a traceback to stderr and nothing
parseable to stdout, which is exactly what round_dispatch_guard.sh's own shape check reads as
UNREADABLE and blocks on. A *recoverable* gate failure (a rate limit, a bad compare, or the
live-agent worktree walk itself failing) is different: it is surfaced as a named UNKNOWN
exclusion reason on every open issue — still a valid, still fail-closed JSON object.

A blocked issue is excluded too (dotfiles-linux-dev#560): a `state:blocked` label or an open native
`issues/<n>/dependencies/blocked_by` entry reports "dispatchable" a candidate no agent's PR could
ever land. Blocked state is read in that order — native relation first (authoritative; it is
what GitHub itself resolves on close), the label second — and reported as its own reason,
distinct from ``UNDECLARED``: an issue can be blocked with or without a declared surface, and
collapsing the two hides which is true. The native read reuses ``roadmap_unblock.sh``'s own
``_ru_native_blockers`` (sourced, never re-derived) so a fix to that function's pagination or
parsing reaches this planner automatically instead of drifting from it. A board-only
``Status = Blocked`` (no label, no native dependency) is deliberately NOT a third source here —
that mismatch is `roadmap_unblock.sh`'s own reconciliation gap to close, not a signal this
planner re-derives. A native-blocker read failure is UNKNOWN and excluded, never "not blocked".

A native PARENT issue (REST ``sub_issues_summary.total > 0``) is excluded with its own named
reason, ``PARENT:`` (dotfiles-linux-dev#813): it never owns files — its children declare the
surface and it closes when they do — so demanding a ```surface block on it (UNDECLARED) is a stop
that never clears. The summary rides on the same REST list read as the labels, so it costs no
extra call; a record whose summary is missing or malformed is UNKNOWN, never "not a parent". A
parent whose children are all closed is reported "ready to close" — report only, never closed here.
"""

from __future__ import annotations

import concurrent.futures
import fnmatch
import functools
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

from gh_latch import is_rate_limit_refusal, latch_on_refusal, log_spend, refuse_if_latched
from open_pr_pages import read_open_prs

LIB_DIR = Path(__file__).resolve().parent
FREE_SURFACE_SH = LIB_DIR / "free_surface.sh"
ROADMAP_UNBLOCK_SH = LIB_DIR / "roadmap_unblock.sh"
GH_TIMEOUT = 20
# Overall budget for the serial per-PR file reads behind the hot-file rule. round_dispatch_guard.sh
# kills the whole planner at 60s, which would leave NO per-issue exclusion; staying well under
# it lets the existing hot_read_failed path exclude the affected candidates by name instead.
# DISPATCH_HOT_READ_BUDGET overrides it (tests).
HOT_READ_BUDGET = 30.0
# The gate pages EVERY PR the repo has ever had (open and closed, 100 per serial GraphQL request),
# so its cost grows with PR history, not the open board: filings-cvm (218 PRs, 3 pages) timed out
# three runs in a row at the old 25s (#960). 45s stays under round_dispatch_guard's 60s kill.
# DISPATCH_PLAN_GATE_TIMEOUT overrides it, like DISPATCH_PLAN_GH_TIMEOUT does for each gh call.
GATE_TIMEOUT = float(os.environ.get("DISPATCH_PLAN_GATE_TIMEOUT", "45"))
# The Stop guards kill this process at ROUND_DISPATCH_PLANNER_TIMEOUT / DISPATCH_GUARD_PLANNER_TIMEOUT
# (60s each), and the reads before the gate already spent part of that. A gate that outlives the
# kill never gets to report UNKNOWN, so each gate call is capped to what is left of the planner's
# budget minus PLAN_EMIT_RESERVE for printing the plan (PR #973 review).
PLANNER_BUDGET = min(
	float(os.environ.get("ROUND_DISPATCH_PLANNER_TIMEOUT", "60")),
	float(os.environ.get("DISPATCH_GUARD_PLANNER_TIMEOUT", "60")),
)
PLAN_EMIT_RESERVE = 3.0
_STARTED = time.monotonic()


def budget_timeout(cap: float) -> float:
	"""``cap``, capped to the planner budget still unspent (minus ``PLAN_EMIT_RESERVE``).

	Returns ``0.0`` when under 1s is left: the caller then SKIPS its read (UNKNOWN), because running
	it on a floor would let the guard's kill land before the plan is emitted (PR #973 review).
	"""
	remaining = PLANNER_BUDGET - PLAN_EMIT_RESERVE - (time.monotonic() - _STARTED)
	return min(cap, remaining) if remaining >= 1.0 else 0.0


def gate_timeout() -> float:
	"""The gate's own timeout, capped to the planner budget still unspent."""
	return budget_timeout(GATE_TIMEOUT)
# One `_ru_native_blockers` call per open issue, run DISPATCH_PLAN_BLOCKED_JOBS (default 8) at a
# time inside a single subprocess. Read serially, ~0.35s per issue made 130 open issues cost ~45s
# and blow the planner budget, turning every issue UNKNOWN (#1215).
BLOCKED_TIMEOUT = 120

# The label this repo's board triad (dotfiles-linux-dev#369/#528) uses for a blocked issue —
# `_ru_unblock` in roadmap_unblock.sh adds/removes the very same string.
BLOCKED_LABEL = "state:blocked"

# A human-in-the-loop issue is never dispatchable (dotfiles-linux-dev#711). It is excluded here,
# where the labels are already fetched, so every plan consumer agrees; the token leads the reason
# for the same prefix contract as UNDECLARED_TOKEN (dispatch_free_surface_guard.sh greps it).
HITL_LABEL = "hitl"
HITL_TOKEN = "HITL"
HITL_REASON = f"{HITL_TOKEN}: '{HITL_LABEL}' label set — needs a human, never dispatched"

# gate_free_surface's own `gh issue list --state open --limit 500` cap (free_surface.sh) — not
# editable from here (dotfiles-linux-dev#433 finding 2, see module docstring).
FREE_SURFACE_ISSUE_CAP = 500

# open_prs()'s own read ceiling, and the truncation-detection cap `build_plan` checks its read
# against (PR #506 review): a truncated read can miss an open PR that mentions a later issue,
# reading that issue as unmentioned rather than held — the same failure shape #433 finding 2
# names for the issue read above, so it gets the same fix (fail loud at the cap, never silently
# treat a possibly-truncated list as complete).
OPEN_PR_LIST_CAP = 200

SURFACE_BLOCK_RE = re.compile(r"```surface\s*\n(.*?)```", re.DOTALL)
GLOB_CHARS = ("*", "?", "[")

# The one place an issue's declared-surface convention is named (dotfiles-linux-dev#405 scope 2).
# Today it is the fenced ```surface block above (dotfiles-linux-dev#426). blueprintx#314 will move it
# to a scope LABEL; that format does NOT exist yet and is deliberately not invented here.
# When #314 lands, the label prefix is set below and ``declared_surface`` learns to read it —
# one edit, in one file, because nothing else re-states the convention.
SURFACE_LABEL_PREFIX = ""

# An issue with no declared surface is REPORTED, never assumed free — it is neither dispatchable
# nor quietly dropped. The token leads the reason so a consumer can tell this exclusion apart
# from a real collision by prefix rather than by prose: dispatch_free_surface_guard.sh greps for
# it (and keeps its own copy in lib/dispatch_claims.sh's DISPATCH_UNDECLARED_TOKEN, the shell
# side of this same one-word contract).
UNDECLARED_TOKEN = "UNDECLARED"
UNDECLARED_REASON = (
	f"{UNDECLARED_TOKEN}: no declared file surface (no ```surface block in the issue body) — "
	"declare the surface and this issue becomes dispatchable; it is never assumed free"
)

# A native parent issue (one with sub-issues) is excluded, never asked for a file surface
# (dotfiles-linux-dev#813). The ``PARENT:`` token leads the reason like UNDECLARED_TOKEN so
# dispatch_free_surface_guard.sh can tell it apart by prefix; the unreadable form deliberately
# does NOT start with ``PARENT:`` (and carries UNKNOWN, which the guard already fails closed on).
PARENT_TOKEN = "PARENT"
PARENT_UNKNOWN_REASON = (
	"parent-state UNKNOWN (sub_issues_summary missing or malformed) — never assumed dispatchable"
)

# Open-PR overlap on a declared hot file (dotfiles-linux-dev#714, owner option (c)) is the one
# open-PR overlap that blocks dispatch; the token leads the reason like UNDECLARED_TOKEN. All
# other open-PR overlap stays the #433 merge-risk annotation.
HOT_TOKEN = "HOT-FILE"
HOT_UNKNOWN_REASON = (
	f"{HOT_TOKEN}: open-PR files UNREADABLE (gh api pulls/<n>/files failed) — surface touches a "
	"declared hot file, never assumed free"
)

# #991: the gate is two scripts so the network half can overlap the local worktree walk. The
# claimed-issues read (serial GraphQL paging over every PR) needs nothing from the walk, and the
# classification needs nothing from the network, so neither waits for the other.
#
# Half 1 (network): gate_free_surface, for FREE_UNCLAIMED_ISSUES only.
_CLAIMED_SCRIPT = r"""
set -eu
owner="$1"; repo="$2"; free_surface_sh="$3"
# shellcheck source=/dev/null
source "$free_surface_sh"

# Same per-call timeout dispatch_free_surface_guard.sh already wraps gh in — a Stop hook is
# synchronous and gh has no default request deadline of its own.
gh() { timeout "${DISPATCH_PLAN_GH_TIMEOUT:-15}" gh "$@"; }

# dotfiles-linux-dev#607: gate_free_surface's agent-vs-open-PR held set was never read here (the
# live-agent set replaces it, #433 finding 1), yet computing it costs one `gh pr view` per open PR
# plus one compare per pushed branch. Only FREE_UNCLAIMED_ISSUES is wanted, so skip the dead half.
# The gate's fail-closed path is unchanged: an unreadable claimed-issues read still returns unknown.
_free_held_paths() { :; }

if ! gate_free_surface "$owner" "$repo"; then
	echo "GATE_STATUS:unknown"
	exit 0
fi
echo "GATE_STATUS:ok"
printf '%s\n' "$FREE_UNCLAIMED_ISSUES"
"""

# Half 2 (local, no network): classify every request against the caller's live-agent held set
# (#433 finding 1) rather than gate_free_surface's own.
# stdin: the live-agent held paths, one per line, then a lone "===REQUESTS===" line, then every
# classify request as issue<TAB>file1|file2|... .
_CLASSIFY_SCRIPT = r"""
set -eu
free_surface_sh="$1"
# shellcheck source=/dev/null
source "$free_surface_sh"

live_held=""
while IFS= read -r line; do
	[ "$line" = "===REQUESTS===" ] && break
	live_held="$(printf '%s\n%s' "$live_held" "$line")"
done
mapfile -t requests

FREE_STATUS="ok"
FREE_HELD_PATHS="$(printf '%s\n' "$live_held" | sed '/^$/d' | sort -u)"

for line in "${requests[@]}"; do
	[ -n "$line" ] || continue
	issue="${line%%$'\t'*}"
	files="${line#*$'\t'}"
	IFS='|' read -r -a filearr <<<"$files"
	verdict="$(free_classify_files "${filearr[@]}")"
	printf '%s\t%s\n' "$issue" "$verdict"
done
"""


def _run(cmd: list[str], timeout: float = GH_TIMEOUT) -> str:
	"""Run a command and return its stripped stdout.

	Raises on any non-zero exit or timeout, deliberately: a broken read here must surface as
	this script's own failure (see the module docstring's "fails loud" note), never as a
	silently empty answer.
	"""
	result = subprocess.run(  # noqa: S603 - fixed argv lists, no shell, no user input
		cmd, capture_output=True, text=True, timeout=timeout, check=True
	)
	return result.stdout.strip()


# Anchored on the HOST, not just the shape: a bare `[:/]owner/name` tail also matches
# git@gitlab.com:team/project.git and would hand build_plan() a slug it then queries GitHub for —
# a plausible answer about a repository that is not this checkout (PR #545 review, Major). Any
# other origin falls through to `gh repo view`, which is the documented fallback and answers
# correctly for a GitHub Enterprise host this pattern deliberately does not try to guess.
SLUG_RE = re.compile(
	r"^(?:(?:https?|ssh|git)://)?(?:[^@/]+@)?github\.com[:/]([^/:]+)/([^/]+?)(?:\.git)?/?$"
)


def repo_slug() -> str:
	"""Return ``owner/name`` for the repo rooted at the current working directory.

	Read from the local ``origin`` remote, not from the forge. The slug is a LOCAL fact and this
	was the first call ``build_plan()`` made, so asking GitHub for it made the whole planner
	unreadable during a GraphQL outage: ``gh repo view --json`` routes through GraphQL, and when
	that surface is refused the planner died here with an uncaught CalledProcessError, before it
	had read a single issue (dotfiles-linux-dev#534). Measured 2026-09-27: GraphQL refused every call
	for over half an hour while ``git remote get-url`` answered instantly and REST was healthy.

	``gh repo view`` stays as the fallback for the one case the remote cannot answer — a checkout
	with no ``origin``, or a URL shape this does not match — so a working setup never regresses.
	"""
	try:
		url = _run(["git", "remote", "get-url", "origin"])
	except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
		url = ""
	match = SLUG_RE.search(url)
	if match:
		return f"{match.group(1)}/{match.group(2)}"
	return _run(["gh", "repo", "view", "--json", "nameWithOwner", "-q", ".nameWithOwner"])


def repo_root() -> Path:
	"""Return the working tree root, for expanding a declared surface's glob tokens."""
	return Path(_run(["git", "rev-parse", "--show-toplevel"]))


# dotfiles-linux-dev#572: calls gate_live_agent_surface (free_surface.sh) via a subprocess, the same
# way run_gate() above already shells out to gate_free_surface — ONE liveness notion shared by
# both callers, rather than a second walk in Python that can (and did) drift from the shell
# gate's own dead-worktree exclusion (dotfiles-linux-dev#551/#572). The gate resolves its own default
# branch from the local repo's `origin` remote, so this script no longer needs a separate
# `gh api repos/{slug} --jq .default_branch` call of its own.
_LIVE_AGENT_GATE_SCRIPT = r"""
set -eu
root="$1"; free_surface_sh="$2"
# shellcheck source=/dev/null
source "$free_surface_sh"

# Same per-call timeout run_gate() already wraps gh in.
gh() { timeout "${DISPATCH_PLAN_GH_TIMEOUT:-15}" gh "$@"; }

if ! gate_live_agent_surface "$root"; then
	echo "LIVE_AGENT_STATUS:unknown"
	exit 0
fi
echo "LIVE_AGENT_STATUS:ok"
printf '%s\n' "$LIVE_AGENT_PATHS"
"""


def live_agent_held_paths(root: Path) -> tuple[bool, list[str]]:
	"""Return ``(ok, held_paths)`` — files any OTHER live-agent worktree's branch has changed
	relative to the repo's default branch (dotfiles-linux-dev#433 finding 1), via
	``gate_live_agent_surface`` (``hooks/lib/free_surface.sh``, dotfiles-linux-dev#572).

	Delegating here — instead of this script re-walking ``git worktree list --porcelain``
	itself — is what gives this planner the same dead-worktree exclusion
	``gate_live_agent_surface`` already has (dotfiles-linux-dev#551, and the ancestor extension added
	for dotfiles-linux-dev#572): one shared, tested implementation of "is this worktree a live writer",
	never a second one that can independently drift.

	``ok=False`` on anything that leaves liveness undetermined (``gate_live_agent_surface``
	itself returning non-zero, a timeout, or a malformed reply) — never silently read as zero
	held paths, i.e. free.
	"""
	timeout = gate_timeout()
	if timeout == 0.0:
		return False, []
	try:
		proc = subprocess.run(  # noqa: S603, S607 - fixed argv, script is a module constant
			["bash", "-c", _LIVE_AGENT_GATE_SCRIPT, "dispatch_plan", str(root), str(FREE_SURFACE_SH)],
			capture_output=True,
			text=True,
			timeout=timeout,
		)
	except subprocess.TimeoutExpired:
		return False, []

	lines = proc.stdout.splitlines()
	if proc.returncode != 0 or not lines or lines[0] != "LIVE_AGENT_STATUS:ok":
		return False, []
	return True, sorted(p for p in lines[1:] if p)


def _label_names(record: dict) -> list[str]:
	"""Return a REST issue record's label names, tolerating both shapes the API has used.

	REST normally returns each label as ``{"name": ..., ...}``; a bare string is also accepted
	defensively rather than raising, since a shape this function gets wrong would surface as a
	crash on an unrelated issue's labels, not as a blocked-state false negative on this one.
	"""
	names: list[str] = []
	for label in record.get("labels") or []:
		if isinstance(label, dict):
			name = label.get("name")
			if name:
				names.append(name)
		elif isinstance(label, str):
			names.append(label)
	return names


def open_issues(slug: str) -> list[dict]:
	"""Return every open issue's number, body, and label names for ``slug`` (``owner/name``).

	Capped at ``FREE_SURFACE_ISSUE_CAP`` — ``build_plan`` refuses to print a plan when the
	result hits that cap (dotfiles-linux-dev#433 finding 2).

	Read over REST, never ``gh issue list --json``: that form routes through GraphQL, and it was the
	SECOND place this planner died during the GraphQL outage measured 2026-09-27 — immediately after
	``repo_slug()`` and for the same reason (dotfiles-linux-dev#534). REST answered normally throughout, so
	the whole planner now survives an outage that only affects GraphQL.

	⚠️ REST's ``/issues`` returns PULL REQUESTS too — GitHub models a PR as an issue — so every
	record carrying ``pull_request`` is dropped. Measured on this repo the same day, one page held 22
	issues and 5 PRs: without the filter the planner would treat its own open PRs as dispatch
	candidates. ``gh issue list`` did that filtering for us; ``gh api`` does not.

	``--paginate`` merges pages into a single array (verified with ``per_page=5``, which returned all
	27 records), and the result is truncated to the cap so the refuse-at-the-cap behaviour keeps its
	original meaning: a full slice still means "there may be more than we read".
	"""
	raw = _run(
		[
			"gh",
			"api",
			"--paginate",
			f"repos/{slug}/issues?state=open&per_page=100",
		]
	)
	records = json.loads(raw) if raw else []
	issues = [
		{
				"number": r.get("number"),
				"body": r.get("body") or "",
				"labels": _label_names(r),
				"sub_issues": r.get("sub_issues_summary"),
			}
		for r in records
		if "pull_request" not in r
	]
	return issues[:FREE_SURFACE_ISSUE_CAP]


# Bounded like every connection read through open_pr_pages.py (dotfiles-linux-dev#600); 100 is far
# past any PR's real closing-reference count, so the bound never truncates in practice.
PR_SELECTION = "number title body closingIssuesReferences(first:100){nodes{number}}"


def open_prs(slug: str) -> list[dict]:
	"""Return every open PR's number, title, body, and closing issue references for ``slug``.

	Feeds ``mentioned_without_closing`` only — a second, independent read from the ``gh api
	graphql`` call ``gate_free_surface`` already makes for ``FREE_UNCLAIMED_ISSUES``, because
	that call answers "does this PR close issue N" and never exposes the PR's own title/body
	text this function needs to answer a different question: "does this PR merely NAME issue
	N" (dotfiles-linux-dev#413). Capped at ``OPEN_PR_LIST_CAP`` — ``build_plan`` refuses to print a
	plan when the result hits that cap, same contract as ``open_issues``/
	``FREE_SURFACE_ISSUE_CAP`` (PR #506 review: a truncated read can miss a PR that mentions a
	later issue, reading that issue as unmentioned rather than held).

	Paged (``open_pr_pages.py``, dotfiles-linux-dev#600), so a large board is never one oversized
	request; a failing page raises and discards the pages before it, which ``build_plan``
	turns into the by-name UNREADABLE exclusion rather than a partial list.
	"""

	def logged_run(cmd: list[str], timeout: float = GH_TIMEOUT) -> str:
		log_spend(0)  # each page is one GraphQL request, logged before it can fail; cost unexposed (#922)
		return _run(cmd, timeout)

	return [
		{**node, "closingIssuesReferences": node["closingIssuesReferences"]["nodes"]}
		for node in read_open_prs(PR_SELECTION, logged_run, OPEN_PR_LIST_CAP, slug)
	]


def mentioned_without_closing(issue_numbers: set[int], prs: list[dict], slug: str) -> dict[int, str]:
	"""Return ``{issue: reason}`` for every issue an open PR names without closing it.

	``closingIssuesReferences`` is the reliable oracle for "this PR WILL close that issue"
	(module docstring); a bare ``#N`` in the same PR's title or body without a closing keyword
	is neither closing it nor irrelevant — GitHub still renders it as a cross-reference, so
	dispatching #N risks a duplicate PR against real, in-review work (dotfiles-linux-dev#413).

	Matches ``#N`` (word-boundary, so ``#12`` never matches inside ``#123``) and also ``<this
	repo's slug>#N`` (e.g. ``acme/widgets#361``, GitHub's own same-repository qualified
	reference syntax, matched case-insensitively the way GitHub itself treats a repo slug) —
	never a *different* repo's qualified reference (``other/repo#361`` says nothing about this
	repo's issue #361), and never a slug that is merely a SUFFIX of a longer word
	(``notacme/widgets#361`` must not match ``acme/widgets#361`` — requiring a non-word,
	non-slash character (or start of text) immediately before the slug rejects it, PR #506
	review).
	"""
	slug_re = re.escape(slug)
	reasons: dict[int, str] = {}
	for pr in prs:
		closing = {ref["number"] for ref in pr.get("closingIssuesReferences") or []}
		text = f"{pr.get('title') or ''}\n{pr.get('body') or ''}"
		for number in issue_numbers - closing:
			if number in reasons:
				continue
			pattern = rf"(?<!\w)#{number}(?!\d)|(?<![\w/]){slug_re}#{number}(?!\d)"
			if re.search(pattern, text, re.IGNORECASE):
				reasons[number] = (
					f"referenced by open PR #{pr['number']} without a closing keyword — "
					"verify by hand (missing `Closes`, or a deliberate stacked follow-up)"
				)
	return reasons


# Sources roadmap_unblock.sh and calls its OWN `_ru_native_blockers` per issue number read from
# stdin — never a re-derived `gh api .../dependencies/blocked_by` call. A fix to that function
# (pagination, jq parsing) reaches this planner the moment roadmap_unblock.sh changes instead of
# needing a second, independent edit here (dotfiles-linux-dev#560's explicit ask).
_BLOCKED_SCRIPT = r"""
set -eu
repo="$1"; roadmap_unblock_sh="$2"
# shellcheck source=/dev/null
source "$roadmap_unblock_sh"

gh() { timeout "${DISPATCH_PLAN_GH_TIMEOUT:-15}" gh "$@"; }

jobs="${DISPATCH_PLAN_BLOCKED_JOBS:-8}"
case "$jobs" in "" | *[!0-9]* | 0) jobs=8 ;; esac
[ "$jobs" -le 32 ] || jobs=32
running=0

_read_one() {
	local number="$1" native line
	if native="$(_ru_native_blockers "$repo" "$number")"; then
		line="$(printf '%s\tOK\t%s' "$number" "$(printf '%s' "$native" | tr '\n' ';')")"
	else
		line="$(printf '%s\tFAIL\t' "$number")"
	fi
	printf '%s\n' "$line"
}

while IFS= read -r number; do
	[ -n "$number" ] || continue
	_read_one "$number" &
	running=$((running + 1))
	if [ "$running" -ge "$jobs" ]; then
		wait -n || true
		running=$((running - 1))
	fi
done
wait
"""


def native_open_blockers(slug: str, numbers: list[int]) -> dict[int, list[str] | None]:
	"""Return ``{issue: open_blocker_refs}`` from the native ``blocked_by`` relation.

	``open_blocker_refs`` is a list of ``owner/repo#number`` refs still open (empty means the
	native read succeeded and found none). ``None`` means the read itself failed for that issue
	— the caller's fail-closed signal, same contract as every other gate in this file: a failed
	read is UNKNOWN, never "not blocked".

	One subprocess for every issue, not one subprocess per issue: each call is a fresh ``gh`` API
	round-trip, and batching keeps this the same shape as ``run_gate``'s single free-surface
	subprocess rather than multiplying process-spawn and rate-limit cost by the open-issue count.
	"""
	if not numbers:
		return {}
	# Runs after the gate, so it gets only the budget the gate left (PR #973 review); none left
	# is the same UNKNOWN-for-every-issue answer as a read that timed out.
	timeout = budget_timeout(BLOCKED_TIMEOUT)
	if timeout == 0.0:
		return dict.fromkeys(numbers, None)
	stdin = "".join(f"{n}\n" for n in numbers)
	try:
		proc = subprocess.run(  # noqa: S603, S607 - fixed argv, script is a module constant
			["bash", "-c", _BLOCKED_SCRIPT, "dispatch_plan", slug, str(ROADMAP_UNBLOCK_SH)],
			input=stdin,
			capture_output=True,
			text=True,
			timeout=timeout,
		)
	except subprocess.TimeoutExpired:
		# Uncaught, this killed build_plan and printed no plan at all (#569 review) — a slow read
		# must exclude every issue as UNKNOWN, the same answer as a driver that broke.
		return dict.fromkeys(numbers, None)
	if proc.returncode != 0:
		# The driver itself broke (e.g. roadmap_unblock.sh failed to source) before it could even
		# report a per-issue FAIL line — every requested number is equally undetermined.
		return dict.fromkeys(numbers, None)

	result: dict[int, list[str] | None] = {}
	for line in proc.stdout.splitlines():
		if not line.strip():
			continue
		number_s, status, refs_s = line.split("\t", 2)
		number = int(number_s)
		if status != "OK":
			result[number] = None
			continue
		open_refs = []
		for entry in refs_s.split(";"):
			if not entry:
				continue
			state, _, ref = entry.partition("\t")
			if state != "closed":
				open_refs.append(ref)
		result[number] = open_refs
	return result


def blocked_reason(issue: dict, native_refs: list[str] | None) -> str | None:
	"""Return the exclusion reason for a blocked issue, or ``None`` when it is not blocked.

	Checked in the order dotfiles-linux-dev#560 specifies: the native relation first (authoritative —
	it is what GitHub itself resolves on close), the ``state:blocked`` label second. A board-only
	``Status = Blocked`` is deliberately not a third source here (module docstring) — that
	mismatch belongs to `roadmap_unblock.sh`'s own reconcile step.
	"""
	if native_refs is None:
		return (
			"blocked-state UNKNOWN (native dependency read failed) — never assumed dispatchable"
		)
	if native_refs:
		return "blocked: open native dependency " + ", ".join(sorted(native_refs))
	if BLOCKED_LABEL in (issue.get("labels") or []):
		return (
			f"blocked: '{BLOCKED_LABEL}' label set (no open native dependency recorded — a "
			"roadmap_unblock reconcile gap, not cleared here)"
		)
	return None


def _is_count(value: object) -> bool:
	"""True for a real integer count (``bool`` is an ``int`` subclass and is not one)."""
	return isinstance(value, int) and not isinstance(value, bool)


def parent_reason(issue: dict) -> str | None:
	"""Return the exclusion reason for a native parent issue, or ``None`` for a leaf.

	Reads the REST ``sub_issues_summary`` already carried on the issue record
	(dotfiles-linux-dev#813). A missing or malformed summary is UNKNOWN, never "a leaf": the
	caller must not offer an issue it could not classify. A parent with every child closed is
	named "ready to close" — reported only, never closed from here.
	"""
	summary = issue.get("sub_issues")
	if not isinstance(summary, dict) or not _is_count(summary.get("total")):
		return PARENT_UNKNOWN_REASON
	total = summary["total"]
	if total == 0:
		return None
	completed = summary.get("completed")
	if not _is_count(completed):
		return PARENT_UNKNOWN_REASON
	open_count = max(total - completed, 0)
	reason = (
		f"{PARENT_TOKEN}: {total} sub-issues ({open_count} open) — "
		"dispatch the children, not the parent"
	)
	if open_count == 0:
		reason += "; every child is closed — ready to close (report only, not closed here)"
	return reason


def declared_surface(body: str) -> list[str]:
	"""Parse the fenced ```surface block out of an issue body into path/glob tokens.

	An absent block and an empty one return the same thing (``[]``) — the caller reads both
	as "no declared surface", never as "collides with nothing" (dotfiles-linux-dev#426).
	"""
	match = SURFACE_BLOCK_RE.search(body or "")
	if not match:
		return []
	return [line.strip() for line in match.group(1).splitlines() if line.strip()]


GIT_LOCATION_VARS = frozenset({"GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE"})


@functools.cache
def _walk_repo_files(root: Path) -> list[str]:
	"""List the repo's tracked files as root-relative paths.

	The one file universe both sides of ``expand_tokens`` match a glob token against with
	``fnmatch`` — see that function's docstring for why ``root.glob`` was dropped. Asked of
	git rather than ``rglob("*")``: a repo root can hold ignored trees (``.venv``, agent
	worktrees under ``.claude/worktrees``) of ~10^5 files that are not repo files and made the
	walk outlast the hook's timeout (dotfiles-linux-dev#672). Tracked only: an untracked,
	unignored tree can be just as large, and a file an issue's own solution will create is
	named by a literal token, which ``expand_tokens`` passes through without listing. The
	``GIT_DIR``/``GIT_WORK_TREE``/``GIT_INDEX_FILE`` overrides are stripped so ``-C root``
	alone picks the repository — a caller inside a git hook inherits them. Cached per
	``root`` so the per-issue loop in ``build_plan`` pays for one listing. Raises
	``CalledProcessError`` outside a git repo, like ``repo_root`` does.
	"""
	env = {k: v for k, v in os.environ.items() if k not in GIT_LOCATION_VARS}
	listing = subprocess.run(  # noqa: S603, S607 - fixed argv, no shell
		["git", "-C", str(root), "ls-files", "-z"],
		capture_output=True,
		text=True,
		# Capped to the planner budget left, like the gate (PR #973 review): a 20s listing started
		# near the deadline would outlive the guard's kill. build_plan treats the timeout as UNKNOWN.
		timeout=min(GH_TIMEOUT, gate_timeout()),
		check=True,
		env=env,
	).stdout
	# is_file() drops tracked-but-deleted paths and nested-repo directory entries.
	return sorted({p for p in listing.split("\0") if p and (root / p).is_file()})


def _is_bare_glob(token: str) -> bool:
	"""True (and reported on stderr) for a token with no literal path component.

	`*`, `**`, `*/?` match every file, so one such token in an issue body would hold the whole
	repo and stall all dispatch (#725). The one predicate for both callers, so the report is
	never skipped by a pre-filter. Mirrors the regex in dispatch_claims.sh.
	"""
	if token.strip("*?/"):
		return False
	print(f"dispatch_plan: rejected surface token {token!r}", file=sys.stderr)
	return True


def expand_tokens(tokens: list[str], root: Path, held: list[str]) -> list[str]:
	"""Expand each glob token against the repo tree AND the live-agent held-paths set.

	Both sides match with ``fnmatch`` — the issue template states the intended semantics
	("`*` matches across `/`, so `docs/*` and `docs/**` are equivalent"), which is what
	``fnmatch`` does and ``pathlib.Path.glob`` does not (``pathlib``'s `*` stops at `/`,
	and its `**` yields directories, not files — matching ``docs/**`` against the repo
	tree that way returned zero files while ``fnmatch`` matched everything under
	``docs/``, dotfiles-linux-dev#549). Using one matcher for both sides means a token can no
	longer expand to two disagreeing answers depending on which side evaluates it.

	A live agent can add a file matching an issue's glob token on its own branch, invisible to
	the local walk since it never reaches this checkout (dotfiles-linux-dev#433 finding 3) — matching
	the token against ``held`` too surfaces that collision instead of reading the issue as free.
	A literal (non-glob) token passes through unchanged whether or not it exists yet — an
	issue's declared surface may name a file its own solution would create. A token that
	matches nothing anywhere is kept as its literal pattern for the same reason, rather than
	silently dropped.
	"""
	files: list[str] = []
	local_files: list[str] | None = None
	for token in tokens:
		if _is_bare_glob(token):
			continue
		if any(ch in token for ch in GLOB_CHARS):
			if local_files is None:
				local_files = _walk_repo_files(root)
			local_matches = {p for p in local_files if fnmatch.fnmatch(p, token)}
			held_matches = {p for p in held if fnmatch.fnmatch(p, token)}
			matches = sorted(local_matches | held_matches)
			files.extend(matches or [token])
		else:
			files.append(token)
	return files


def read_unclaimed(owner: str, repo: str) -> tuple[bool, set[int]]:
	"""Run gate_free_surface once and return ``(gate_ok, unclaimed_issue_numbers)``.

	``gate_ok`` is False exactly when gate_free_surface itself reported FREE_STATUS=unknown, or the
	read outlived the planner budget: a recoverable, expected condition (gh rate limit, an
	unhandled compare error), never a crash. Network only, so ``build_plan`` runs it concurrently
	with the local worktree walk (#991).
	"""
	timeout = gate_timeout()
	if timeout == 0.0:
		return False, set()
	try:
		proc = subprocess.run(  # noqa: S603, S607 - fixed argv, script is a module constant
			["bash", "-c", _CLAIMED_SCRIPT, "dispatch_plan", owner, repo, str(FREE_SURFACE_SH)],
			capture_output=True,
			text=True,
			timeout=timeout,
			check=True,
		)
	except (subprocess.TimeoutExpired, subprocess.CalledProcessError, OSError):
		return False, set()
	lines = proc.stdout.splitlines()
	if not lines or lines[0] != "GATE_STATUS:ok":
		return False, set()
	return True, {int(n) for n in lines[1:] if n.strip()}


def classify_requests(
	requests: list[tuple[int, list[str]]], held: list[str]
) -> dict[int, str] | None:
	"""Classify every request against ``held`` (the live-agent set) in one bash process.

	Returns ``{issue: verdict}``, or ``None`` when the budget is spent or the classifier failed
	(the caller reads that as gate UNKNOWN, never as "free").
	"""
	timeout = gate_timeout()
	if timeout == 0.0:
		return None
	stdin = "".join(f"{p}\n" for p in held)
	stdin += "===REQUESTS===\n"
	stdin += "".join(f"{issue}\t{'|'.join(files)}\n" for issue, files in requests)
	try:
		proc = subprocess.run(  # noqa: S603, S607 - fixed argv, script is a module constant
			["bash", "-c", _CLASSIFY_SCRIPT, "dispatch_plan", str(FREE_SURFACE_SH)],
			input=stdin,
			capture_output=True,
			text=True,
			timeout=timeout,
			check=True,
		)
	except (subprocess.TimeoutExpired, subprocess.CalledProcessError, OSError):
		return None
	verdicts = {}
	for line in proc.stdout.splitlines():
		if not line.strip():
			continue
		try:
			issue, verdict = line.split("\t", 1)
			verdicts[int(issue)] = verdict
		except ValueError:
			return None  # a stray stdout line: unreadable classifier output is UNKNOWN, not a crash
	return verdicts


def hot_patterns(root: Path) -> list[str]:
	"""Return the repo's declared hot-file patterns (dotfiles-linux-dev#714, owner option (c)).

	One exact path or fnmatch glob per line in ``<git-common-dir>/dispatch-hot-files.txt`` (next
	to the claims registry; ``DISPATCH_HOT_FILES_FILE`` overrides), ``#`` comments and blank
	lines ignored. A missing or unreadable list is ``[]``: no hot files declared, so every
	open-PR overlap stays the #433 annotation. It never raises and never blocks everything.
	"""
	path = os.environ.get("DISPATCH_HOT_FILES_FILE")
	try:
		if not path:
			common = _run(
				["git", "-C", str(root), "rev-parse", "--path-format=absolute", "--git-common-dir"]
			)
			path = str(Path(common) / "dispatch-hot-files.txt")
		lines = Path(path).read_text().splitlines()
	except (OSError, UnicodeDecodeError, subprocess.CalledProcessError, subprocess.TimeoutExpired):
		return []
	return [t for t in (line.split("#", 1)[0].strip() for line in lines) if t]


def open_pr_hot_holders(slug: str, prs: list[dict], patterns: list[str]) -> dict[str, int]:
	"""Return ``{hot_path: lowest open PR number}`` for every open-PR file matching a hot pattern.

	REST ``pulls/<n>/files`` per open PR (bounded by ``OPEN_PR_LIST_CAP``); raises on a failing
	read so the caller can exclude by name rather than treat a partial read as "no holder".
	"""
	holders: dict[str, int] = {}
	# Same late-read hazard as native_open_blockers: capped to the planner budget left (#973).
	budget = budget_timeout(float(os.environ.get("DISPATCH_HOT_READ_BUDGET", HOT_READ_BUDGET)))
	deadline = time.monotonic() + budget
	for pr in sorted(prs, key=lambda p: p["number"]):
		remaining = deadline - time.monotonic()
		if remaining <= 0:
			raise subprocess.TimeoutExpired("open-PR file reads", budget)
		out = _run(
			["gh", "api", "--paginate", f"repos/{slug}/pulls/{pr['number']}/files", "--jq", ".[].filename"],
			timeout=min(GH_TIMEOUT, remaining),
		)
		for name in out.splitlines():
			if any(fnmatch.fnmatch(name, pat) for pat in patterns):
				holders.setdefault(name, pr["number"])
	return holders


CLAIMS_LIB = Path(__file__).resolve().parent / "dispatch_claims.sh"


def live_claims(root: Path) -> list[tuple[str, str]]:
	"""Return the live ``(issue, path)`` lines of the claims registry, read-only (#1188).

	Asked of ``dispatch_live_claims`` in lib/dispatch_claims.sh, which owns the registry's line
	format, ``DISPATCH_CLAIM_TTL`` and its default, so this planner and the Stop guards cannot
	disagree about what is live (#1191). An unreadable registry is ``[]``: nothing is known
	held, the plan stays as it was.
	"""
	try:
		out = _run(["bash", "-c", 'source "$1" && dispatch_live_claims "$2"', "_", str(CLAIMS_LIB), str(root)])
	except (OSError, ValueError, subprocess.SubprocessError):  # ValueError covers UnicodeDecodeError
		return []
	pairs = (line.split("\t") for line in out.splitlines())
	return [(parts[0], parts[1]) for parts in pairs if len(parts) == 2]


def split_held(
	candidates: list[dict], claims: list[tuple[str, str]]
) -> tuple[list[dict], list[dict]]:
	"""Split off candidates whose surface another issue holds in ``claims`` (#1188).

	Run BEFORE ``select_disjoint``: a held candidate that is selected first reserves its paths
	and makes a free candidate read as colliding with something that cannot be dispatched.

	A candidate's OWN live claim excludes it (#1207). Trade-off: a claim means "about to dispatch
	or dispatched", not "an agent is alive", so a claim whose Agent call never happened hides the
	issue until DISPATCH_CLAIM_TTL and round_dispatch_guard.sh (no Agent this round) stays quiet
	about it. dispatch_free_surface_guard.sh already read any live claim as in flight, so only the
	round guard changed. Upgrade path: release_claims after a failed dispatch.
	"""
	free: list[dict] = []
	held: list[dict] = []
	own = {i for i, _ in claims}
	for cand in candidates:
		# A live claim keyed by the candidate's own number means its agent is running (#1207);
		# a candidate is only ever read by the planner, never by its own agent.
		if str(cand["issue"]) in own:
			held.append({"issue": cand["issue"], "reason": "in flight: own claim held (live)"})
			continue
		holder = next(
			(i for i, p in claims if p in cand["surface"]), None
		)
		if holder is None:
			free.append(cand)
		else:
			held.append({"issue": cand["issue"], "reason": f"surface held by #{holder}"})
	return free, held


def select_disjoint(candidates: list[dict]) -> tuple[list[dict], list[dict]]:
	"""Greedily select the largest disjoint set of candidates and name every collision.

	Each issue is classified independently against the held set, so two issues declaring an
	overlapping free path both read individually free (dotfiles-linux-dev#433 finding 4) — nothing
	reserves a selected candidate's paths before the next one is considered. This is a
	deterministic GREEDY pass over candidates sorted by surface size ascending (ties by issue
	number), not an optimal maximum-cardinality solver — sorting smallest-first means a single
	large candidate can never displace two smaller ones it only blocks, but a harder packing
	instance can still lose to the greedy choice. #433 explicitly allows this: "you do NOT need
	an optimal ... solver."
	"""
	ordered = sorted(candidates, key=lambda c: (len(c["surface"]), c["issue"]))
	reserved: set[str] = set()
	dispatchable: list[dict] = []
	excluded: list[dict] = []
	for cand in ordered:
		collision = reserved.intersection(cand["surface"])
		if collision:
			excluded.append(
				{
					"issue": cand["issue"],
					"reason": "collides with an already-selected candidate's surface: "
					+ sorted(collision)[0],
				}
			)
		else:
			dispatchable.append(cand)
			reserved.update(cand["surface"])
	dispatchable.sort(key=lambda c: c["issue"])
	return dispatchable, excluded


def build_plan() -> dict:
	"""Assemble the plan, overlapping the three independent slow reads (#991).

	The open-PR GraphQL read, the claimed-issues GraphQL read and the local worktree walk need
	nothing from each other, so they run concurrently and the wall time is the slowest of them
	rather than their sum. Every fail-closed path is unchanged: each result is judged exactly as
	before, only started earlier.
	"""
	with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
		return _build_plan(pool)


BLOCKED_AUTH_LABEL = "BLOCKED-AUTH"
BLOCKED_AUTH_REASON = (
	f"{BLOCKED_AUTH_LABEL}: GNOME keyring locked — gh cannot authenticate and hangs; "
	"only the owner can unlock it (Seahorse or re-login)"
)
KEYRING_PROBE_TIMEOUT = 8.0


def keyring_locked() -> bool:
	"""Return True only when the GNOME login keyring is positively reported locked (#1093).

	A probe that times out, errors, has no gdbus, or prints anything but ``(<true>,)`` is
	"not known locked": the caller keeps its UNKNOWN reason, and this never reports unlocked.
	The probe is bounded by the planner budget, and skipped (False) when that is spent.
	"""
	timeout = budget_timeout(KEYRING_PROBE_TIMEOUT)
	if timeout <= 0:
		return False
	argv = [
		"gdbus", "call", "--session", "--dest", "org.freedesktop.secrets",
		"--object-path", "/org/freedesktop/secrets/collection/login",
		"--method", "org.freedesktop.DBus.Properties.Get",
		"org.freedesktop.Secret.Collection", "Locked",
	]  # fmt: skip
	try:
		done = subprocess.run(  # noqa: S603 - fixed argv, no shell
			argv, capture_output=True, text=True, timeout=timeout, check=False
		)
	except (OSError, subprocess.SubprocessError):
		return False
	return done.returncode == 0 and done.stdout.strip() == "(<true>,)"


def _build_plan(pool: concurrent.futures.ThreadPoolExecutor) -> dict:
	"""Assemble the {"dispatchable": [...], "excluded": [...]} plan for every open issue."""
	slug = repo_slug()
	owner, name = slug.split("/", 1)
	root = repo_root()
	issues = open_issues(slug)
	if len(issues) >= FREE_SURFACE_ISSUE_CAP:
		raise RuntimeError(
			f"open issue count ({len(issues)}) is at or past the "
			f"{FREE_SURFACE_ISSUE_CAP}-issue cap this read and gate_free_surface's own "
			"claimed-issue read share (dotfiles-linux-dev#433 finding 2) — a truncated read can "
			"misclassify a later issue as claimed; refusing to print a plan rather than a "
			"possibly wrong one"
		)

	issue_numbers = {issue["number"] for issue in issues}
	unclaimed_future = pool.submit(read_unclaimed, owner, name)
	live_future = pool.submit(live_agent_held_paths, root)
	# `closingIssuesReferences` has no REST equivalent, so this one read stays on GraphQL and can be
	# refused while the rest of the planner is healthy (dotfiles-linux-dev#534). Dying here printed nothing
	# at all, and both Stop guards then reported the plan UNREADABLE — true, but it hid a plan that
	# was otherwise fully computable. Excluding every candidate BY NAME with this reason is the
	# documented legitimate-zero shape: fail closed, stay readable, say which read failed.
	try:
		prs = open_prs(slug) if issue_numbers else []
	except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as exc:
		# A refusal of this real query latches the budget (#922): later planners stop calling gh.
		# stderr only: a partial GraphQL result puts the body (PR titles/bodies that may quote the
		# phrase) on stdout, so matching stdout could latch a healthy budget (#922 review).
		# A timeout is never a refusal, and its stderr is bytes even under text=True (#939 review).
		text = (exc.stderr or "") if isinstance(exc, subprocess.CalledProcessError) else ""
		# The reason is what the Stop guards keep (they drop stderr), so a failed latch write shows there.
		if isinstance(exc, subprocess.TimeoutExpired) and keyring_locked():
			return {
				"dispatchable": [],
				"excluded": [
					{"issue": number, "reason": BLOCKED_AUTH_REASON}
					for number in sorted(issue_numbers, reverse=True)
				],
			}
		unlatched = is_rate_limit_refusal(text) and not latch_on_refusal(text)
		return {
			"dispatchable": [],
			"excluded": [
				{
					"issue": number,
					"reason": (
						"claimed-by-PR check UNREADABLE (gh pr list --json "
						"closingIssuesReferences refused — GraphQL) — never assumed free"
						+ (" (budget latch NOT written)" if unlatched else "")
					),
				}
				for number in sorted(issue_numbers, reverse=True)
			],
		}
	if len(prs) >= OPEN_PR_LIST_CAP:
		raise RuntimeError(
			f"open PR count ({len(prs)}) is at or past the {OPEN_PR_LIST_CAP}-PR cap this "
			"read shares with its own ceiling (PR #506 review) — a truncated read can miss "
			"a PR that mentions a later issue, misclassifying it as unmentioned; refusing to "
			"print a plan rather than a possibly wrong one"
		)
	mention_reasons = mentioned_without_closing(issue_numbers, prs, slug) if issue_numbers else {}

	live_ok, live_held = live_future.result()

	surfaces: dict[int, list[str]] = {}
	expanded: dict[int, list[str]] = {}
	# UNKNOWN path: a glob token runs `git ls-files`, which must not run past the deadline. A
	# listing that times out (its timeout is the budget left) makes the gate UNKNOWN, not a crash.
	expand_ok = live_ok
	for issue in issues:
		# A surface of only bare globs is UNDECLARED, not an empty surface that collides with
		# nothing (#725): expand_tokens drops those tokens, so filter before deciding "declared".
		tokens = [t for t in declared_surface(issue.get("body") or "") if not _is_bare_glob(t)]
		if tokens:
			number = issue["number"]
			surfaces[number] = tokens
			expanded[number] = tokens
			if expand_ok:
				try:
					expanded[number] = expand_tokens(tokens, root, live_held)
				except subprocess.TimeoutExpired:
					expand_ok = False

	requests = list(expanded.items())
	gate_ok, unclaimed = unclaimed_future.result()
	verdicts: dict[int, str] = {}
	if gate_ok and expand_ok:
		classified = classify_requests(requests, live_held)
		gate_ok = classified is not None
		verdicts = classified or {}
	elif not expand_ok:
		gate_ok = False

	# Only worth reading once the rest of the plan is actually usable — every issue below is
	# excluded on live_ok/gate_ok alone otherwise, and this read is never consulted for that.
	native_refs: dict[int, list[str] | None] = {}
	if live_ok and gate_ok and issue_numbers:
		native_refs = native_open_blockers(slug, sorted(issue_numbers))

	hot = hot_patterns(root) if live_ok and gate_ok else []  # UNKNOWN path: no git call before emit
	hot_holders: dict[str, int] | None = None  # read lazily, once: only a hot-touching candidate needs it
	hot_read_failed = False

	# A failed gate may be a gh hang behind a locked keyring: probe once, only on that path.
	auth_blocked = live_ok and not gate_ok and keyring_locked()
	candidates: list[dict] = []
	excluded: list[dict] = []
	for issue in issues:
		number = issue["number"]
		reason = blocked_reason(issue, native_refs.get(number)) if live_ok and gate_ok else None
		if not live_ok:
			excluded.append(
				{
					"issue": number,
					"reason": "live-agent liveness UNKNOWN (worktree walk failed) — "
					"verify non-collision by hand",
				}
			)
		elif not gate_ok:
			excluded.append(
				{
					"issue": number,
					"reason": BLOCKED_AUTH_REASON
					if auth_blocked
					else "free surface gate UNKNOWN (gh API failure or gate timeout) — "
					"verify non-collision by hand",
				}
			)
		elif (parent := parent_reason(issue)) is not None:
			excluded.append({"issue": number, "reason": parent})
		elif HITL_LABEL in (issue.get("labels") or []):
			excluded.append({"issue": number, "reason": HITL_REASON})
		elif reason is not None:
			excluded.append({"issue": number, "reason": reason})
		elif number not in unclaimed:
			excluded.append(
				{"issue": number, "reason": "already claimed by an open or merged pull request"}
			)
		elif number in mention_reasons:
			excluded.append({"issue": number, "reason": mention_reasons[number]})
		elif number not in surfaces:
			excluded.append({"issue": number, "reason": UNDECLARED_REASON})
		else:
			verdict = verdicts.get(number, "")
			if verdict == "free" or verdict.startswith("would-need-a-held-file"):
				# Declared TOKENS, not only expanded files: a glob token can match a file that
				# exists only on an open PR (never in the checkout), so it must be compared with
				# the PR's hot paths directly. Either direction of fnmatch: token vs pattern.
				hot_files = [
					t
					for t in surfaces[number] + expanded[number]
					if any(fnmatch.fnmatch(t, p) or fnmatch.fnmatch(p, t) for p in hot)
				]
				# Two globs (`docs/a*.md` vs hot `docs/*b.md`) cannot be proven disjoint by matching
				# one pattern against the other, so a glob token with ANY hot list declared always
				# reads the open PRs; the per-file check below then judges each PR filename
				# against both sides. Only an all-literal surface may take the no-read shortcut.
				needs_read = bool(hot_files) or (
					bool(hot) and any(ch in t for t in surfaces[number] for ch in GLOB_CHARS)
				)
				if needs_read and hot_holders is None and not hot_read_failed:
					try:
						hot_holders = open_pr_hot_holders(slug, prs, hot)
					except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
						hot_read_failed = True
				if needs_read and hot_read_failed:
					excluded.append({"issue": number, "reason": HOT_UNKNOWN_REASON})
					continue
				clash = next(
					(
						h
						for h in sorted(hot_holders or {})
						if any(fnmatch.fnmatch(h, t) for t in surfaces[number] + expanded[number])
					),
					None,
				)
				if clash is not None:
					excluded.append(
						{
							"issue": number,
							"reason": f"{HOT_TOKEN}: hot file {clash} is held by open PR "
							f"#{(hot_holders or {})[clash]} — wait for it to merge",
						}
					)
					continue
				candidates.append({"issue": number, "surface": expanded[number]})
			else:
				held_paths = (
					verdict.split(":", 1)[1] if ":" in verdict else "unreadable classify verdict"
				)
				excluded.append(
					{"issue": number, "reason": f"surface held by a live agent: {held_paths}"}
				)

	candidates, claim_held = split_held(candidates, live_claims(root))
	excluded.extend(claim_held)
	dispatchable, disjoint_excluded = select_disjoint(candidates)
	excluded.extend(disjoint_excluded)

	return {"dispatchable": dispatchable, "excluded": excluded}


def main() -> int:
	"""Print the dispatch plan as one JSON object and return 0."""
	if refuse_if_latched("dispatch_plan"):
		return 3
	plan = build_plan()
	if "--idle" in sys.argv[1:]:
		# loop_idle.sh (#1003): the same plan plus the liveness read it needs, so its caller
		# re-derives neither. The no-argument output stays byte-identical.
		plan["live_ok"], plan["live_held"] = live_agent_held_paths(repo_root())
	print(json.dumps(plan))
	return 0


if __name__ == "__main__":
	sys.exit(main())
