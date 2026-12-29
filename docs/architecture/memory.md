# Memory architecture (current state)

Authoritative design: [docs/superpowers/specs/2026-11-09-memory-simplification-design.md](../superpowers/specs/2026-11-09-memory-simplification-design.md).
The partitioned/memory-space design (spaces, entitlements, edge sync, replay,
crystals, lessons, graph, slots, leases, qualification tooling) was retired.

## Model

Backplane Memory serves a single user and is one **global store**. There is no
partition, space or ownership boundary: any client holding the normal
`memory.read` / `memory.write` resource scopes sees every record. Host, agent,
integration and session are recorded as **provenance**, never as access control.

## Records

`memory_records` (owned by `apps/backplane_memory`, migrated in
`apps/backplane_system`) holds one row per memory:

- `kind`: `fact | procedure | worklog | note`
- `subjects`: list of `{type, key}` (host, repo, service, path, project)
- `property` (facts): same subjects + property means a newer fact supersedes
  the older one; "newer" is by `observed_at`, so a fact observed earlier than
  the active one (e.g. a late offline upload) is stored already superseded.
  Writers lock the normalized subject keys and property for the duration of
  the transaction, including when the slot is empty. A replacement locks
  both slots in a stable order before taking the old record's row lock.
- `status`: active, superseded (points at the replacement) or forgotten
  (reason and time kept; never physically deleted)
- provenance: host, agent, integration, session, source event ids, writer
  (`agent`, `memory_agent`, `user`, plus `host_collector` on legacy rows only)
- records written via a host agent carry `client = <host id>`, because the
  host is the authenticated principal
- full-text search column; embeddings optional

Context module: `Backplane.Memory.Records`.

## MCP tools

`Backplane.Memory.Tools` registers five managed tools under the `memory::`
prefix: `search`, `get`, `recent`, `remember`, `forget`. Recall is pulled by the
agent when it needs it; nothing is auto-injected per turn.

## Capture path

```
agent hook -> host agent POST /capture/v1/hooks/:integration/:hook
  -> durable host spool (offline-safe)
  -> channel `memory_events`
  -> gateway ingest -> bpm_events -> session projections
```

Sessions close on an explicit SessionEnd or on an idle sweep. Host agents also
forward `memory::*` calls to the gateway (`/memory/:agent_id/call/:method`).

The gateway replies to `config_report` with four numeric limits under
`capture_policy.v1`. The next report shows the values the running host applied.
Older agents keep their local limits. A missing or malformed policy restores
the local settings. Capture enablement, collector selection, paths, and
encryption always stay local.

- A batch uses the lower of the gateway and host event and byte limits.
  A queued event too large for the gateway batch target can travel alone
  if it fits the host limit and the complete wire message budget.
- Explicit local `spool_max_bytes` and `spool_max_age_days` override the gateway
  defaults. Reducing capacity can reject new events while the spool drains.
  The age threshold only raises a warning. Neither change deletes queued data.
- For Hermes, refresh the Host Agent's Memory installations to see missing
  files. [Hermes repair](../../integrations/memory/hermes/README.md) requires
  a recognized installation. Check for a new session event after restarting
  Hermes to confirm the plugin is active.

## Admin

Overview at `/memory` counts active searchable records and compatible vectors
separately from historical snapshots. The 24-hour activity counters use event
receipt time. Model requests and failures come from retained internal LLM logs
for the selected operation and model. A completed scheduler job can have made
zero requests. Missing logs cannot establish provider health.

Events and Sessions filter and page through stored history on the server.
Events lists metadata without loading the captured payload. Sessions shows
sequence gaps, processing state and any recorded error. In Config, **Check
tool calling** sends a fixed synthetic request over the selected processing
API and checks the returned tool arguments. It reads no session data and
executes no model-supplied action. Opening these pages does not run inference.

## Offline host memory

Each host agent keeps a local store (host schema V9, `Memory.Local`) so
`memory::*` calls keep working while the gateway is unreachable. Local tables:
`local_records`, `memory_outbox`, `memory_sync_state`.

