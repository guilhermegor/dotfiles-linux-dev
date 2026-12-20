# Shared memory server for all machines and harnesses

Issue: dotfiles-linux-dev#1308 (research; no implementation here).
Status: DRAFT 3 - five questions answered from docs and local measurements;
end-to-end remote use is unverified (server-PC items listed below).

## Problem

Text memory (MEMORY.md, lessons, skills, AGENTS.md) travels through
ai-clients-state and merges. claude-mem's searchable memory does not: it is a
local SQLite database (WAL mode, `~/.claude-mem/claude-mem.db`, per
claude-mem `docs/public/architecture/database.mdx`, v17.14.1), single-writer
and unmergeable. Today it stays on one machine by decision.

## Baseline to beat: keep only the text layer

Zero new infrastructure, already works on every harness. Cost: no searchable
history on the other machines. Every option below must justify its operating
cost against this.

## Method and versions

- claude-mem 17.14.1 (Apache-2.0), read from the installed plugin source and
  its shipped docs: `docs/remote-worker-capture.md`, `docs/server.md`,
  `docs/docker.md`, `docs/server-parity-map.md`,
  `docs/public/configuration.mdx`, `src/servers/mcp-http.ts`,
  `src/servers/mcp-server.ts`, `src/shared/worker-url.ts`.
- Experiments ran on an empty data directory under a scratch dir, bound to
  127.0.0.1, with Bun 1.5.0 installed inside that scratch dir only. The live
  claude-mem worker and database were never touched. No private data is used.
- Codex CLI 0.179.0 (local `codex mcp add --help`), Kimi Code 2.10.1 (local
  `kimi --help`), plus the vendor docs cited per claim.

## Q1. Can claude-mem's worker run on one host and serve remote clients?

Supported by the documentation for the legacy SQLite worker (end-to-end
unverified here), by design since the remote-worker-capture
feature.

