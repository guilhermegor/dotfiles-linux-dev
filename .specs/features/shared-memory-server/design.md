# Shared memory server for all machines and harnesses

Issue: dotfiles-linux-dev#1308 (research; no implementation here).
Status: DRAFT 1 - findings so far, recommendation provisional. Sections marked
TODO are still being researched.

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

Yes, for the legacy SQLite worker, by design since the remote-worker-capture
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
- `CLAUDE_MEM_ALLOWED_ORIGINS` must list the DNS host or the worker answers
  403; measured: a spoofed `Host` header got 403.
- Remote limits: the MCP server refuses transcript-archive tools against a
  non-loopback worker and drops transcripts from `/api/search`
  (`src/servers/mcp-server.ts` lines ~198-222). The worker's observer runs on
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
across the network. What works instead: run claude-mem's stdio
`mcp-server.cjs` on each client with `CLAUDE_MEM_WORKER_URL` set (the stdio
server talks to the remote worker through `workerHttpRequest`; measured below).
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
  ingest token, worker bound to loopback behind Serve, `/api/admin/*` blocked
  at the proxy (see pitfall above). TODO: confirm whether `tailscale serve`
  path mounts can express an allowlist that omits `/api/admin/*`.

## Q4. Migrating existing data

TODO. Known so far: the worker owns `claude-mem.db`; `npx claude-mem
backup`/`restore` snapshot and replace the DB through the worker
(`src/npx-cli/commands/backup.ts`, `restore.ts`; restore refuses to run when
`CLAUDE_MEM_WORKER_URL` is set, so run it on the server). Copy-the-file
migration (a `sqlite3 .backup` copy into the server data dir while the worker
is stopped) is the simplest path; to be tested on a scratch copy, not the live
file. Server-beta has no SQLite importer (parity map: `/api/import`
unsupported).

## Q5. Degradation when the server is unreachable

Measured with the stdio MCP server against a scratch worker, tool `search`:

| Target | Result | Time |
|---|---|---|
| closed loopback port | clean error "worker could not complete this request" | 1.0 s |
| unresolvable DNS name | same clean error | 0.03 s |
| non-routable address (packets dropped, like a down peer) | same clean error | 30.0 s (default `CLAUDE_MEM_API_TIMEOUT_MS`) |
| non-routable, `CLAUDE_MEM_API_TIMEOUT_MS=3000` in client settings | same clean error | 3.0 s |

So there is no hang, but a dropped-packet failure costs 30 s per tool call by
default; the client setting must be lowered (proposal: 3000). Hooks: docs say
they always exit 0 and keep an outbox (hook health check 3 s,
`src/shared/hook-constants.ts`); a hook timing run on the blackhole case is
pending (script written, not yet run). Codex and Kimi per-server timeouts above
bound their side independently.

## Options

A. Keep only the text layer (baseline).
B. One legacy claude-mem worker on the server PC, reached via `CLAUDE_MEM_WORKER_URL`
   over Tailscale Serve; stdio MCP on each client for all harnesses.
C. claude-mem Server beta (Postgres + Valkey).
D. A different MCP memory server (table in Q2).

Provisional recommendation: B, with A as the automatic fallback; adopt only
after the server PC measurements below. C and D rejected for now (reasons
above). Final choice belongs to the owner.

## Not verified / needs the server PC (first implementation step)

- Success-path search through `https` + token to a non-loopback host (only
  loopback HTTP was reachable here, and loopback never receives the token).
- Real tailnet latency, Serve certificate flow, ACL grant text.
- Hook outbox behavior with a dropped-packet peer, and hook wall time.
- Observer provider credentials and cost on the server.
- Backup retention (`sqlite3 .backup`, keep last N) schedule; claude-mem also
  ships its own `backup` snapshots under `~/.claude-mem/backups/auto`.
- Behavior with two machines capturing concurrently into one worker.

## Proposed follow-up issues (NOT filed; owner picks the option first)

1. Provision the Ubuntu Server: claude-mem worker as a systemd unit, bound to
   loopback, tokens in a root-owned file.
2. Tailscale: tag, ACL grant, Serve on one port, `/api/admin/*` blocked.
3. `make ai_clients`: deploy client settings (`CLAUDE_MEM_WORKER_URL`, remote
   host opt-in, `CLAUDE_MEM_API_TIMEOUT_MS`) and Codex/Kimi MCP entries.
4. Backup job on the server (`sqlite3 .backup`, keep last N, outside git).
5. Data migration runbook from the existing database.
6. Fallback and health check: client behavior and a `make` target reporting
   server reachability.