- **Writes**: `remember` / `forget` go to the gateway first and are cached
  locally on success. Only when the call fails with a transport error (gateway
  unavailable or timeout) is the write queued in the durable on-disk outbox; its
  result is marked `"sync": "pending"`. A caller-supplied or generated
  `request_key` (`"host-agent:" <> UUIDv7`, created before the first attempt and
  reused on each retry) makes retries idempotent, so a resend after a timeout
  returns the same gateway record (no duplicates).
  While earlier writes are still pending in the outbox, new `remember` /
  `forget` calls are queued behind them (and a sync is triggered) even when the
  gateway is reachable, so uploads stay in order; reads still go to the gateway.
  Queued `remember` entries keep their original `observed_at`, which the
  gateway honours. Queued writes are validated like the gateway tools first.
- **Outbox flush** (`Memory.OutboxSync`): entries flush in order on each sync tick while the host channel is connected (and immediately on reconnect).
  A `forget` of a record not yet synced waits for its `remember` and then uses
  the resolved `remote_id`. Transport errors keep the entry pending; other
  gateway errors (e.g. validation) mark it `failed` with `last_error`, without
  blocking later entries. The outbox survives host restarts.
- **Pull** begins after the outbox drains. The host calls `memory_pull` with
  the cursor from `memory_sync_state` and mirrors only its own records,
  including superseded and forgotten rows. A `request_key` matches a copy
  to its local row. The host preserves provenance and pending forgets.
- **Upgrade** the gateway and host to use `memory_records.v2`. Either older
  peer can still use the timestamp cursor. The first v2 pull from a legacy
  cursor re-reads this host's records once to repair missed changes. A
  gateway downgrade that rejects a v2 cursor starts a fresh legacy pull.
- **Ordering** uses `(sync_xid, id)`. A PostgreSQL trigger stamps logical
  writes with the full transaction ID. Vector maintenance leaves it alone.
  `Records.sync_page/3` returns rows below the snapshot's oldest active XID,
  so a transaction that commits late cannot be skipped. A long-running
  transaction can delay synchronization for every host.
- **Offline reads**: `search` / `get` / `recent` read the local store and return
  `"offline": true, "source": "local"`. By default, `search` excludes inactive
  records and legacy host snapshots before applying the result limit.
  `include_inactive` allows both. Host and timestamp filters are applied
  before limiting. An entirely nonblank query with no term of at least two
  characters yields no offline hits. `recent` returns active worklogs and
  `get` returns the record in any status.
- **Health**: the host reports `outbox_pending`, `outbox_failed`,
  `local_records`, `last_sync_at`, `last_error` and `last_failed_error` (the
  newest failed upload's reason); the admin Host Agents page (host detail,
  Memory health card) shows them.

### Restoring a logical backup to another PostgreSQL cluster

Transaction IDs are cluster-local. Before resuming v2 sync after a logical
restore, stop gateway writers and host sync, then reset the imported IDs
in a maintenance transaction on the restored database.

```sql
BEGIN;
LOCK TABLE memory_records IN SHARE ROW EXCLUSIVE MODE;
UPDATE memory_records SET sync_xid = 0;
COMMIT;
```

Clear only the `pull_cursor` row in each stopped host's `memory_sync_state`.
Preserve `local_records` and `memory_outbox`. Restart the gateway and hosts,
let the outbox drain, then check the mirror and the last sync error. An
impossible future XID can surface as `sync_history_requires_rebase`. A restore
with overlapping transaction IDs can escape that check, so perform the reset
even if there is no warning. Normal upgrades need no manual reset.

## Distillation

A background memory agent turns captured sessions into records.

- **Trigger**: a session closing as `completed` or `abandoned` schedules a row
  in `memory_distillations` (one per session), due after
  `memory.distill_delay_seconds`. A sequence gap extends that delay to at
  least `memory.event_gap_grace_seconds`. A late event changes the input
  revision even if the largest sequence stays unchanged. Reopened sessions
  wait for closure. A new close during a run requests a follow-up pass.
  Repeated idle closures use the input revision in the abandonment key.
