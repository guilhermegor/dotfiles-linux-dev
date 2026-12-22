#!/bin/bash
# Reviewer fallback ladder (dotfiles-linux-dev#444): s:dev-loop step 4b has exactly one
# reviewer and stalls whenever its window is closed (measured on blueprintx
# 2026-09-21: 44 of 56 open PRs never reviewed while the primary reviewer's slot
# was rate-limited most of the day). This lib resolves the two fallback rungs —
# qwen, then codex — by MEASURED capability at run time, never by a hardcoded
# model name. The primary review bot stays step 4b's own existing item 3/4 logic
# (human request / bot ask); this lib only covers what happens when that rung is
# BUSY.
#
# 🔴 `priority` in ~/.codex/models_cache.json is NOT a capability rank — REJECTED
# as the selector. Measured 2026-09-21 on this account: `codex-auto-review`
# (a model named for reviewing) sits at priority 43; `gpt-5.5`, a general model,
# sits at 12. Ranking by priority would pick the general model over the
# review-specialised one while looking principled. Never read `.priority` below.
#
# 🔴 `visibility: list` is ALSO REJECTED as an entitlement proxy, for the same
# reason `priority` is rejected: it looked plausible and measurement disproved
# it. `codex-auto-review` is `visibility: hide` on this account and a live probe
# (`codex exec -m codex-auto-review "reply with the single word OK"`) returned
# OK anyway — hide means "not advertised in the picker", not "not entitled".
# Filtering on visibility would have discarded the one model actually built for
# this job. The only trustworthy entitlement signal is a live trivial call
# (_codex_entitlement_probe / _qwen_entitlement_probe below) — the cache and the
# settings file both list what EXISTS, never what this account is ENTITLED to
# call.
#
# Accepted capability signal, in priority order:
#   1. review-specialised slug (name matches /review/i) that PASSES the live
#      entitlement probe — the most specific evidence available.
#   2. richest `supported_reasoning_levels` set among the remaining models that
#      pass the probe — the only other machine-readable capability field the
#      cache exposes ("number of parameters" is not a field at all).
# Never falls back to guessing a name — a rung that resolves nothing is skipped
# and the ladder falls through to the next rung (fail closed).
#
# qwen exposes no cache-with-visibility/priority equivalent: `~/.qwen/settings.json`
# .modelProviders.openai[] is a flat id list with no rank field to reject. The
# account's own configured default (`.model.name`) is ranked first — it is
# already the entitled choice this account picked — then the rest ordered by
# richer reasoning support, and the winner is still live-probed like codex's.
# qwen ships a NATIVE `--fallback-model` flag (repeatable, max 3, for capacity
# errors 429/503/529) — this lib hands the runner-up candidates to THAT flag
# instead of reimplementing per-model retry; it only entitlement-probes the
# PRIMARY qwen candidate, not each fallback, because --fallback-model already
# covers the capacity-error case for the others.
set -u

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	echo "reviewer_ladder.sh is meant to be sourced, not executed." >&2
	exit 1
fi

LIB_DIR="${LIB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# shellcheck source=../../../../lib/common.sh
source "$LIB_DIR/../../../../lib/common.sh" 2>/dev/null || true
# Deployed to ~/.claude/hooks/lib/ the relative common.sh above does not exist,
# so a `:` fallback would make every status line (including "no rung
# resolved") vanish — measured 2026-09-21: the first live dry run printed
# nothing at all. Fall back to plain stderr, never to silence.
declare -F print_status >/dev/null 2>&1 || print_status() { printf '%s: %s\n' "$1" "$2" >&2; }

# --- codex rung --------------------------------------------------------------

_codex_cache_path() {
	printf '%s\n' "${REVIEWER_LADDER_CODEX_CACHE:-$HOME/.codex/models_cache.json}"
}

# _codex_entitlement_probe SLUG
# A trivial live call, never a guess from the cache's own fields. Override via
# REVIEWER_LADDER_CODEX_PROBE for tests/dry-run — real tests and DRY_RUN=1 must
# never shell out to the real `codex` binary.
_codex_entitlement_probe() {
	local slug="$1"
	if [ -n "${REVIEWER_LADDER_CODEX_PROBE:-}" ]; then
		"$REVIEWER_LADDER_CODEX_PROBE" "$slug"
		return $?
	fi
	local out
	out="$(timeout "${REVIEWER_LADDER_PROBE_TIMEOUT:-30}" codex exec -m "$slug" \
		--skip-git-repo-check "reply with the single word OK" 2>/dev/null)" || return 1
	[[ "$out" == *OK* ]]
}

# resolve_codex_model
# Sets CODEX_MODEL / CODEX_MODEL_SIGNAL on success; both empty and returns 1 on
# failure (fail closed — malformed/missing cache, or nothing probes usable).
resolve_codex_model() {
	CODEX_MODEL=""
	CODEX_MODEL_SIGNAL=""
	local cache
	cache="$(_codex_cache_path)"
	[ -r "$cache" ] || return 1
	jq -e '.models | type == "array"' "$cache" >/dev/null 2>&1 || return 1

	local review_slugs slug
	review_slugs="$(jq -r '.models[] | select(.slug != null) | select(.slug | test("review"; "i")) | .slug' "$cache" 2>/dev/null)"
	while read -r slug; do
		[ -n "$slug" ] || continue
		if _codex_entitlement_probe "$slug"; then
			CODEX_MODEL="$slug"
			CODEX_MODEL_SIGNAL="review-specialized-slug"
			return 0
		fi
	done <<<"$review_slugs"

	# No review-specialised slug was invocable — rank the rest by the richest
	# supported_reasoning_levels set (descending count, slug as a deterministic
	# tie-break). `priority`/`visibility` are deliberately never read here —
	# see the header comment for the measured rejection of both.
	local ranked
	ranked="$(jq -r '
		.models
		| map(select(.slug != null))
		| sort_by([(- (.supported_reasoning_levels | length)), .slug])
		| .[].slug' "$cache" 2>/dev/null)"
	while read -r slug; do
		[ -n "$slug" ] || continue
		if _codex_entitlement_probe "$slug"; then
			CODEX_MODEL="$slug"
			CODEX_MODEL_SIGNAL="reasoning-levels-richness"
			return 0
		fi
	done <<<"$ranked"

	return 1
}

# --- qwen rung -----------------------------------------------------------

_qwen_settings_path() {
	printf '%s\n' "${REVIEWER_LADDER_QWEN_SETTINGS:-$HOME/.qwen/settings.json}"
}

# _qwen_entitlement_probe ID — same contract as the codex probe above.
_qwen_entitlement_probe() {
	local id="$1"
	if [ -n "${REVIEWER_LADDER_QWEN_PROBE:-}" ]; then
		"$REVIEWER_LADDER_QWEN_PROBE" "$id"
		return $?
	fi
	local out
	out="$(timeout "${REVIEWER_LADDER_PROBE_TIMEOUT:-30}" qwen -m "$id" \
		-p "reply with the single word OK" --output-format text 2>/dev/null)" || return 1
	[[ "$out" == *OK* ]]
}