- Source `docs/remote-worker-capture.md`: the shared worker "owns the database,
  vector index, observer and processing spool"; clients keep their hooks and
  MCP connection and set `CLAUDE_MEM_WORKER_URL`. Non-loopback needs `https`
  (also enforced in `src/shared/worker-url.ts`: "must use https for
  non-loopback workers"). A non-empty URL means clients never start, kill or
  restart a worker.
- Hooks write to a client-local spool (`state/hook-spool/`), then upload to
  `POST /api/spool/ingest` with an fsynced, acknowledged, deduplicated
  handoff; an outage keeps the outbox and retries on the next hook (docs, same
  file, "Delivery and failures").
- Two secrets are required, measured here: with a local API token set in
  `settings.json` and an ingest token set, `/api/stats` and `/api/readiness`
  returned 401 without the token and `/api/stats` 200 with
  `X-Claude-Mem-Token`; `/api/spool/ingest` returned 401 with a wrong token and
  reached protocol validation (400 `UNSUPPORTED_SPOOL_PROTOCOL` for an empty
  body) with both headers. `/api/health` stays open. Ingest with no ingest
  token configured answered 503 "disabled".
- MEASURED PITFALL: `CLAUDE_MEM_LOCAL_API_TOKEN` is file-only; setting it as an
  environment variable did nothing, and `POST /api/admin/restart` answered 200
  unauthenticated on loopback. Docs confirm: a TLS proxy on the worker's own
  machine makes every request look local, "including `/api/admin/*`. Block
  those paths at the proxy". The token only reaches the remote host when
  `CLAUDE_MEM_LOCAL_API_TOKEN_REMOTE_HOST` equals `CLAUDE_MEM_WORKER_HOST`
  (configuration.mdx, "Remote worker capture").
- `CLAUDE_MEM_ALLOWED_ORIGINS` must list the client-facing origin or the worker
  answers 403; assumed format: full origin with scheme (`https://<host>`).
  Measured: a
  spoofed `Host` header got 403. Whether the setting checks `Host`, `Origin` or
  both is NOT verified; read its handler before writing the value.
- Remote limits: the MCP server refuses transcript-archive tools against a
  non-loopback worker and drops transcripts from `/api/search`
  (`src/servers/mcp-server.ts`, the transcript-tool guard, lines ~198-222 in
  17.14.1). The worker's observer runs on
  the server, so the server needs the observer provider credentials
  (`CLAUDE_MEM_PROVIDER`, default `claude`). Cost and credential placement are
  a decision for the owner.
- Alternative runtime: "Claude-Mem Server (beta)": Postgres + Valkey/BullMQ +
  API keys (`docs/server.md`). Rejected for now: beta, 4 services, and
  `docs/server-parity-map.md` lists most legacy routes (`/api/import`,
  `/api/settings`, stats, projects) as unsupported, so it is not a drop-in for
  the existing hooks.

## Q2. Multi-client MCP memory servers; Codex and Kimi transports

claude-mem's own MCP HTTP front (`src/servers/mcp-http.ts`) binds loopback
only and refuses any other host ("serving that to a network is a product
decision this transport does not make"). So non-Claude harnesses cannot use it
across the network. What should work instead: run claude-mem's stdio
`mcp-server.cjs` on each client with `CLAUDE_MEM_WORKER_URL` set (the stdio
server talks to the remote worker through `workerHttpRequest`). Only its
failure behavior was measured (Q5); a successful remote search is gate 1.
This gives Codex and Kimi search only: capture comes from claude-mem's
Claude Code hooks, and no capture path for them was found or tested.
That needs the claude-mem plugin files on each client.

Harness transports:

- Codex 0.179.0: stdio and streamable HTTP; `codex mcp add --url <URL>
  --bearer-token-env-var <VAR>` (local help). Config keys `url`,
  `bearer_token_env_var`, `http_headers`, `startup_timeout_sec` (default 10),
  `tool_timeout_sec` (default 60) per the Codex MCP docs
  (learn.chatgpt.com/docs/extend/mcp, fetched 2026-12). SSE not documented.
- Kimi Code 2.10.1: `~/.kimi-code/mcp.json` (or `$KIMI_CODE_HOME`), HTTP entry
  `url` + `headers` or `bearerTokenEnvVar`, stdio entry `command/args/env`,
  SSE only with `transport: "sse"`; `startupTimeoutMs`, `toolTimeoutMs`
  per server (moonshotai.github.io/kimi-code/en/customization/mcp). There is
  no `kimi mcp add`; use `/mcp-config` or edit the file. The older kimi-cli
  docs (`~/.kimi/mcp.json`, `kimi mcp add`) describe a different CLI; this
  machine has `~/.kimi-code`.

Other MCP memory servers (README claims, not tested here):

| Server | Transport | Multi-client | Note |
|---|---|---|---|
| modelcontextprotocol/servers `memory` | stdio default, `--transport streamable-http` | file lock, 60 s write wait; warns network filesystems may break locking | JSONL graph, no search ranking, no history capture |
| doobidoo/mcp-memory-service | local MCP, `--http` REST, remote MCP over HTTPS+OAuth | shared store, SQLite/Cloudflare/hybrid | Apache-2.0; delta-sync off by default |
| getzep/graphiti MCP | stdio, http | no auth ("Any caller can read, change, or delete all graph data") | needs an LLM API key; reference implementation |

None replaces claude-mem's capture hooks, so adopting one means losing the
existing observation history format. Not evaluated: mem0/OpenMemory, Basic
Memory, Letta.

## Q3. Auth and exposure (Tailscale)

- Tailscale Serve exposes a local port to the tailnet only, with a MagicDNS
  certificate (https, which claude-mem requires); Funnel is the public variant
  and must never be enabled (tailscale.com/kb/1312/serve). Serve adds
  `Tailscale-User-Login` identity headers but not for tagged devices, so do not
  rely on them as the only auth.
- ACL grants are default-deny; tag the server and restrict `dst` to the one
  port (tailscale.com/kb/1337/acl-syntax; exact grant syntax with a port
  restriction NOT verified, see "Not verified").
- Defense in depth: tailnet ACL, https via Serve, claude-mem local API token +
  ingest token (the local token may be skipped for requests that arrive via
  a same-host proxy and look local, Q1 and gate 3; until measured through
  the proxy, the ACL may be the only layer that holds), worker bound to
  loopback behind Serve, `/api/admin/*` blocked at the proxy (see pitfall
  above). Not verified: whether `tailscale serve`
  path mounts can express an allowlist that omits `/api/admin/*`; if not, a
  small reverse proxy (e.g. Caddy) between Serve and the worker is mandatory.

## Q4. Migrating existing data

Measured on scratch data only (never the live database): `sqlite3 <db>
".backup '<new>'"` produced a copy that passed `PRAGMA integrity_check`
(`ok`), and a worker started on a fresh data directory containing only that
file booted to `initialized: true` (v17.14.1). That shows `.backup` produces a
usable file on the same machine; moving it to another host is untested. The
scratch DB was empty (81
schema objects, user_version 278), so it proves the mechanism, not the volume:
time and size of a real migration are a first implementation step. The database
is not the whole state: the worker also owns the vector index and a processing
spool (Q1), and neither was copied or tested. The runbook must drain the spool
before the copy, and copy or rebuild the index, whichever a test on real data
shows to work. Procedure proposal:

1. Keep Serve off, so no client can reach the new worker yet. End every agent
   session on every machine, so no hook writes during the migration, and
   check that no detached spool uploader is still running and every spool
   is empty or accounted for (ending a session does not stop that process).
   Do not start agent sessions again until step 5 is done AND the client
   filter of follow-up 9 is deployed (gate 10): the filter does not exist
   when this runbook first runs, so anything captured earlier goes in
   unscrubbed.
2. On the SOURCE machine, let its worker drain its own spool, then stop it.
   On every other machine, stop the worker and DELETE its pending spool,
   then set `CLAUDE_MEM_WORKER_URL`. Those events were captured with no
   client-side filter, so they would reach the server unscrubbed; they are
   dropped on purpose and each machine's local `claude-mem.db` is left
   untouched (rollback below uses it). Exact spool
   paths are named by the runbook issue. Set the URL on the source last.
   claude-mem's own snapshots under `~/.claude-mem/backups/auto` hold
   unscrubbed copies: delete them on the source after step 4 passes (the
   source database itself stays, see "Keep the source data" below), and
   turn them off on the server (bounded backups are follow-up 4's job).
3. Take a `.backup` copy of the database only, never touching the original
   files, and scrub the COPY under the data policy below (secrets, `.env`
   and key content, employer-project sessions), then verify the scrub.
   "Employer-project sessions" needs a matching rule the owner supplies
   (project paths or repo remotes, mapped to the database's project
   column); step 3 cannot start until that rule exists. Deleting rows
   does not erase their bytes, so the scrub must: set `PRAGMA
   secure_delete=ON` before the deletes, rebuild any FTS tables, run
   `VACUUM`, checkpoint and truncate the WAL
   (`PRAGMA wal_checkpoint(TRUNCATE)`), and verify by searching the raw
   file bytes of the copy for the removed strings, not by queries alone.
   The vector index is never copied: it is rebuilt on the server from the
   scrubbed database, because an index keeps source text and would bypass
   the scrub.
4. Transfer over Tailscale, start the server worker on it, rebuild the index,
   compare row counts and sample searches with the scrubbed copy. Before
   running the rebuild on real data, find out whether index building calls
   an embedding provider (cost, time, and scrubbed data leaving the
   server); that is not yet known.
5. Turn Serve on.

Rollback before step 5: unset `CLAUDE_MEM_WORKER_URL`, restart the source
worker on the untouched source data; non-source machines go back to their
own untouched local databases (only their pending spool was dropped).
Rollback after step 5: the same, and every observation captured on the
server since then is lost, since databases cannot be merged. Run the gates
that need real use (2, 4, 11) on a trial period the owner accepts losing.

Keep the source database, on the source machine and untouched, until that
trial period ends and the owner accepts the server, not merely until step 4
passes; rollback after step 5 depends on it. This assumes ONE source database:
databases cannot be merged, so local history on any other client is dropped
unless the owner decides otherwise.
Keep the same claude-mem version on both ends. `npx claude-mem restore`
refuses to run when `CLAUDE_MEM_WORKER_URL` is set
(`src/npx-cli/commands/restore.ts`), so run it on the server. Server-beta has
no SQLite importer (parity map: `/api/import` unsupported).

## Q5. Degradation when the server is unreachable

Measured with the stdio MCP server against a scratch worker, tool `search`:

| Target | Result | Time |
|---|---|---|
| closed loopback port | clean error "worker could not complete this request" | 1.0 s |
| unresolvable DNS name | same clean error | 0.03 s |
| non-routable address (packets dropped, like a down peer) | same clean error | 30.0 s (default `CLAUDE_MEM_API_TIMEOUT_MS`) |
| non-routable, `CLAUDE_MEM_API_TIMEOUT_MS=3000` in client settings | same clean error | 3.0 s |

So there is no hang, but a dropped-packet failure costs 30 s per tool call by
default; the client setting must be lowered. 3000 ms was tuned only against a
dropped-packet address; set it from the measured real-link search latency,
and keep it a per-machine setting. Hooks: docs say
they always exit 0 and keep an outbox (hook health check 3 s,
`src/shared/hook-constants.ts`); measured: the PostToolUse
observation hook against the dropped-packet address and against a closed port
both exited 0 in about 0.2 s and left the event in the client-local
`state/hook-spool/` (upload is a detached process), so that hook does not
block the agent. Hooks that read context synchronously (session start) were
not measured and may wait for the 3 s health check or the API timeout. Codex
and Kimi per-server timeouts above bound their side independently.

## Options

A. Keep only the text layer (baseline).
B. One legacy claude-mem worker on the server PC, reached via `CLAUDE_MEM_WORKER_URL`
   over Tailscale Serve, plus a reverse proxy that blocks `/api/admin/*`
   (Serve to a loopback worker makes requests look local, Q1). Claude Code
   captures and searches; Codex and Kimi only search, through a local stdio
   `mcp-server.cjs` entry carrying `CLAUDE_MEM_WORKER_URL` (never the
   loopback-only HTTP front). The data policy is therefore enforced on
   Claude Code captures only.
C. claude-mem Server beta (Postgres + Valkey).
D. A different MCP memory server (table in Q2).

Provisional recommendation: B, on top of A. A is not switched on by a failure:
the text layer is always loaded, so when the server is down history search is
lost, new captures wait in the client spool, and session start may be slower
(gate 11); nothing else is missing. C and D rejected for now (reasons above). Final choice belongs to
the owner.

Go / no-go: B is a candidate, not a decision. Stay on A unless all of these pass
on the server PC:

1. from two client machines, an MCP search over https with the token returns
   results stored by the other machine (the core feature, unverified here);
2. two machines capturing at once lose, duplicate or reorder no observation;
3. from another tailnet machine, `/api/admin/*` is refused, and `/api/search`,
   `/api/stats` and ingest without a token get 401 through the proxy (the
   token layer may be bypassed for requests that look local, Q1; if it
   is, the reverse proxy in option B must enforce the token itself), and
   a client-held token cannot reach admin even with the path block off;
4. the outbox drains completely after an outage;
5. for queries that match no scrubbed row, the migrated server returns the
   same result set (rank order not required) as the unscrubbed source
   database;
6. the observer's provider credentials and monthly cost on the server are
   accepted by the owner;
7. Tailscale Funnel is off for the server (`tailscale funnel status`);
8. with the token in the server's `settings.json`, `/api/admin/restart` from a
   local process on the server needs it (seen unauthenticated only when the
   token was set through the ineffective environment variable);
9. a restored database plus a rebuilt index returns the same searches;
10. the data policy below is enforced and tested before ANY real data reaches
    the server, migrated or captured;
11. with the server down, session-start latency on a client stays acceptable;
12. with the server unreachable, a Codex session still starts within its
    10 s `startup_timeout_sec`.

### Data policy (owner decision, 2026-12-20)

The server holds tool output from every machine, and the observer's provider
reads it, so the policy is about what enters, not only how long it stays.

- Retention: keep every memory; nothing is deleted automatically.
- Disk: warn at 80% of the disk. The owner chooses what to remove; the oldest
  entries are first exported to a compressed archive, then deleted.
- Backups: bounded, proposed 7 daily and 4 weekly, since each is a full copy.
- Secrets: redact known credential patterns before storing, and never capture
  the content of `.env` or key files.
- Employer projects: sessions in them are not captured to this server. The
  matching rule (which paths or repos count) is an owner input still to be
  defined; see Q4 step 3.
- Deleted entries stay in the bounded backups (up to 4 weeks) and in the
  off-server copy of follow-up 4 until those age out. The export archive
  holds the same sensitive data: store it off the server's data directory
  and protect it like the database (location is an owner decision).
- Search results reach whichever model the harness uses: with Codex and Kimi
  searching the shared memory, content captured in Claude Code sessions is
  sent to OpenAI and Moonshot. Acceptable or not is an owner decision, open.
- Encryption at rest: still open, decide when the server is provisioned.

## Not verified / needs the server PC (first implementation step)

- Success-path search through `https` + token to a non-loopback host (only
  loopback HTTP was reachable here, and clients never forward the token to a
  loopback worker).
- Real tailnet latency, Serve certificate flow, ACL grant text.
- Outbox drain after the server returns (retry and dedup on a real link).
- Observer provider credentials and cost on the server.
- Whether rebuilding the vector index calls an embedding provider (cost, time,
  scrubbed data sent to a third party); decide before Q4 step 4 on real data.
- Whether claude-mem keeps `settings.json` at mode 600 when it rewrites it
  (it may write a new file under the default umask); check after a rewrite
  and add the mode to the deploy check of follow-up 3.
- Backup retention (`sqlite3 .backup`, keep last N) schedule; claude-mem also
  ships its own `backup` snapshots under `~/.claude-mem/backups/auto`.
- Behavior with two machines capturing concurrently into one worker.
- Whether client-side redaction (follow-up 9, gate 10) is possible without
  patching claude-mem: it needs a pre-spool filter hook, which was not found.
  If none exists, gate 10 means a maintained patch, in tension with version
  pinning. This decides whether B is feasible at all.
- Whether `CLAUDE_MEM_WORKER_HOST` is read when `CLAUDE_MEM_WORKER_URL` is
  set, and whether Serve keeps the client's `Host`/`Origin` when it proxies
  to loopback; both decide between silent 401/403 and a working setup.
- Whether a full server disk still lets client hooks exit 0, and the
  observer provider's own retention terms for content from every machine.

## Proposed follow-up issues (NOT filed; owner picks the option first)

1. Provision the Ubuntu Server: claude-mem worker as a systemd unit under a
   dedicated service user, bound to loopback. The local API token is
   file-only (Q1), so it lives in that user's claude-mem `settings.json`,
   owned by the service user, mode 600 (not a systemd `EnvironmentFile`).
   Check whether that token also grants `/api/admin/*`; if it does, every
   client holding it is an admin, and the proxy block in item 2 is the only
   barrier. Also set `CLAUDE_MEM_ALLOWED_ORIGINS`
   to the Serve origin with its scheme (`https://<host>.<tailnet>.ts.net`);
   the scheme requirement is an assumption until its handler is read (Q1).
2. Tailscale: tag, ACL grant, Serve on one port, and a path allowlist that
   refuses `/api/admin/*` and states whether `/api/health` is exposed. No
   client connects until this is done; if Serve cannot express it, a reverse
   proxy in front of the worker is required.
3. `make ai_clients`: deploy client settings (`CLAUDE_MEM_WORKER_URL`,
   `CLAUDE_MEM_LOCAL_API_TOKEN_REMOTE_HOST` and, only if it is read when the
   URL is set (not verified), `CLAUDE_MEM_WORKER_HOST`, both equal to the
   server host so the token is sent, `CLAUDE_MEM_API_TIMEOUT_MS`)
   and Codex/Kimi stdio MCP entries (`mcp-server.cjs` with
   `CLAUDE_MEM_WORKER_URL`). Settings are merged into the existing file,
   which claude-mem also writes, never overwritten. The
   client also needs the server's `CLAUDE_MEM_LOCAL_API_TOKEN` (file-only, Q1)
   and the ingest token, or every protected request gets 401. Tokens are
   secrets: never in git or ai-clients-state; the owner copies them per
   machine into a mode-600 file outside the repo, and the deploy step reads
   that file and stops with a message when it is missing. The deploy writes
   the token into claude-mem's `settings.json` under `~/.claude-mem/`, which
   is outside ai-clients-state's work tree (`~/.claude`); a check must keep
   it that way. Codex and Kimi also need the claude-mem plugin files and a
   JS runtime on each client, installed by an `install_*` function, not
   only config.
4. Backup job on the server (`sqlite3 .backup` of the live WAL database; the
   index is rebuilt on restore rather than snapshotted separately, so the
   two cannot drift; keep last N, outside git) copied to a second device off
   the server, protected like the database, plus a restore test.
5. Data migration runbook from the existing database (Q4 procedure).
6. Fallback and health check: client behavior and a `make` target reporting
   server reachability.
7. Token lifecycle: rotate and revoke procedure for a lost machine, and
   whether ingest tokens can be issued per client.
8. Version pinning: same claude-mem version on server and clients, and the
   order for upgrades.
9. Data policy enforcement: redact credentials and drop `.env`/key content and
   employer-project sessions on the CLIENT, before the spool write, so raw
   secrets never cross the network; the 80% disk warning; export-then-delete.
   Gate 10 depends on this issue.