- **Scheduler and worker**: a scheduler claims due rows (at most
  `memory.distill_max_concurrency` running) and runs each through the memory
  agent over the in-process proxy using `memory.llm_model`. The worker refreshes
  the claim every minute during a long chunk. A reclaimed attempt invalidates
  the old worker. Mutating tools check the attempt and session status in
  short transactions. Embedding is queued after the outer write commits.
- **Progress** is tracked by event ID in `memory_distillation_receipts`.
  Completing a chunk saves its receipts, high-water mark and write count
  together. The next pass still sees late events below that mark. On upgrade,
  the migration preserves previous progress and excludes empty lifecycle
  placeholders from receipts. It cannot distinguish a previously skipped
  useful event already below the old watermark from one the model saw.
- **Processing API** selects native Responses (`responses`, the default) or
  Messages (`messages`) through `memory.llm_api`. Choose a model that supports
  the selected protocol and tool calls. Switching APIs keeps the saved model
  and marks it unavailable if the new route cannot serve it.
- **Timeouts** apply separately to each streamed model request. The first text,
  reasoning or tool output must arrive within 600 seconds. HTTP headers and SSE
  keepalives do not count. After that, only the one-hour limit measured from
  request start applies. A new tool round starts a new request. Host-backed
  routes require a Host Agent that accepts the one-hour request budget.
- **Modes**: `distill` for a fresh session; `review` when the agent already
  wrote records for it, so it reconciles instead of duplicating.
- **Chunking**: long sessions are split into event chunks, one agent run each;
  `source_event_ids` come only from the chunk being processed. Candidates are
  idempotent through a content-derived `request_key`.
- **Agent tools**: act only on the memory domain (no git, shell or workspace).
  Merge rules: facts supersede by subject and property, procedures merge via
  `Records.replace/2`, worklogs are append-only.
- **Failures are never silent**: a failed or blocked run stores `last_error`
  and logs a warning. A missing `memory.llm_model` marks due rows `blocked`
  (`memory.llm_model not configured`). Setting it unblocks them. The admin
  Overview shows failed and blocked counts. In Sessions, the error icon opens
  a dialog with the stored error. Retry resumes with unprocessed events.
  Filter for **None** to find sessions with no job. **Distill session** queues
  a closed historical session immediately. Review its provenance and the
  processing route before sending historical input to a provider. The migration
  starts no historical jobs.
- **Settings** include `memory.llm_api`, `memory.llm_model`, `memory.distill_delay_seconds`,
  `memory.distill_max_concurrency` (Config page).

## Recall

`memory::search` combines Postgres full-text search with vector similarity when
`memory.embed_model` is configured; records are embedded in the background and
the two rankings are fused with Reciprocal Rank Fusion. If no embedding model
is configured, the proxy errors, or vectors are missing, search falls back to
full-text results only.

Configure the provider's OpenAI API and an enabled Embeddings service at
`/llama/embedding`. Memory uses the same connection and model policy as the
router. A linked legacy prefix follows that service, including its allowlist.
Independent legacy connections still use their own enabled models. For a
passthrough service, you can enter a qualified model ID explicitly.

For example, if `ms04` advertises `embeddinggemma-2`, allow that model on its
Embeddings service and select `ms04/embeddinggemma-2` in **Memory → Config**.
The model and vector length are deployment choices. Backplane checks the native
size with a short sample. Leave **Output dimensions** blank to omit the
`dimensions` parameter on every request. To choose a size, enter 1–16,000 and
select **Verify and save**. Backplane saves the override on that model only
when the provider returns exactly the requested number of values. Switching
models restores each model's own preference.

Native services store verified sizes in `embedding_service_models`, keyed by
service, provider and raw model ID. Aliases of one service share sizes.
Recreating a service changes the vector identity even if its model name and
output size stay the same. Search requires matching identity and length.
The embedding worker replaces unknown vectors
and other incompatible vectors in batches of up to 50 active records. It
excludes legacy host snapshots at selection and writeback. It runs on new writes and every five minutes. Full-text recall remains available
during backfill. Rolling back to the fixed-size schema requires every stored
vector to have 2560 values.