# resolve_qwen_model
# Sets QWEN_MODEL / QWEN_MODEL_SIGNAL / QWEN_FALLBACK_MODELS (newline list, up
# to 2, handed to the native --fallback-model flag by the caller) on success;
# all empty and returns 1 on failure.
resolve_qwen_model() {
	QWEN_MODEL=""
	QWEN_MODEL_SIGNAL=""
	QWEN_FALLBACK_MODELS=""
	local settings
	settings="$(_qwen_settings_path)"
	[ -r "$settings" ] || return 1
	jq -e '.modelProviders.openai | type == "array"' "$settings" >/dev/null 2>&1 || return 1

	local default_id
	default_id="$(jq -r '.model.name // empty' "$settings" 2>/dev/null)"
	local ranked
	ranked="$(jq -r --arg def "$default_id" '
		.modelProviders.openai
		| map(select(.id != null))
		| sort_by([(if .id == $def then 0 else 1 end),
		           (if (.capabilities.reasoning.thinking // false) then 0 else 1 end),
		           .id])
		| .[].id' "$settings" 2>/dev/null)"

	local id winner="" fallbacks="" fallback_count=0
	while read -r id; do
		[ -n "$id" ] || continue
		if [ -z "$winner" ]; then
			if _qwen_entitlement_probe "$id"; then
				winner="$id"
				if [ "$id" = "$default_id" ]; then
					QWEN_MODEL_SIGNAL="configured-default"
				else
					QWEN_MODEL_SIGNAL="reasoning-capable"
				fi
			fi
		elif [ "$fallback_count" -lt 2 ]; then
			fallbacks="$(printf '%s\n%s' "$fallbacks" "$id" | sed '/^$/d')"
			fallback_count=$((fallback_count + 1))
		fi
	done <<<"$ranked"

	[ -n "$winner" ] || return 1
	QWEN_MODEL="$winner"
	QWEN_FALLBACK_MODELS="$fallbacks"
	return 0
}

# --- kimi / coderabbit / copilot rungs (dotfiles-linux-dev#626) -----------------
#
# Owner policy: every installed reviewer is a rung, and a rung is NEVER removed
# because it is currently paywalled — it fails its live probe and the ladder
# falls through. NEVER SPEND MONEY: no paid/credits flag (coderabbit's
# `--use-credits`) and no pay-per-use API key is ever passed or configured here.
# These CLIs expose no model list, so the model slug is the CLI's own default.

# _rung_probe RUNTIME OVERRIDE_VAR CMD...
# Runs a bounded live probe; REVIEWER_LADDER_<RT>_PROBE overrides it for tests.
_rung_probe() {
	local override="${!2:-}"
	if [ -n "$override" ]; then
		"$override" "$1"
		return $?
	fi
	shift 2
	# </dev/null: a CLI in -p mode reads a non-TTY stdin and waits forever on an
	# open pipe (a background caller), so the probe always hit its timeout.
	timeout "${REVIEWER_LADDER_PROBE_TIMEOUT:-30}" "$@" 2>/dev/null </dev/null
}

_kimi_entitlement_probe() {
	local out
	out="$(_rung_probe kimi REVIEWER_LADDER_KIMI_PROBE kimi -p "reply with the single word OK")" || return 1
	[[ "$out" == *OK* ]]
}

# `coderabbit review --usage` is the cheapest authenticated call: it reads the
# billing period and starts no review, so it consumes nothing.
_coderabbit_entitlement_probe() {
	_rung_probe coderabbit REVIEWER_LADDER_CODERABBIT_PROBE coderabbit review --usage >/dev/null
}

_copilot_entitlement_probe() {
	local out
	out="$(_rung_probe copilot REVIEWER_LADDER_COPILOT_PROBE copilot -s -p "reply with the single word OK")" || return 1
	[[ "$out" == *OK* ]]
}

# claude (dotfiles-linux-dev#628): the ONE paid service the owner accepts, so the
# strictly LAST rung. It is only reached when every cheaper rung failed its
# probe, and the probe itself is a one-word call. A session/usage limit or auth
# error exits non-zero or prints no OK, so the rung is skipped.
#
# A headless reviewer must not run the operator's session hooks: inside a repo
# they walk every worktree and read the board, measured at >60s per call, so the
# 30s probe always timed out and the rung never fired (#634). 3.3s without them.
LADDER_CLAUDE_FLAGS=(--settings '{"disableAllHooks":true}' --tools "" --strict-mcp-config)
_claude_entitlement_probe() {
	local out
	out="$(_rung_probe claude REVIEWER_LADDER_CLAUDE_PROBE claude -p "reply with the single word OK" "${LADDER_CLAUDE_FLAGS[@]}")" || return 1
	[[ "$out" == *OK* ]]
}

# --- the ladder ------------------------------------------------------------

# LADDER_CLI_RUNGS: the single-model CLI rungs below qwen and codex, in order.
LADDER_CLI_RUNGS="kimi coderabbit copilot claude"

# resolve_fallback_reviewer
# Tries qwen, codex, then kimi, coderabbit, copilot — the rungs below the
# primary review bot. Sets LADDER_RUNTIME (qwen|codex|kimi|coderabbit|copilot|
# none), LADDER_MODEL, LADDER_SIGNAL, LADDER_FALLBACK_MODELS (qwen only).
# A rung that fails resolution/probe is skipped in one log line. Returns 1 with
# LADDER_RUNTIME=none ("no rung available") when none resolves — the ladder
# falls through, it never guesses a name.
resolve_fallback_reviewer() {
	LADDER_RUNTIME="none"
	LADDER_MODEL=""
	LADDER_SIGNAL=""
	LADDER_FALLBACK_MODELS=""

	# LADDER_SKIP_RUNGS: rungs already ruled out for the rest of this
	# invocation — those whose review FAILED (run_fallback_review appends them,
	# so a probe that only proves login — coderabbit's `--usage` — can never pin
	# the ladder to a rate-limited rung) and those whose resolution/probe failed
	# (appended here, so a fall-through re-resolve never re-runs a probe that
	# already failed — each costs up to REVIEWER_LADDER_PROBE_TIMEOUT, #627 review).
	local skip=" ${LADDER_SKIP_RUNGS:-} "

	if [[ "$skip" == *" qwen "* ]]; then
		print_status "info" "rung qwen excluded earlier this run"
	elif resolve_qwen_model; then
		LADDER_RUNTIME="qwen"
		LADDER_MODEL="$QWEN_MODEL"
		LADDER_SIGNAL="$QWEN_MODEL_SIGNAL"
		LADDER_FALLBACK_MODELS="$QWEN_FALLBACK_MODELS"
		return 0
	else
		print_status "info" "rung qwen skipped: no entitled model"
		LADDER_SKIP_RUNGS="${LADDER_SKIP_RUNGS:-} qwen"
	fi

	if [[ "$skip" == *" codex "* ]]; then
		print_status "info" "rung codex excluded earlier this run"
	elif resolve_codex_model; then
		LADDER_RUNTIME="codex"
		LADDER_MODEL="$CODEX_MODEL"
		LADDER_SIGNAL="$CODEX_MODEL_SIGNAL"
		return 0
	else
		print_status "info" "rung codex skipped: no entitled model"
		LADDER_SKIP_RUNGS="${LADDER_SKIP_RUNGS:-} codex"
	fi

	local rung
	for rung in $LADDER_CLI_RUNGS; do
		if [[ "$skip" == *" $rung "* ]]; then
			print_status "info" "rung $rung excluded earlier this run"
			continue
		fi
		if "_${rung}_entitlement_probe"; then
			LADDER_RUNTIME="$rung"
			LADDER_MODEL="default"
			LADDER_SIGNAL="live-probe"
			[ "$rung" = "claude" ] && LADDER_SIGNAL="last-resort"
			return 0
		fi
		print_status "info" "rung $rung skipped: probe failed (401/403, quota, expired login or timeout)"
		LADDER_SKIP_RUNGS="${LADDER_SKIP_RUNGS:-} $rung"
	done

	return 1
}

# --- attribution, blast radius, posting -------------------------------------

# ladder_attribution_line RUNTIME MODEL SIGNAL HEAD_SHA
# The line every fallback review posts (issue #444 item 5) — a reader must
# never have to guess which reviewer produced a finding. issue #564: HEAD_SHA
# rides on a SECOND line ("Reviewed head: <sha>"), never appended to the
# first — the first line is matched by an `$`-anchored regex in three other
# places (review_thread_gate.sh's _gate_ladder_marker_re, and
# review_threads.yml:166/:276), and all three are first-line-anchored via
# `split("\n")[0]`/parameter expansion, never the whole body. Changing that
# line would stop every one of them from matching.
ladder_attribution_line() {
	local runtime="$1" model="$2" signal="$3" head_sha="$4"
	printf 'Fallback review — runtime: %s, model: %s (selected by: %s)\nReviewed head: %s\n' \
		"$runtime" "$model" "$signal" "$head_sha"
}

# The ladder's own identity (issue #624): a GitHub App, so its output is a
# submitted review from a login a repo's review roster can name. Never the
# owner's account — a marker in an owner comment is forgeable by any PR author.
# The JSON holds {app_id, slug, pem}; it lives outside every repo.
_ladder_app_config() {
	printf '%s\n' "${REVIEWER_LADDER_APP_CONFIG:-$HOME/.config/ladder/app.json}"
}

# ladder_poster_login
# The login _post_pr_review posts as — the App's `<slug>[bot]`. Override via
# REVIEWER_LADDER_POSTER for tests. Empty when the App is not configured (the
# caller then matches no author, i.e. fails closed into "not covered").
ladder_poster_login() {
	if [ -n "${REVIEWER_LADDER_POSTER:-}" ]; then
		printf '%s\n' "$REVIEWER_LADDER_POSTER"
		return 0
	fi
	jq -er '.slug + "[bot]"' "$(_ladder_app_config)" 2>/dev/null
}

_b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

# _ladder_app_token OWNER REPO
# An installation token for the App on OWNER/REPO: a 9-minute RS256 JWT signed
# with the App key, then exchanged for the installation that covers this repo.
# Fails loudly on any gap — a missing key must never fall back to the owner.
_ladder_app_token() {
	local owner="$1" repo="$2" config app_id pem now header payload sig jwt inst
	config="$(_ladder_app_config)"
	app_id="$(jq -er '.app_id' "$config" 2>/dev/null)" || app_id=""
	pem="$(jq -er '.pem' "$config" 2>/dev/null)" || pem=""
	pem="${pem/#\~/$HOME}"
	if [ -z "$app_id" ] || [ ! -r "$pem" ]; then
		_note_setup_failure "ladder identity not configured"
		print_status "error" "ladder identity not configured: $config needs app_id and a readable pem (dotfiles-linux-dev#624)"
		return 1
	fi
	now="$(date +%s)"
	header="$(printf '{"alg":"RS256","typ":"JWT"}' | _b64url)"
	payload="$(printf '{"iat":%d,"exp":%d,"iss":"%s"}' $((now - 60)) $((now + 540)) "$app_id" | _b64url)"
	sig="$(printf '%s.%s' "$header" "$payload" | openssl dgst -sha256 -sign "$pem" | _b64url)" || return 1
	jwt="$header.$payload.$sig"
	inst="$(curl -fsS --max-time 15 -H "Authorization: Bearer $jwt" -H 'Accept: application/vnd.github+json' \
		"https://api.github.com/repos/$owner/$repo/installation" | jq -er '.id')" || {
		# curl -f cannot tell a 404 from a network error, a 5xx or a rejected JWT.
		_note_setup_failure "review App installation unreadable"
		print_status "error" "could not read the ladder App installation on $owner/$repo (not installed, network, or a rejected JWT: check the key and clock)"
		return 1
	}
	curl -fsS --max-time 15 -X POST -H "Authorization: Bearer $jwt" -H 'Accept: application/vnd.github+json' \
		"https://api.github.com/app/installations/$inst/access_tokens" | jq -er '.token'
}

# ladder_already_covered COMMENTS_JSON HEAD_DATE HEAD_SHA
# True when a fallback attribution line already exists among a PR's comments,
# AUTHORED BY THE LADDER'S OWN POSTING ACCOUNT, and POSTED ON OR AFTER the
# CURRENT head's commit date — a lower rung never re-reviews what a higher one
# already covered FOR THIS HEAD. COMMENTS_JSON is the `gh api
# .../issues/N/comments` array (or any `[{author|user.login, body,
# created_at|createdAt}]` list); structured, never joined text, because any PR
# commenter can type the marker line and a text match would let them skip the
# review (CWE-345) — that check is unchanged by this function; freshness is an
# independent AND clause next to it.
#
# ⚠️ dotfiles-linux-dev#555: a marker predating the head reviewed a commit the head
# has since moved past and must NOT grant credit for the commit that replaced
# it — measured on #546, a marker 45 minutes older than the head still read as
# "already covered" and the ladder refused the fresh review that would have
# turned the required check green. HEAD_DATE unknown (empty, e.g. a `gh`
# error) fails CLOSED into "not covered", same direction as
# _gate_reported_filter's `$head_date != ""` guard — an unresolvable head
# never silently trusts a stale marker forever; worst case is one extra
# review, never a permanent skip.
#
# ⚠️ dotfiles-linux-dev#564: HEAD_DATE alone is not enough — it is the commit's own
# `committer.date`, which whoever pushes controls, so a backdated push can
# make a NEW head look OLDER than an EXISTING marker and inherit credit for
# code that marker never reviewed (CWE-345's narrower residual left by #555).
# HEAD_SHA is the second, independent AND clause that closes it: the marker's
# OWN second line ("Reviewed head: <sha>", written by ladder_attribution_line)
# must equal the CURRENT head SHA. Neither clause subsumes the other — HEAD_SHA
# answers "was this the same commit", HEAD_DATE still catches a marker written
# before the head existed at all. HEAD_SHA empty (unresolved) OR the marker
# carrying no second line at all (every marker written before this shipped)
# both fail CLOSED into "not covered" — one extra review is the acceptable
# cost, a permanent skip under a new name is not.
ladder_already_covered() {
	local comments="$1" head_date="${2:-}" head_sha="${3:-}" poster
	poster="$(ladder_poster_login)"
	[ -n "$poster" ] || return 1
	printf '%s' "$comments" | jq -e --arg who "$poster" --arg head_date "$head_date" --arg head_sha "$head_sha" '
		type == "array" and any(.[];
			((.author.login // .user.login // "") == $who)
			and ((.body // "") | test("^Fallback review — runtime:"; "m"))
			and (($head_date != "")
			     and ((.created_at // .createdAt // .submitted_at // "") >= $head_date))
			and (($head_sha != "")
			     and ((((.body // "") | split("\n"))[1] // "") == ("Reviewed head: " + $head_sha))))
	' >/dev/null 2>&1 || return 1
}

# ladder_recently_pushed PUSHED_EPOCH NOW_EPOCH
# Mirrors step 4b's own "skip if pushed in the last ~10 minutes" rule (a push
# already triggers a re-review, so a fallback ask on top spends a rung for
# nothing).
ladder_recently_pushed() {
	local pushed="$1" now="$2"
	[ -n "$pushed" ] || return 1
	local age=$((now - pushed))
	[ "$age" -lt "${REVIEWER_LADDER_RECENT_PUSH_SECONDS:-600}" ]
}

# ladder_candidate_ok MERGE_STATE_STATUS PUSHED_EPOCH NOW_EPOCH
# The blast-radius gate (issue #444 item 6): not DIRTY, not pushed in the last
# ~10 minutes. "Sole blocker is the review gate" stays where step 4b already
# computes it (its own gh query in the skill) — not duplicated here.
ladder_candidate_ok() {
	local merge_state="$1" pushed="$2" now="$3"
	[ "$merge_state" != "DIRTY" ] || return 1
	! ladder_recently_pushed "$pushed" "$now"
}

# _review_base_ref
# The base `codex review --base` diffs against: REVIEWER_LADDER_BASE, else the
# PR's own base when a PR is in context (LADDER_PR_CTX), else the remote's
# default branch as the current checkout knows it. A PR into `develop` must
# never be diffed against the default just because origin/HEAD exists (#666).
# Empty (return 1) when nothing resolves — the caller fails closed rather than
# diffing against a guessed branch name.
_review_base_ref() {
	local base="${REVIEWER_LADDER_BASE:-}"
	if [ -z "$base" ] && [ -n "${LADDER_PR_CTX:-}" ]; then
		base="$(_review_base_fallback)" || return 1
	elif [ -z "$base" ]; then
		base="$(git symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null)" ||
			base="$(_review_base_fallback)" || return 1
	fi
	# A name is not a ref: a typo in REVIEWER_LADDER_BASE or a dangling
	# origin/HEAD must fail closed here, not inside `codex review`.
	_refresh_base_ref "$base"
	git rev-parse --verify --quiet "${base}^{commit}" >/dev/null 2>&1 || return 1
	printf '%s\n' "$base"
}

# _review_base_fallback
# A repo that was pushed rather than cloned has no origin/HEAD (#835), and
# every rung that needs a base then died on "cannot resolve the review base"
# while the summary read like "every reviewer is busy". Resolve in order:
# 1. the PR's own base branch, read over REST (works with GraphQL exhausted)
#    from LADDER_PR_CTX ("OWNER REPO PR", set by run_fallback_review);
# 2. only with no PR context (a manual run): `git remote set-head origin -a`,
#    once, then origin/HEAD again (this writes refs/remotes/origin/HEAD into
#    the shared git dir, so the main checkout gains it too). With a PR, the
#    remote's default is a guess at its base: a PR into another branch would be
#    reviewed against the wrong diff (#666), so a failed read fails closed.
# Prints the base ref; return 1 (fail closed) when neither resolves. The result,
# failure included, is cached for one run_fallback_review walk: every rung that
# needs a base calls this, and an unreachable origin would otherwise cost two
# fetch timeouts per rung. Rungs run in $(...), so the cache is a file.
_review_base_fallback() {
	local cache="${LADDER_SETUP_REASONS:+$LADDER_SETUP_REASONS.base}" base rc=0
	if [ -n "$cache" ] && [ -e "$cache" ]; then
		[ -s "$cache" ] || return 1
		cat "$cache"
		return 0
	fi
	base="$(_review_base_fallback_uncached)" || rc=$?
	[ -z "$cache" ] || printf '%s' "${base:+$base$'\n'}" >"$cache"
	[ "$rc" -eq 0 ] && [ -n "$base" ] || return 1
	printf '%s\n' "$base"
}

_review_base_fallback_uncached() {
	local owner repo pr name
	if [ -n "${LADDER_PR_CTX:-}" ]; then
		read -r owner repo pr <<<"$LADDER_PR_CTX"
		name="$(timeout "${REVIEWER_LADDER_FETCH_TIMEOUT:-60}" \
			gh api "repos/$owner/$repo/pulls/$pr" --jq .base.ref 2>/dev/null)"
		if [ -n "$name" ] && [[ "$name" != -* ]]; then
			printf 'origin/%s\n' "$name"
			return 0
		fi
		return 1
	fi
	timeout "${REVIEWER_LADDER_FETCH_TIMEOUT:-60}" git remote set-head origin -a >/dev/null 2>&1 || true
	git symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null
}

# _refresh_base_ref BASE
# A reused worktree's `origin/<branch>` is whatever the last fetch left, so
# every PR merged since then showed up in the diff as if the PR under review
# had written it (#666: a one-line bump got Major findings on another PR's
# code). Refreshes the remote-tracking ref itself — a bare `git fetch` that
# only fills FETCH_HEAD would not move it. Best effort: an offline fetch keeps
# the old ref rather than failing the rung. Override via
# REVIEWER_LADDER_BASE_FETCH_CMD (REMOTE BRANCH) for tests.
_refresh_base_ref() {
	local base="$1" remote branch
	[[ "$base" == */* ]] || return 0
	remote="${base%%/*}"
	branch="${base#*/}"
	if [ -n "${REVIEWER_LADDER_BASE_FETCH_CMD:-}" ]; then
		"$REVIEWER_LADDER_BASE_FETCH_CMD" "$remote" "$branch" || true
		return 0
	fi
	git remote get-url "$remote" >/dev/null 2>&1 || return 0
	timeout "${REVIEWER_LADDER_FETCH_TIMEOUT:-60}" git fetch --quiet "$remote" \
		"+refs/heads/$branch:refs/remotes/$remote/$branch" 2>/dev/null ||
		print_status "warning" "could not refresh $base — reviewing against the local copy" >&2
	return 0
}

# _pr_head_sha OWNER REPO PR_NUMBER
# The forge's own answer for the PR's head commit — the ground truth a
# resolved checkout is asserted against (issue #487). Override via
# REVIEWER_LADDER_HEAD_SHA_CMD for tests. Empty on any `gh` error.
#
# REST, never GraphQL (issue #543): `gh pr view --json` is a GraphQL call,
# and this rung exists for when the forge is degraded — measured live
# 2026-09-27, GraphQL refused this exact call ("API rate limit already
# exceeded") while `gh api .../pulls/{n} --jq .head.sha` answered the same
# instant. A single scalar never needed GraphQL in the first place.
_pr_head_sha() {
	local owner="$1" repo="$2" pr_number="$3"
	if [ -n "${REVIEWER_LADDER_HEAD_SHA_CMD:-}" ]; then
		"$REVIEWER_LADDER_HEAD_SHA_CMD" "$owner" "$repo" "$pr_number"
		return $?
	fi
	gh api "repos/$owner/$repo/pulls/$pr_number" --jq '.head.sha' 2>/dev/null
}

# _pr_reviews_json OWNER REPO PR_NUMBER
# The PR's submitted reviews (REST), where the App's own coverage now lands
# (issue #624) — callers still pass issue comments, which hold only the
# pre-#624 markers. Override via REVIEWER_LADDER_REVIEWS_CMD for tests. `[]` on
# any error: no review read means "not covered", one extra review at worst.
_pr_reviews_json() {
	local owner="$1" repo="$2" pr_number="$3"
	if [ -n "${REVIEWER_LADDER_REVIEWS_CMD:-}" ]; then
		"$REVIEWER_LADDER_REVIEWS_CMD" "$owner" "$repo" "$pr_number"
		return $?
	fi
	gh api --paginate "repos/$owner/$repo/pulls/$pr_number/reviews?per_page=100" 2>/dev/null |
		jq -s 'add // []' 2>/dev/null || echo '[]'
}

# _pr_head_committed_at OWNER REPO PR_NUMBER
# The forge's own commit date for the PR's current head (issue #555): the ONLY
# ground truth `ladder_already_covered` can anchor a fallback-review marker's
# timestamp to. Without it, a marker that reviewed a since-superseded commit
# reads as covering the CURRENT head forever — the ladder's mirror image of
# #550. Override via REVIEWER_LADDER_HEAD_DATE_CMD for tests. Empty on any
# `gh` error (the caller then fails closed into "not covered" -- see
# ladder_already_covered).
#
# REST, never GraphQL, same reasoning as _pr_head_sha (issue #543): built on
# top of that same head-sha lookup, so a degraded GraphQL layer never blocks
# either call.
_pr_head_committed_at() {
	local owner="$1" repo="$2" pr_number="$3" sha
	if [ -n "${REVIEWER_LADDER_HEAD_DATE_CMD:-}" ]; then
		"$REVIEWER_LADDER_HEAD_DATE_CMD" "$owner" "$repo" "$pr_number"
		return $?
	fi
	sha="$(_pr_head_sha "$owner" "$repo" "$pr_number")"
	[ -n "$sha" ] || return 1
	gh api "repos/$owner/$repo/commits/$sha" --jq '.commit.committer.date' 2>/dev/null
}

# _pr_remote_url OWNER REPO
# The repository `_checkout_pr_worktree` fetches the PR's head FROM — always
# the forge's own owner/repo, never the caller's local `origin` remote
# (issue #487 review, CodeRabbit finding). `origin` can be a fork (no
# `refs/pull/*` at all — the codex rung would always refuse) or point at an
# unrelated repository (fetches a different PR's head entirely, though
# assert_worktree_matches_pr still catches that and fails closed). Override
# via REVIEWER_LADDER_REMOTE_URL_CMD for tests — real tests must never fetch
# over the network.
# ⚠️ For a PRIVATE repo this plain https URL needs a credential helper on
# PATH (e.g. `gh auth setup-git`, which this account's `gh` calls elsewhere
# already assume) — unverified beyond that; this lib does not itself manage
# credentials.
_pr_remote_url() {
	local owner="$1" repo="$2"
	if [ -n "${REVIEWER_LADDER_REMOTE_URL_CMD:-}" ]; then
		"$REVIEWER_LADDER_REMOTE_URL_CMD" "$owner" "$repo"
		return $?
	fi
	printf 'https://github.com/%s/%s.git\n' "$owner" "$repo"
}

# assert_worktree_matches_pr DIR OWNER REPO PR_NUMBER
# The severity of issue #487 in one check: a checkout is never trusted to be
# the PR's head just because something put it there — its HEAD must equal
# what the forge itself reports for that PR, checked live, every call.
# Fails closed (no match, no forge answer, no readable HEAD) rather than
# reviewing whatever happens to be at DIR.
#
# Sets ASSERT_WORKTREE_STATUS (issue #543) so the caller can tell an ABSENT
# forge answer from a CONTRADICTED one — those are different facts and only
# one of them means the checkout is wrong:
#   unanswerable — _pr_head_sha returned nothing (forge unreachable/refused)
#   mismatched   — a real answer came back, but HEAD differs (or unreadable);
#                  with refs/pull/N/head as the source, that means a stale ref
#   matched      — HEAD equals the forge's answer
assert_worktree_matches_pr() {
	local dir="$1" owner="$2" repo="$3" pr_number="$4"
	local wanted got
	ASSERT_WORKTREE_STATUS="unanswerable"
	wanted="$(_pr_head_sha "$owner" "$repo" "$pr_number")"
	[ -n "$wanted" ] || return 1
	ASSERT_WORKTREE_STATUS="mismatched"
	got="$(git -C "$dir" rev-parse HEAD 2>/dev/null)" || return 1
	[ -n "$got" ] || return 1
	if [ "$got" = "$wanted" ]; then
		ASSERT_WORKTREE_STATUS="matched"
		return 0
	fi
	return 1
}

# _checkout_pr_worktree OWNER REPO PR_NUMBER
# Resolves the PR's head into its OWN detached worktree — never the caller's
# ambient cwd (issue #487: `codex review` diffs whatever is checked out, and
# nothing previously connected that to the PR number it was handed). Sets
# PR_WORKTREE_DIR on success. Override via REVIEWER_LADDER_CHECKOUT_CMD for
# tests — it must print the resolved worktree dir on success, nothing on
# failure, same contract as the real implementation.
_checkout_pr_worktree() {
	PR_WORKTREE_DIR=""
	local owner="$1" repo="$2" pr_number="$3"
	if [ -n "${REVIEWER_LADDER_CHECKOUT_CMD:-}" ]; then
		PR_WORKTREE_DIR="$("$REVIEWER_LADDER_CHECKOUT_CMD" "$owner" "$repo" "$pr_number")"
		[ -n "$PR_WORKTREE_DIR" ]
		return $?
	fi
	local dir url ref
	dir="$(mktemp -d "${TMPDIR:-/tmp}/reviewer-ladder-pr${pr_number}-XXXXXX")" || return 1
	url="$(_pr_remote_url "$owner" "$repo")"
	# issue #857: FETCH_HEAD is one file shared by every worktree, so a
	# concurrent run's fetch could swap it between our fetch and worktree add.
	# A per-run ref is ours alone; deleted once the detached worktree exists.
	ref="refs/ladder/pr${pr_number}-$$-${dir##*-}"
	# issue #1025: refs/pull/N/head can lag a push; the sha REST reports is
	# served directly, so the assert below then holds by construction. The
	# pull ref is only the fallback (sha unreachable, or REST unanswered).
	local want_sha
	want_sha="$(_pr_head_sha "$owner" "$repo" "$pr_number")"
	if ! { [ -n "$want_sha" ] && git fetch --quiet "$url" "+$want_sha:$ref" 2>/dev/null; } &&
		! git fetch --quiet "$url" "+pull/$pr_number/head:$ref" 2>/dev/null ||
		! git worktree add --detach --quiet "$dir" "$ref" 2>/dev/null; then
		git update-ref -d "$ref" 2>/dev/null
		rmdir "$dir" 2>/dev/null
		return 1
	fi
	git update-ref -d "$ref" 2>/dev/null
	if ! assert_worktree_matches_pr "$dir" "$owner" "$repo" "$pr_number"; then
		if [ "$ASSERT_WORKTREE_STATUS" = "unanswerable" ]; then
			# issue #543: an ABSENT forge answer is not a CONTRADICTED one —
			# say which. This is the shape a GraphQL outage produces; the
			# checkout itself was never inspected.
			print_status "error" "PR #$pr_number: cannot reach the forge to verify the head — refusing"
		else
			print_status "error" "PR #$pr_number: checked-out HEAD is not the forge's head (refs/pull/$pr_number/head is stale, or its sha is unreachable) — refusing"
		fi
		git worktree remove --force "$dir" 2>/dev/null
		return 1
	fi
	PR_WORKTREE_DIR="$dir"
}

# _teardown_pr_worktree DIR
# Torn down after every use, success or failure — a leaked worktree per
# ladder ask is its own slow failure (issue #487's own scope note).
_teardown_pr_worktree() {
	local dir="$1"
	[ -n "$dir" ] || return 0
	git worktree remove --force "$dir" 2>/dev/null || rm -rf "$dir" 2>/dev/null
}

# _run_runtime_review RUNTIME MODEL FALLBACKS PR_NUMBER [WORKDIR]
# Invokes the resolved CLI's own non-interactive review subcommand and prints
# its findings. Override via REVIEWER_LADDER_RUN_CMD for tests/dry-run — never
# executed when DRY_RUN=1 (run_fallback_review returns before reaching this).
# WORKDIR (default: caller's cwd) is where the codex arm runs: `codex review`
# reads the working tree, it does not fetch a PR by number (issue #487), so
# the caller must hand it a checkout already proven to be the PR's head —
# see _checkout_pr_worktree. qwen's own `review run PR_NUMBER` needs no
# checkout at all and ignores WORKDIR.
_run_runtime_review() {
	local runtime="$1" model="$2" fallbacks="$3" pr_number="$4" workdir="${5:-.}"
	if [ -n "${REVIEWER_LADDER_RUN_CMD:-}" ]; then
		"$REVIEWER_LADDER_RUN_CMD" "$runtime" "$model" "$fallbacks" "$pr_number"
		return $?
	fi
	case "$runtime" in
	codex)
		# `codex review` has no --skip-git-repo-check (that flag belongs to
		# `codex exec`, the probe); measured live 2026-09-21 on #447, the first
		# real run: "unexpected argument '--skip-git-repo-check'". `-m` is a
		# global option and stays before the subcommand.
		local base
		base="$(_review_base_ref)" || {
			_note_setup_failure "cannot resolve the review base"
			print_status "error" "cannot resolve the review base (set REVIEWER_LADDER_BASE)"
			return 2
		}
		# `--base` and the positional [PROMPT] are mutually exclusive (measured
		# live on #434: "the argument '--base <BRANCH>' cannot be used with
		# '[PROMPT]'"); the PR label rides on --title instead.
		local output
		output="$(cd "$workdir" && codex -m "$model" review --base "$base" --title "PR #$pr_number")" || return 1
		# issue #487: an empty diff is never a legitimate review of an open PR
		# — it means the checkout matched the base, not the PR's head. Fail
		# closed instead of posting the runtime's own "nothing to say" text.
		if [ -z "$output" ] || [[ "$output" == *"No changes are present relative to the specified merge base"* ]]; then
			print_status "error" "codex reported an empty diff for PR #$pr_number — refusing to post it as a review"
			return 1
		fi
		# The comment must read as repo paths, never as this run's throwaway
		# worktree location — strip both the LOGICAL path handed to us and its
		# CANONICAL (symlink-resolved) form, since they can differ (e.g. macOS
		# `$TMPDIR` vs. its `/private/...` realpath) and either one can appear
		# verbatim in codex's own output.
		if [ "$workdir" != "." ]; then
			local real_workdir
			real_workdir="$(cd "$workdir" && pwd -P)" 2>/dev/null
			output="${output//"$workdir"\//}"
			if [ -n "$real_workdir" ] && [ "$real_workdir" != "$workdir" ]; then
				output="${output//"$real_workdir"\//}"
			fi
		fi
		printf '%s\n' "$output"
		;;
	qwen)
		local fb_args=() fb
		while read -r fb; do
			[ -n "$fb" ] || continue
			fb_args+=(--fallback-model "$fb")
		done <<<"$fallbacks"
		# No --json: that prints the raw result object, and the caller posts
		# this output verbatim as the review comment.
		qwen -m "$model" "${fb_args[@]}" review run "$pr_number"
		;;
	coderabbit)
		# Reviews the verified PR-head checkout against the base. Never
		# `--use-credits` or any paid flag (#626: no rung may spend money).
		local cr_base
		cr_base="$(cd "$workdir" && _review_base_ref)" || {
			_note_setup_failure "cannot resolve the review base"
			print_status "error" "cannot resolve the review base (set REVIEWER_LADDER_BASE)"
			return 2
		}
		local cr_out
		cr_out="$(cd "$workdir" && timeout "${REVIEWER_LADDER_RUN_TIMEOUT:-900}" \
			coderabbit review --agent --base "$cr_base" </dev/null)" || return 1
		# #642: --agent prints NDJSON events; post only the findings, never the stream.
		_coderabbit_render_findings <<<"$cr_out"
		;;
	kimi | copilot | claude)
		# No review subcommand: hand the verified checkout's diff in the prompt,
		# so no tool permission (and no --yolo/--allow-all) is ever needed.
		local rv_base diff prompt full total notice="" out
		rv_base="$(cd "$workdir" && _review_base_ref)" || {
			_note_setup_failure "cannot resolve the review base"
			print_status "error" "cannot resolve the review base (set REVIEWER_LADDER_BASE)"
			return 2
		}
		# The prompt is ONE argv string: Linux caps that at MAX_ARG_STRLEN (131072
		# bytes), so 200000 made every large diff fail with "Argument list too long"
		# before the CLI started (#634). 120000 leaves room for the prompt prefix.
		# #1351: a latin-1 fixture in the diff made the CLIs exit "invalid UTF-8 was
		# detected in one or more arguments". Escape each undecodable byte as \xNN
		# (visible to the reviewer) BEFORE the cap, and again AFTER it: the byte cut
		# can land inside a valid multibyte character and leave a partial sequence.
		perl -MEncode -e1 2>/dev/null || {
			_note_setup_failure "perl with the Encode module is required to escape the diff"
			print_status "error" "perl with the Encode module is required to escape the diff"
			return 2
		}
		full="$(git -C "$workdir" diff "${rv_base}...HEAD" | _utf8_escape_invalid)"
		diff="$(printf '%s' "$full" | head -c 120000 | _utf8_escape_invalid)"
		[ -n "$diff" ] || return 1
		# #636: a capped diff must not read as a complete review — the notice goes
		# into the prompt AND onto the posted body (the model may ignore the former).
		total="$(printf '%s' "$full" | wc -c)"
		if [ "$total" -gt 120000 ]; then
			notice="diff truncated at 120000 of $total bytes; this review covers only the first part"
		fi
		prompt="Review PR #$pr_number. Report concrete bugs and risks as a markdown list with file:line."
		[ "$runtime" = "claude" ] && prompt+=" You have no tools and cannot read files or run commands. Review only from the diff below and state anything you could not verify."
		[ -z "$notice" ] || prompt+=" NOTE: $notice; say so in the review."
		[ "$runtime" = "claude" ] && prompt+=" End with a '## Verdict' section giving the overall result."
		prompt+=" Diff:"$'\n'"$diff"
		if [ "$runtime" = "kimi" ]; then
			out="$(timeout "${REVIEWER_LADDER_RUN_TIMEOUT:-900}" kimi -p "$prompt" </dev/null)" || return 1
			printf '%s\n' "$out"
		elif [ "$runtime" = "claude" ]; then
			# NO tools at all, no MCP: the diff is already in the prompt, and it is
			# untrusted PR content. With Read/Grep/Glob, an injected instruction
			# could read ~/.config/ladder/app.pem or any credential and the
			# review body would publish it (#624 review). Measured: with these
			# flags a "Read /etc/hostname" request answers that no tool exists.
			local cl_out
			cl_out="$(cd "$workdir" && timeout "${REVIEWER_LADDER_RUN_TIMEOUT:-900}" \
				claude -p "$prompt" "${LADDER_CLAUDE_FLAGS[@]}" </dev/null)" || return 1
			_claude_require_verdict "$cl_out" || return 1
			printf '%s\n' "$cl_out"
		else
			out="$(timeout "${REVIEWER_LADDER_RUN_TIMEOUT:-900}" copilot -s -p "$prompt" </dev/null)" || return 1
			printf '%s\n' "$out"
		fi
		[ -z "$notice" ] || printf '\n> **Partial review:** %s.\n' "$notice"
		;;
	*)
		return 1
		;;
	esac
}

# _utf8_escape_invalid — stdin to stdout, each byte that is not valid UTF-8
# replaced by a literal \xNN so the text is safe as a CLI argument (#1351).
_utf8_escape_invalid() {
	perl -MEncode -0777 -pe '$_ = Encode::encode("UTF-8", Encode::decode("UTF-8", $_, sub { join "", map { sprintf "\\x%02x", $_ } @_ }))'
}

# _claude_require_verdict OUTPUT
# #666: a run that ended mid-investigation posted 59,857 chars of narration and
# raw <invoke> blocks as the review. A review is only a review when it ends in
# the '## Verdict' section the prompt asks for and carries no tool-call markup;
# anything else fails the rung so the ladder falls through and posts nothing.
_claude_require_verdict() {
	local out="$1"
	if [[ "$out" == *"<invoke"[[:space:]\>]* || "$out" == *"<function_calls>"* ]] ||
		! grep -qiE '^#{1,3}[[:space:]]*verdict([^[:alnum:]_]|$)' <<<"$out"; then
		print_status "error" "claude output is not a finished review (no verdict section) — refusing to post it"
		return 1
	fi
}

# _coderabbit_render_findings — NDJSON (stdin) from `coderabbit review --agent`
# to a markdown review on stdout (#642). Events seen live: review_context,
# status, heartbeat, finding {severity,fileName,codegenInstructions}, and
# complete {findings,reviewedFiles[]}. Non-JSON lines are dropped from a stream;
# input with no JSON at all is plain text and passes through unchanged. Fails (so
# the rung falls through) when a stream has neither a finding nor a complete
# event, or the input is blank — never posts the raw stream or an empty review.
_coderabbit_render_findings() {
	local out
	out="$(jq -rRs '
		. as $raw
		| [split("\n")[] | fromjson? | objects] as $ev
		| [$ev[] | select(.type == "finding")] as $f
		| ($ev | map(select(.type == "complete")) | last) as $c
		# No JSON at all: plain-text output is already a readable review — pass it
		# through. Only a parseable stream with nothing to post fails the rung.
		| if ($ev | length) == 0 then ($raw | sub("\\s+$"; ""))
		  elif ($f | length) == 0 and $c == null then empty else
			([$f[] | "- **\(.severity)** `\(.fileName)`: "
				+ ((.codegenInstructions // "") | sub("^[^\n]*\n\n"; ""))] | join("\n")),
			(if $c then "\n\(($c.findings // ($f | length))) finding(s) across \(($c.reviewedFiles // []) | length) reviewed file(s)."
			 else empty end)
		  end')" || return 1
	[ -n "$out" ] || return 1
	printf '%s\n' "$out"
}

# _write_ladder_probe none|ok — the last probe result, "<epoch> <none|ok>", in the shared
# git common dir, for the dispatch planner's "no rung available until ..." exclusion (#818).
# Fail soft: a write error must never fail the review.
_write_ladder_probe() {
	local dir
	dir="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || return 0
	printf '%s %s\n' "$(date +%s)" "$1" >"$dir/ladder-last-probe" 2>/dev/null || true
}

# _warn_if_not_on_roster OWNER REPO TOKEN
# dotfiles-linux-dev#1016: a review from a login the repo's `.review-bots.yaml`
# does not list is posted but never counted by the roster gate. Warn on stderr
# per post; a missing roster (404) or any read failure stays silent, never blocks.
# The parse is _gate_roster_logins' (review_thread_gate.sh), so the warning fires
# exactly when the gate would not count the login — keep the two in step.
_warn_if_not_on_roster() {
	local owner="$1" repo="$2" token="$3" login content roster logins
	login="$(ladder_poster_login)" || return 0
	[ -n "$login" ] || return 0
	# Two steps so a failed read (gh's status) stays silent while a readable empty roster warns.
	content="$(GH_TOKEN="$token" gh api "repos/$owner/$repo/contents/.review-bots.yaml" \
		--jq '.content' </dev/null 2>/dev/null)" || return 0
	roster="$(printf '%s' "$content" | base64 -d 2>/dev/null)" || return 0
	logins="$(printf '%s\n' "$roster" |
		sed -n 's/^[[:space:]]*-[[:space:]]*login:[[:space:]]*//p' | sed 's/\[bot\]$//')"
	grep -Fxq -- "${login%\[bot\]}" <<<"$logins" && return 0
	printf 'warning: %s/%s .review-bots.yaml does not list %s; add the line `  - login: %s`\n' \
		"$owner" "$repo" "$login" "$login" >&2
	return 0
}

# _post_pr_review OWNER REPO PR_NUMBER BODY HEAD_SHA
# Posts BODY as a submitted COMMENT review on HEAD_SHA, as the ladder App
# (issue #624) — the shape a review-roster gate counts, which an issue comment
# never was. Override via REVIEWER_LADDER_POST_CMD for tests/dry-run.
#
# REST, never GraphQL (issue #543), same reasoning as _pr_head_sha: posting is
# the last step of the one rung meant to survive a degraded forge — measured
# live 2026-09-21, a correct review was produced then thrown away with
# "GraphQL: API rate limit already exceeded" while REST stayed healthy.
_post_pr_review() {
	local owner="$1" repo="$2" pr_number="$3" body="$4" head_sha="$5" token
	if [ -n "${REVIEWER_LADDER_POST_CMD:-}" ]; then
		"$REVIEWER_LADDER_POST_CMD" "$owner" "$repo" "$pr_number" "$body" "$head_sha"
		return $?
	fi
	token="$(_ladder_app_token "$owner" "$repo")" || return 1
	_warn_if_not_on_roster "$owner" "$repo" "$token"
	# stderr is read only on failure (the 404 check); on success it passes
	# through to stderr untouched, as it did before #835.
	local err rc=0
	{ err="$(jq -cn --arg b "$body" --arg c "$head_sha" '{body: $b, commit_id: $c, event: "COMMENT"}' |
		GH_TOKEN="$token" gh api --method POST "repos/$owner/$repo/pulls/$pr_number/reviews" --input - 2>&1 >&3)" || rc=$?; } 3>&1
	[ -z "$err" ] || printf '%s\n' "$err" >&2
	[ "$rc" -eq 0 ] && return 0
	[[ "$err" != *"HTTP 404"* ]] || _note_setup_failure "posting the review returned 404"
	return 1
}

# _note_setup_failure REASON / _setup_reasons
# A setup failure (base unresolved, App not installed, post 404) is not an
# unavailable rung (#835), and the summary must name it. Rungs run inside
# $(...), so the reason travels through the file run_fallback_review points
# LADDER_SETUP_REASONS at; unset (a direct call) makes the note a no-op.
_note_setup_failure() {
	[ -z "${LADDER_SETUP_REASONS:-}" ] || printf '%s\n' "$1" >>"$LADDER_SETUP_REASONS"
	return 0
}
_setup_reasons() {
	[ -s "${LADDER_SETUP_REASONS:-}" ] || return 0
	awk '!seen[$0]++ { printf "%s%s", sep, $0; sep = "; " } END { print "" }' "$LADDER_SETUP_REASONS"
}

# --- hosted rung: greptile (dotfiles-linux-dev#713) -------------------------
#
# Order: coderabbit (the primary ask) -> greptile -> qwen -> codex -> kimi ->
# coderabbit CLI -> copilot -> claude. Graphite is deliberately NOT a rung yet: no
# Graphite review exists on any repo, so its bot login and notice format are
# unmeasured and are not guessed here.
#
# Queue-only: Greptile's automatic path is switched off repo-side (`autoReview: []`,
# blueprintx#737), so this function is the ONLY thing that starts a Greptile review,
# and only when the rung above is unavailable. A Greptile review on a head this
# ladder never asked about is reported as a configuration defect, never counted as a
# free review. The explicit ask text is NOT measured (every observed review was
# automatic); override with GREPTILE_ASK_TEXT. Never spends money: it posts a comment.
GREPTILE_ASK_TEXT="${GREPTILE_ASK_TEXT:-@greptileai review}"

# _pr_issue_comments_json OWNER REPO PR_NUMBER — REST, `[]`-unsafe on purpose:
# a failed read prints nothing so the caller fails closed.
_pr_issue_comments_json() {
	local owner="$1" repo="$2" pr_number="$3"
	if [ -n "${REVIEWER_LADDER_COMMENTS_CMD:-}" ]; then
		"$REVIEWER_LADDER_COMMENTS_CMD" "$owner" "$repo" "$pr_number"
		return $?
	fi
	_gh_page_strict "repos/$owner/$repo/issues/$pr_number/comments?per_page=100"
}

# _gh_page_strict ENDPOINT — a paginated REST list, or NOTHING and rc 1 when the read
# failed. Unlike a bare `gh | jq -s`, a failed `gh` never becomes a valid `[]`.
_gh_page_strict() {
	local raw
	raw="$(gh api --paginate "$1" 2>/dev/null)" || return 1
	printf '%s' "$raw" | jq -s 'add // []' 2>/dev/null
}

_pr_reviews_json_strict() {
	if [ -n "${REVIEWER_LADDER_REVIEWS_CMD:-}" ]; then
		"$REVIEWER_LADDER_REVIEWS_CMD" "$1" "$2" "$3"
		return $?
	fi
	_gh_page_strict "repos/$1/$2/pulls/$3/reviews?per_page=100"
}

# _ladder_ask_author — the login the ask comment is posted as (empty when unknown).
_ladder_ask_author() {
	if [ -n "${REVIEWER_LADDER_ASK_AUTHOR_CMD:-}" ]; then
		"$REVIEWER_LADDER_ASK_AUTHOR_CMD"
		return $?
	fi
	gh api user --jq .login 2>/dev/null
}

_post_issue_comment() {
	local owner="$1" repo="$2" pr_number="$3" body="$4"
	if [ -n "${REVIEWER_LADDER_ASK_POST_CMD:-}" ]; then
		"$REVIEWER_LADDER_ASK_POST_CMD" "$owner" "$repo" "$pr_number" "$body"
		return $?
	fi
	gh api --method POST "repos/$owner/$repo/issues/$pr_number/comments" -f body="$body" >/dev/null
}

# run_hosted_rungs OWNER REPO PR_NUMBER
# Returns 0 when the greptile rung is engaged for this head (ask posted, ask already
# pending, or already reviewed), 1 when the ladder should fall through to
# run_fallback_review. Fails closed: any unreadable input is a fall-through.
run_hosted_rungs() {
	local owner="$1" repo="$2" pr_number="$3" head_sha comments reviews verdict unsolicited ask_body ask_author refused

	if [[ " ${LADDER_SKIP_RUNGS:-} " == *" greptile "* ]]; then
		print_status "info" "rung greptile excluded earlier this run"
		return 1
	fi

	head_sha="$(_pr_head_sha "$owner" "$repo" "$pr_number")"
	comments="$(_pr_issue_comments_json "$owner" "$repo" "$pr_number")" || comments=""
	reviews="$(_pr_reviews_json_strict "$owner" "$repo" "$pr_number")" || reviews=""
	if [ -z "$head_sha" ] || [ -z "$comments" ] || [ -z "$reviews" ]; then
		print_status "info" "rung greptile skipped: head, comments or reviews unreadable"
		return 1
	fi

	# dotfiles-linux-dev#804: the newest Greptile item being a credit/plan refusal means the
	# rung cannot review anything -- no ask, no "unsolicited" warning, fall through.
	refused="$(jq -cn --argjson r "$reviews" --argjson c "$comments" '{reviews: $r, comments: $c}' |
		python3 "$LIB_DIR/slot_classify.py" greptile-refused)"
	if [ "$refused" = "REFUSED" ]; then
		print_status "info" "rung greptile skipped: trial credits exhausted"
		return 1
	elif [ "$refused" != "OK" ]; then
		print_status "info" "rung greptile skipped: refusal check unreadable (${refused:-no output})"
		return 1
	fi

	# The marker is plain text anyone can type: it is credited only from the account the
	# ladder posts as. An unreadable identity credits nothing (fail closed).
	ask_author="$(_ladder_ask_author)"
	unsolicited="$(jq -cn --argjson r "$reviews" --argjson c "$comments" --arg a "$ask_author" \
		'{reviews: $r, comments: $c, ask_author: $a}' |
		python3 "$LIB_DIR/slot_classify.py" greptile-unsolicited)"
	if [[ "$unsolicited" == UNSOLICITED\|* ]]; then
		print_status "warning" "greptile CONFIGURATION DEFECT on PR #$pr_number: unsolicited review on head(s) ${unsolicited#UNSOLICITED|} (autoReview should be off, blueprintx#737)"
		# The current head is already reviewed: a further ask would duplicate it.
		if [[ "${unsolicited#UNSOLICITED|}" == *"${head_sha:0:12}"* ]]; then
			print_status "info" "rung greptile: current head already reviewed unasked — not asking again"
			return 1
		fi
	fi

	# Classify BEFORE honouring a pending ask: an exhaustion notice posted after our
	# ask must still fall through, not read as "verdict pending" forever.
	verdict="$(printf '%s' "$comments" | python3 "$LIB_DIR/slot_classify.py" greptile)"
	if [[ "$verdict" != FREE\|* ]]; then
		print_status "info" "rung greptile skipped: slot reads $verdict"
		return 1
	fi

	# A pending ask has a bounded lifetime: an ask that drew no review within
	# GREPTILE_ASK_TTL seconds (default 2h) is dead, so the ladder falls through
	# to the local reviewers instead of reporting "pending" forever.
	local pending
	pending="$(printf '%s' "$comments" | jq -r --arg a "$ask_author" \
		--arg m "ladder-ask:greptile head=${head_sha:0:12}" --argjson ttl "${GREPTILE_ASK_TTL:-7200}" \
		'[.[] | select(.user.login == $a and ((.body // "") | contains($m)))] | last // empty
		 | if ((now - (.created_at | fromdateiso8601)) <= $ttl) then "fresh" else "stale" end' 2>/dev/null)"
	if [ -n "$ask_author" ] && [ "$pending" = "fresh" ]; then
		print_status "info" "rung greptile: ask for this head already posted — verdict pending"
		return 0
	fi
	if [ -n "$ask_author" ] && [ "$pending" = "stale" ]; then
		print_status "info" "rung greptile skipped: ask for this head went unanswered past its lifetime"
		return 1
	fi

	# One ask per window, shared with CodeRabbit's (dotfiles-linux-dev#548).
	if [ -z "${REVIEWER_LADDER_CLAIM_CMD:-}" ]; then
		# shellcheck source=dispatch_claims.sh
		source "$LIB_DIR/dispatch_claims.sh" 2>/dev/null || true
	fi
	if [ "$("${REVIEWER_LADDER_CLAIM_CMD:-claim_review_ask}" 2>/dev/null)" != "GRANTED" ]; then
		print_status "info" "rung greptile skipped: the shared review-ask budget is spent or undecidable"
		return 1
	fi

	ask_body="$GREPTILE_ASK_TEXT"$'\n\n'"<!-- ladder-ask:greptile head=$head_sha -->"
	if ! _post_issue_comment "$owner" "$repo" "$pr_number" "$ask_body"; then
		print_status "error" "rung greptile: posting the ask failed"
		return 1
	fi
	print_status "info" "rung greptile: ask posted for ${head_sha:0:12} — requested, verdict pending"
	return 0
}

# run_fallback_review OWNER REPO PR_NUMBER MERGE_STATE PUSHED_EPOCH NOW_EPOCH COMMENTS_JSON [--dry-run]
# The one entrypoint callers use. One PR per call is the blast-radius cap
# (issue #444 item 6) — there is no loop-over-PRs form of this function.
# COMMENTS_JSON is the PR's issue-comment array as gh returns it (see
# ladder_already_covered). DRY_RUN=1 (env) or a trailing --dry-run resolves
# and prints the chosen rung+model WITHOUT invoking a runtime, probing, or
# posting anything (issue #444 item 7) — tests and manual verification MUST
# use this path. A dry run therefore reports the cache's top-ranked candidate
# UNPROBED: the probe is itself a live model call, and "no runtime" has to
# mean no runtime.
run_fallback_review() {
	# Owns the setup-failure reasons file (#835) so every return path cleans it up.
	local LADDER_SETUP_REASONS rc=0
	LADDER_SETUP_REASONS="$(mktemp)" || {
		print_status "error" "reviewer ladder: mktemp failed — cannot track setup failures"
		return 1
	}
	_run_fallback_review "$@" || rc=$?
	rm -f "$LADDER_SETUP_REASONS" "$LADDER_SETUP_REASONS.base"
	return "$rc"
}

_run_fallback_review() {
	local owner="$1" repo="$2" pr_number="$3" merge_state="$4" \
		pushed="$5" now="$6" comments="$7"
	local dry_run="${DRY_RUN:-0}"
	[ "${8:-}" = "--dry-run" ] && dry_run=1

	# issue #555: the head's own commit date anchors a marker's freshness.
	# issue #564: the head's own SHA anchors which commit the marker actually
	# reviewed. Both fetched once, up front, since ladder_already_covered has
	# no way to resolve either itself (it takes plain JSON in, never a `gh`
	# call).
	local head_date head_sha
	head_date="$(_pr_head_committed_at "$owner" "$repo" "$pr_number")"
	head_sha="$(_pr_head_sha "$owner" "$repo" "$pr_number")"

	# Every marker reader requires a non-empty SHA, so a review posted without
	# one is spent and can never count as coverage — the next run repeats it.
	# Fail closed BEFORE any model call rather than after.
	if [ -z "$head_sha" ]; then
		print_status "error" "PR #$pr_number: cannot resolve the head SHA — refusing to review without one"
		return 1
	fi

	local coverage
	coverage="$(jq -cn --argjson c "${comments:-[]}" --argjson r "$(_pr_reviews_json "$owner" "$repo" "$pr_number")" \
		'($c | if type == "array" then . else [] end) + ($r | if type == "array" then . else [] end)' 2>/dev/null)" ||
		coverage="${comments:-[]}"
	if ladder_already_covered "$coverage" "$head_date" "$head_sha"; then
		print_status "info" "PR #$pr_number already covered by a higher rung — skipping"
		return 0
	fi
	if ! ladder_candidate_ok "$merge_state" "$pushed" "$now"; then
		print_status "info" "PR #$pr_number is not a fallback candidate (DIRTY or recently pushed)"
		return 1
	fi

	# Dynamic scoping: these locals are what the probes read while we are on
	# the stack, so a dry run never reaches the real `codex`/`qwen` binaries.
	# `true` accepts every candidate, which is exactly "unprobed".
	local REVIEWER_LADDER_CODEX_PROBE="${REVIEWER_LADDER_CODEX_PROBE:-}" \
		REVIEWER_LADDER_QWEN_PROBE="${REVIEWER_LADDER_QWEN_PROBE:-}" \
		REVIEWER_LADDER_KIMI_PROBE="${REVIEWER_LADDER_KIMI_PROBE:-}" \
		REVIEWER_LADDER_CODERABBIT_PROBE="${REVIEWER_LADDER_CODERABBIT_PROBE:-}" \
		REVIEWER_LADDER_COPILOT_PROBE="${REVIEWER_LADDER_COPILOT_PROBE:-}" \
		REVIEWER_LADDER_CLAUDE_PROBE="${REVIEWER_LADDER_CLAUDE_PROBE:-}"
	if [ "$dry_run" = "1" ]; then
		: "${REVIEWER_LADDER_CODEX_PROBE:=true}"
		: "${REVIEWER_LADDER_QWEN_PROBE:=true}"
		: "${REVIEWER_LADDER_KIMI_PROBE:=true}"
		: "${REVIEWER_LADDER_CODERABBIT_PROBE:=true}"
		: "${REVIEWER_LADDER_COPILOT_PROBE:=true}"
		: "${REVIEWER_LADDER_CLAUDE_PROBE:=true}"
	fi

	# A rung whose probe passed but whose REVIEW fails (non-zero exit) or
	# returns nothing is appended to LADDER_SKIP_RUNGS and the ladder resolves
	# again — it never stops at the first rung that merely proved it is logged
	# in, and an empty review is never posted as a clean one (#626 review).
	local LADDER_SKIP_RUNGS="${LADDER_SKIP_RUNGS:-}" attribution findings
	# #835: a rung that died on its own setup is not an unavailable rung, and the
	# summary must not read as one. Setup is detected by a recorded reason, never
	# by exit code: a reviewer CLI's own usage error exits 2 too.
	local setup_reasons
	local LADDER_PR_CTX="$owner $repo $pr_number"
	while :; do
		if ! resolve_fallback_reviewer; then
			_write_ladder_probe none
			setup_reasons="$(_setup_reasons)"
			# Mixed walks happen (one rung failed setup, the rest were
			# unavailable), so the setup part is appended, never substituted.
			print_status "warning" "no rung available (qwen, codex, kimi, coderabbit, copilot, claude all unavailable or failed)${setup_reasons:+ — setup failed: $setup_reasons}"
			return 1
		fi

		attribution="$(ladder_attribution_line "$LADDER_RUNTIME" "$LADDER_MODEL" "$LADDER_SIGNAL" "$head_sha")"

		if [ "$dry_run" = "1" ]; then
			print_status "info" "DRY RUN (candidates unprobed) — would probe, then post to PR #$pr_number: $attribution"
			return 0
		fi

		# qwen's own `review run PR_NUMBER` fetches the PR itself (issue #487);
		# every other rung reads a verified PR-head checkout.
		local workdir="." worktree_dir=""
		if [[ " codex $LADDER_CLI_RUNGS " == *" $LADDER_RUNTIME "* ]]; then
			if ! _checkout_pr_worktree "$owner" "$repo" "$pr_number"; then
				print_status "error" "PR #$pr_number: cannot check out a verified head for $LADDER_RUNTIME — refusing to review"
				return 1
			fi
			workdir="$PR_WORKTREE_DIR"
			worktree_dir="$PR_WORKTREE_DIR"
		fi

		local rc=0
		findings="$(_run_runtime_review "$LADDER_RUNTIME" "$LADDER_MODEL" "$LADDER_FALLBACK_MODELS" "$pr_number" "$workdir")" || rc=$?
		[ -n "$worktree_dir" ] && _teardown_pr_worktree "$worktree_dir"
		if [ "$rc" -eq 0 ] && [ -n "${findings//[[:space:]]/}" ]; then
			break
		fi
		print_status "info" "rung $LADDER_RUNTIME skipped: review failed or returned nothing"
		LADDER_SKIP_RUNGS="$LADDER_SKIP_RUNGS $LADDER_RUNTIME"
	done

	_write_ladder_probe ok
	local body
	body="$attribution"$'\n\n'"$findings"
	local post_rc=0 reasons
	# Reasons from earlier rungs belong to those rungs, not to a post failure.
	: >"$LADDER_SETUP_REASONS"
	_post_pr_review "$owner" "$repo" "$pr_number" "$body" "$head_sha" || post_rc=$?
	reasons="$(_setup_reasons)"
	if [ "$post_rc" -ne 0 ] && [ -n "$reasons" ]; then
		print_status "warning" "review not posted — setup failed: $reasons"
	fi
	return "$post_rc"
}