Search and indexing share a supervised circuit breaker on each gateway node.
Five consecutive failures pause calls for 30 seconds. Recovery allows one
probe at a time and needs two successes. A different model identity or
dimension override starts with a fresh circuit.

## Host collectors

[Private Shell History](shell-history.md) has its own opt-in terminal hooks,
device grants, retention and offline mirror. Host snapshots and shell commands
cannot create Records or trigger model jobs through collection.

Host inventory is opt-in. The host agent requires both `capture.enabled` and
`capture.collectors.enabled` to schedule scans. The collector flag defaults to
false, including when upgrading an existing config with no explicit value.
Explicit opt-ins still work. Session capture and diagnostics keep their own
settings.

An opted-in agent reports changes to Git checkouts, Docker containers, systemd
services, launchd jobs and host information as `host.snapshot.collected` events
with `integration` and `client_id` set to `host_collector` and no session. The
payload contains `collector`, `unit`, `complete`, `items`, `host_label` and, for
Git, `unscanned`. The unit is the Git scan root or `local`. Partial scans and
oversize batches set `complete` to false. The agent keeps per-host fingerprints
in `collector_state.json` next to the capture spool.

Both gateway append paths keep the usual validation, deduplication, event
notifications and upload acknowledgements. Snapshots stay in the event store.
They never create, replace or forget records and do not enqueue embedding or
distillation. `HostSnapshotWorker` remains available to acknowledge queued jobs
and retries from older gateways without applying their payloads.

### Existing collector records

Upgrading leaves old rows, vectors and snapshot state intact. Default lists,
the admin grid and both search legs exclude the legacy writer before counting
or limiting candidates. Legacy facts do not compete with durable facts during
same-slot supersession. Explicit writer or status filters and `include_inactive`
support review. Record lookup, history and the per-host pull retain these rows.

Upgrade all gateways and let old workers finish before reviewing any backlog.
Upgrade agents to filter their local cache immediately. Older offline agents can
still show cached snapshots until upgraded or until they pull a retirement.
There is no automatic cleanup. The following maintenance functions live in
`Backplane.Memory.HostSnapshots` and are only for intentional operator use.

1. `inventory(host_id)` counts records by provenance, property, kind and status.
   `preview(host_id)` returns up to 100 active entries without their contents.
   Pass the last id as the second argument for the next page. Inspect
   `:unverified` and `:conflict` entries manually, including links to previous
   records. No displaced user or agent fact is automatically reactivated.
2. After separate approval, pass only the selected preview rows to
   `retire(rows)`. It locks and rechecks the version, source event, reconstructed
   fact and conflicts. Only unchanged eligible facts are marked forgotten.
   Keep the receipt from `{:ok, receipt}` with the batch id and row versions.
3. `restore(receipt)` checks the batch marker and versions again. Rows changed
   since retirement, explicitly forgotten or now in conflict are skipped.
   Both operations advance `updated_at` for normal cursor-based sync. Restored
   legacy rows remain outside default recall. Check each host's last sync
   before considering its mirror up to date.

## Plugins

Packages live under `integrations/memory/` and ship inside the host-agent
release (`priv/integrations/memory`). All five clients reach memory through the
local host agent (`127.0.0.1:4222`): MCP at `/memory/:agent_id/mcp`, direct tool
calls at `/memory/:agent_id/call/:method`, capture at
`/capture/v1/hooks/:integration/:hook`. Agent ids: `claude-code`, `codex`,
`cursor`, `hermes`, `openclaw`.

**Hook client.** `shared/bin/backplane-memory-hook <integration> <hook>` is a
POSIX shell script that streams hook stdin to the capture endpoint with
`curl --max-time 2`, discards all output and always exits 0, so a down or slow
host agent never affects the agent. The base URL comes from
`$BACKPLANE_HOST_AGENT_URL`, else the URL baked in at install, else the
default. For Cursor `beforeSubmitPrompt` it prints `{"continue":true}`. Cursor
events are normalized host-side (`conversation_id`, `workspace_roots`,
camelCase event names).

**Sigma and Synapsis lifecycle contract.** The host accepts
`POST /capture/v1/hooks/sigma/<hook>` and `POST /capture/v1/hooks/synapsis/<hook>` for `session-start`,
`user-prompt-submit`, `post-tool-use`, and `session-end`.
`Backplane.HostAgent.Memory.Hooks.inventory(integration)` advertises four hooks
for Synapsis and nine for Sigma. Each request supplies `schema_version: "1.0"`, a stable `event_id` UUID,
a durable `session_id`, an absolute trusted project root in `cwd`, a UTC
ISO 8601 `timestamp`, a `payload` object, and optional configured `agent_id`.
The host stamps its configured host identity and keeps the source fields as
provenance. Synapsis requires a UUID session ID. Sigma sends the exact journal
header ID used by `memory::remember`, typically 32 lowercase hex characters.
The host preserves this opaque nonblank string (up to 512 UTF-8 bytes) and sets
both integration and client to `sigma`. The agent defaults to `sigma` unless
specified by the host or caller. Use a run-qualified Sigma tool call ID.

The limits in UTF-8 bytes are 512 for agent IDs and tool names and 4,096 for
`cwd`, message IDs, tool call IDs and shutdown reasons. The tool result shares
the full request size budget.

| Hook | Payload fields | Canonical event |
| --- | --- | --- |
| `session-start` | empty object | `agent.session.started` |
| `user-prompt-submit` | `message_id`, `content` | `agent.prompt.submitted` |
| `post-tool-use` | `tool_call_id`, `tool_name`, boolean `is_error`, public JSON/text `result` | `agent.tool.completed` |
| `session-end` | `reason` | `agent.session.ended` |

Sigma also accepts the following hooks. Send exactly the listed payload fields.

| Sigma hook | Payload fields | Canonical event |
| --- | --- | --- |
| `pre-compact` | `trigger` equal to `manual` or `auto` | `agent.context.pre_compact` |
| `post-compact` | `trigger` equal to `manual` or `auto` | `agent.context.post_compact` |
| `subagent-start` | `child_session_id`, `parent_session_id` | `agent.subagent.started` |
| `subagent-stop` | `child_session_id`, `parent_session_id` | `agent.subagent.stopped` |
| `stop` | `turn_id` (up to 4,096 UTF-8 bytes) | `agent.turn.stopped` |

For both subagent hooks, use the child's journal header as the request
`session_id`. Send its stable Sigma runtime identity as `child_session_id` and
the parent journal header as `parent_session_id` (each up to 512 UTF-8 bytes).
The host preserves both in the source and copies the parent to the canonical
event. The parent must differ from both child identifiers. A `stop` marks a turn
boundary only. It leaves the session active and requests no model continuation.
Use a fresh event UUID for each of these five hook occurrences, even when
compaction triggers or turn IDs repeat during follow-ups or after a reopen.

Prompt content is limited to 262,144 UTF-8 bytes. The complete JSON request is
limited to 480,000 bytes. Supply public content only. Start and end hooks use the
event UUID as their logical identity, so a reopened Worker can use the same
durable session ID with fresh event UUIDs. Prompts use their accepted message ID,
and tool completions use their tool call ID. Preserve the event UUID and complete
request when retrying a logical event. The durable spool assigns ordered session
sequences and retains delivery receipts for up to 30 days, bounded to 100,000
receipts. Repeated captures within that receipt window return `duplicate`,
including after upload and host restart. Exact retries of start and end events
recorded with the old Synapsis session-based identity also return `duplicate` while their
pending rows or delivery receipts exist. Reuse of an identity with changed
content returns an identity collision. `timestamp` becomes `occurred_at`, and
the spool's `enqueued_at` records local receipt time.

For both clients, the gateway reads lifecycle 1.0 data from
`payload.source.payload` when building observations. Prompts retain their text.
Tools retain their name, error flag and public result. Strings stay verbatim
and other JSON values use canonical JSON. The projector uses the server-filtered
envelope if the event store truncated its working payload. This keeps the
original event fingerprint stable for redelivery. The chunker retains source
event IDs and sequence order and limits each content field to 4,000 UTF-8 bytes.

`observations-v2` and `session-v2` update the observations and session tool/error
counts together. A scheduled distillation or **Retry** in **Memory → Sessions**
rebuilds a v1 Sigma or Synapsis projection before reading chunks. Completed
sessions remain idle until retried or reopened. Existing distillation progress
is preserved. To refresh only the projections for a captured session, run
`Backplane.Memory.Projections.Rebuild.session(host_id, session_id)` in the
gateway. Never repost the journal to recover an old projection.

Each client owns asynchronous delivery with a timeout of at most two seconds.
Capture failure must leave session execution independent, and ambiguous outcomes
must avoid retries. `session-end` describes normal session shutdown. Abrupt
process or host loss has no guaranteed end event. A released host adapter permits
client integration. Verification of a real Sigma or Synapsis session producing canonical
Backplane captures belongs to the downstream integration acceptance.

**Instruction source.** `shared/INSTRUCTIONS.md` is the single resident
instruction (after finishing work, call `memory::remember` if something is worth
keeping; no blocking Stop hook). It is shipped in each package's skill, served
as `instructions` in MCP `initialize`, and a test fails on drift.

**Install** (via `host_agent::install_plugin` with `plugin: "memory"`; the
installer copies files only and never runs other CLIs, results carry
`next_steps`). `<data>` is `~/.local/share/backplane`; every install also copies
the hook client to `<data>/bin/backplane-memory-hook`.

| Runtime | Installed to | Next steps |
| --- | --- | --- |
| `claude_code` | marketplace `<data>/plugins/claude` | `claude plugin marketplace add <data>/plugins/claude`, then `claude plugin install backplane-memory@backplane-local` |
| `codex` | marketplace `<data>/plugins/codex` | `codex plugin marketplace add <data>/plugins/codex`, then `codex plugin add backplane-memory@backplane-local`; then start Codex interactively once and trust the plugin hooks when prompted (Codex does not run plugin hooks until trusted) |
| `cursor` | merged into `~/.cursor/hooks.json` and `~/.cursor/mcp.json` (one-time `*.backplane-backup`; `remove` restores the user's own entries) | restart Cursor |
| `hermes` | `~/.hermes/plugins/backplane-memory` | enable `memory: provider: backplane-memory` (or `hermes memory setup backplane-memory`), restart Hermes |
| `openclaw` | `~/.openclaw/extensions/backplane-memory` | set `plugins.slots.memory`, the entry's `enabled` and `hooks.allowConversationAccess` in `~/.openclaw/openclaw.json`, restart OpenClaw |

`remove` results carry the client-side uninstall commands instead (for example
`claude plugin uninstall backplane-memory@backplane-local`); run them before or
right after removing so no client keeps calling a deleted hook client.

**Hermes and OpenClaw** keep native plugins that recall and write through the
global tools. They surface memory only in a live, owner-private session and fail
closed otherwise (OpenClaw requires an unsandboxed `owner-private` audience;
see each README). A down or older host agent, or `gateway_unavailable`, degrades
to no recall context without raising into the agent; writes are queued by the
host.

CI: `.github/workflows/memory-plugins.yml` runs the package, installer and hook
tests and verifies the packaged release (`shared/bin/backplane-memory-hook`
executable, `INSTRUCTIONS.md`, `claude_code`, `codex`, `cursor`).

Sigma and Synapsis plugins are tracked as `internal request` issues in their
own repositories: gsmlg-opt/sigma#3 and gsmlg-opt/Synapsis#25.

## Historical documents

Files under `docs/memory/` describe the retired design and carry a
"Superseded" header; they are kept for history only.
