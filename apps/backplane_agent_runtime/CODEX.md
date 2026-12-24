# Codex Tool Profiles

`Backplane.AgentRuntime.Codex.profile/4` is the runtime-owned boundary for
explicit Codex profiles. It binds trusted host resources into descriptors,
requires exact run grants and descriptor revisions, and returns one
`ToolCatalog` registry/tools/authority bundle for `Conversation`.
`definitions/0` retains the local provider definitions for compatibility.

Every model-callable profile below dispatches through
`Conversation -> Execution.commit/dispatch`. `Codex.Backend` receives the
descriptor-owned `backend_context` only after the intent commit. Model arguments
cannot select adapters, credentials, workspaces, environments, or grants.

## Profiles

- `:pinned_local` exposes configured `exec_command`, `write_stdin`,
  `apply_patch`, `update_plan`, `view_image`, `clock::curr_time`, and
  `clock::sleep`. `apply_patch` is a custom/freeform tool using the pinned Lark
  grammar; raw input follows the same admission and commit path as JSON input.
- `:interactive` exposes configured synchronous/asynchronous user interaction,
  permission request, environment readiness, `new_context`, and
  `get_context_remaining` tools. Host callbacks authenticate replies, apply
  grants, and supply authoritative readiness/token state.
  Environment callbacks may report `status: :failed | :unavailable | :closed`
  (or the corresponding strings), with the exact `environment_id`. Failed
  startup uses `error: %{class: class, message: reason}`; Control returns an
  ordinary `%{is_error: true, error: json_safe_error}` value, including in Code
  Mode, so the model can continue with other tools. The UTF-8 reason is bounded
  to 256 bytes. Timeout and cancellation remain distinct errors. Explicit IDs
  must match the requested ID exactly; legacy maps without an ID remain valid.
- `:collaboration_v1` and `:collaboration_v2` expose their distinct pinned names.
  `Codex.MultiAgent` owns wait/list state and starts child `Conversation`
  processes under a `DynamicSupervisor`; child options and authority come only
  from the host. Host snapshots/subscriptions retain closed identities separately
  from model-facing lists. V2 executing capacity and runtime residency are bounded
  independently of retained history; V2 interruption targets one task, while V1
  close and session shutdown retain recursive cleanup. V2 messages and terminal
  child results enter the recipient mailbox without starting an idle turn;
  `wait_agent` distinguishes mailbox activity, new steer and timeout.
  See `EMBEDDING.md` for the
  preparation, observer revision, admission and restart boundaries.

- `:extensions` exposes 27 concrete goal, memory, skill, history, note, and
  message-board tools. The bundled scoped reference state is ephemeral. A host
  adapter is required before claiming durability or restart recovery. Supplying
  `goal: goal_owner` to `Codex.ExtensionRuntime` routes only the three Goal tools
  to the persistent thread owner; other extension families retain their selected
  adapters. Encrypted Codex History/Notes use the explicit host-selected transport
  described below.
- `:dynamic` conditionally exposes MCP resource operations, `tool_search`, and
  plugin request tools. Search publishes admitted tools for the next provider
  turn; another call in the discovery batch remains fenced to the old catalog.
- `:code_mode`, `:code_mode_only`, and `:mixed` expose the pinned freeform
  `exec` and function `wait` contracts only when the host can verify runner
  process identity and bounded cleanup. A built runner alone is insufficient;
  Linux requires `/proc` and `kill`, while macOS requires the packaged native
  identity helper and `kill`. Unsupported hosts are rejected before a cell or
  nested tool can start. The QuickBEAM worker uses the public strict sandbox.
  Nested calls re-enter the admitted Conversation dispatcher with the existing
  run, authority, revision,
  budget, resource owner, catalog callbacks, and audit path.
- `:service_compat` exposes only configured service adapters. It includes the
  pinned `web::run` and `image_gen::imagegen` contracts plus explicit Backplane
  compatibility tools `web::fetch`, `web::search`, and `web::x_search`.
- `:configured` combines explicitly selected `:local`, `:interactive`,
  `:collaboration_v1` or `:collaboration_v2`, `:extensions`, `:dynamic`,
  `:code_mode`, and `:services` families. Missing families and duplicate
  canonical names fail before admission.

### Readable Web fetch

The default `web::fetch` remains revision 1: bounded raw HTTP, with redirects and
chunked transfer rejected. Hosts may explicitly select
`web_fetch_adapter: MyReadableFetch` alongside `web_allowed_hosts` when building
`Services.contracts/1` or `Codex.profile(:service_compat, context, authority)`.
This selects revision 2 before admission; grant `"web::fetch" => 2` in
`authority.tool_revisions`. `Services.definitions(context)` and
`Services.admitted_definitions(context, authority)` expose the same versioned
definition; their existing no-context forms retain revision 1.

Implement the `Codex.Web.ReadableFetch` behaviour's `fetch(arguments, opts)`.
The complete validated input contains `url`, optional `instructions`, optional
`extract_mode` (`markdown` or `text`) and optional positive `max_chars`. The
runtime does not insert defaults or mutate controls. Return `{:ok, result}` with
string-keyed JSON fields `url` (exact requested URL), `final_url`, `text`, and
`content_type`; add portable title/extractor/type/length/timing/cache metadata as
needed. Exact UTF-8 text, including JSON number spelling, and all metadata survive
unchanged through the native result, history and Store. `web_result_limit`
(default 1 MiB of `:erlang.external_size/1`) bounds the whole result, with no
silent truncation. Standalone hosts can use `Web.fetch_readable/3`.

The selected host adapter owns acquisition, per-hop destination authorization,
TLS, redirects, chunked decoding, content-type extraction and caching. The
runtime checks the initial and final URLs against `web_allowed_hosts`, without
pretending transformed text is raw transport bytes. This does not relax any
default raw-transport check or implement Readability in Backplane.

Options carry `allowed_hosts`, `result_limit`, and `timeout`, clamped to
`web_timeout` (default 5 seconds) and the live ToolEffects allowance. Native calls
also carry reserved `runtime_context` with actual invocation/catalog identity,
resource/effect ownership and `effect_deadline` accessor. No model input can
override those values. Hosts must apply the remaining deadline throughout their
pipeline and clean up external resources; stopping the bounded adapter task does
not prove external cleanup. Standalone calls invent no runtime identity. Never
serialize process-local context into a result.

Private host pipeline configuration can be passed in the `web_fetch_options`
keyword list (for example an extraction/cache client). Canonical allowlist,
timeout, result limit, transport and reserved runtime context always override
these private options. No invocation argument can supply private options.

### Plugin installation outcomes and Web answers

`request_install(arguments, operation)` remains a host installation boundary.
An ordinary `{:ok, map_or_list}` records a requested receipt. A host that has
installed and verified its artifact can return `{:ok, {:completed, fields}}`,
where atom-keyed `fields` contain exactly `completed: true`, the actual boolean
`user_confirmed`, and nonempty UTF-8 `tool_type`, `action_type`, `tool_id` matching
the request. `tool_name` is the only optional field. Runtime supplies the same
receipt as `operation.plugin_request_id`, completes it once, and exposes these
fields at the top level with `request_id` and `status: :completed`. Malformed
completion evidence is `:unknown_outcome`; it cannot assert that installation
did not happen. Completion grants no tools. Settled journal restoration retains
the receipt without calling the installer again; an unacknowledged crash does
not authorize installation replay.

The host owns filesystem installation. PluginProtocol provides download, archive
and manifest validation primitives, rather than an installation scheduler. The
acceptance fixture downloads a real archive, writes and verifies its files and
modes, then loads the installed manifest before attesting to completion.

`Web.search/3` and `Web.x_search/3` accept existing `results` maps and explicit
`kind: :answer` / `"kind" => "answer"` maps. Answers require nonempty UTF-8
`content`; optional `provider`/`query` are UTF-8 strings, and optional ordered
`citations` contain nonempty URL strings or maps with `url` and optional `title`.
Recognized fields accept either key style, without duplicate atom/string aliases.
Original content, citations, order and additional metadata are retained. Valid
legacy `results` lists take precedence over answer tags. Empty answer content is
accepted only with an explicit answer tag, nonempty valid ordered citations and
an unambiguous boolean `truncated: true`; the original map and whole-result bound
are retained. Both branches retain
the complete original-map `:erlang.external_size` limit (default 1,048,576),
including metadata and citations; no rows are synthesized for an answer.

### Native async event identity

`request_user_input_async` emits `:async_user_input_requested` and
`send_message_to_user_async` emits `:async_user_message`. Both include the
actual tool's `invocation_id` and `tool_call_id`, together with existing run,
incarnation, step, attempt and turn metadata. Identical calls have distinct
invocation IDs. Code Mode events identify the nested call rather than the outer
`exec` call. Conversation derives these fields from its live tool producer;
payload-supplied IDs cannot override them.

The IDs match the canonical tool invocation records and remain JSON-safe when
projected through `Conversation.public_interaction/1`. Notifications do not add
a durable replay journal. The host persists its own cards and admits replies as
new user messages. `accepted: true` remains immediate Runtime acceptance, even
without a subscriber or before subscriber processing; it does not acknowledge
durable user receipt.

### Observing, resolving and cancelling child interactions

`Codex.MultiAgent.subscribe(manager)` atomically returns the complete child roster
and its process-local `manager_id`/revision watermark. Later
`{:codex_collaboration, event}` messages carry complete child records. Reconcile
with another snapshot after an observation gap; a restarted manager is a new
stream rather than durable replay.

Each record includes `pending_interaction: nil | %{id: id, request: request,
correlation: correlation}`. Waiting children retain `status: :running`. Requests
are normalized to JSON-safe strings and values without exposing child PIDs or
worker handles. `:interaction_requested` and `:interaction_resolved` events both
include `interaction_id`, even after the resolved record's pending field clears.

Pass the exact observed correlation to
`Codex.MultiAgent.resolve_interaction(manager, correlation, value)`. It identifies
`manager_id`, stable `agent_id`, current `run_id`, `incarnation`, and
`interaction_id`. Malformed correlation or non-JSON-safe answers fail validation;
unknown children return `:not_found`; stale, closed or duplicate answers return
`:resource_conflict`. Resolution runs asynchronously so child persistence cannot
block manager observation or other children. `:ok` acknowledges the child's
resolution checkpoint, not tool completion. An exact `:interaction_resolved`
event also proves that checkpoint; later task settlement cannot turn an already
observed commit into a rejected answer. Delivery workers are temporary children
of the manager's supervisor and stop when their manager exits.

The manager waits at most five seconds for resolution acknowledgement,
independently of the child's configured `commit_timeout` (also five seconds by
default). A longer child commit can therefore outlast the manager's wait.
Lost acknowledgement returns
`:unknown_outcome`; never retry automatically. A submitted interaction stays
reserved until later observation or cancellation reconciles it.

To cancel that exact pending interaction, call
`Codex.MultiAgent.cancel_interaction(manager, correlation, reason)` with the same
five-field correlation. `reason` must be a nonblank UTF-8 string of at most 1024
bytes; it is diagnostic text in the `:interrupted` observer event, without a
guarantee that the Store persists it. Malformed input fails validation; unknown
children return `:not_found`; stale, replaced, closed or duplicate interactions
return `:resource_conflict`. Cancellation and resolution share one atomic manager
reservation. The child also validates its run, incarnation, interaction and live
producer before accepting cancellation.

Cancellation settles asynchronously. `:ok` requires exact child acceptance, an
acknowledged terminal checkpoint, a cleared pending interaction and reconciled
cleanup/effects. A dispatched backend can remain `:unknown_outcome` and retain
execution capacity. Lost workers, lost Store acknowledgements and timeouts return
`:unknown_outcome`; reconcile observer records and the host Store before further
action. Never retry automatically or fall back to interruption by agent name:
replacement may have started another run. A generic `run_cancelled` event is not
an exact interaction cancellation receipt. This API preserves existing stop and
deadline policies, affects only the correlated child run, and does not recurse
into descendants. Model-facing interruption retains its existing target rules.

Interrupt, close, session shutdown, replacement, child exit and storage failure
invalidate pending answers. Cancellation never emits `:interaction_resolved`.
Replacement retains the stable child identity and carries canonical messages,
mailbox and the `host_feedback` history seed with their original record identities.

Provider-hosted capabilities are separate from local tools. A configured
provider adapter negotiates them and `:configured` returns them in
`profile.hosted_tools`; they are never inserted into `ToolRegistry`. The current
projection supports the pinned `web_search` declaration and normalizes observed
provider events. Local tests use an injected adapter and do not establish live
provider compatibility.

## Encrypted History and Notes

A host with verified Codex History/Notes backend support can select this transport
when starting the extension runtime. Authentication and HTTP execution belong to
the host adapter.

```elixir
{:ok, runtime} = ExtensionRuntime.start_link(
  scope: %{host_id: "host", caller_id: "sigma", run_id: run_id, project_id: project_id},
  history_notes: %{
    mode: :remote_encrypted,
    adapter: MyHistoryNotesTransport,
    context: host_http_context,
    request_context: %{session_id: session_id, current_agent_name: "writer"},
    output_policy: %{"mode" => "bytes", "limit" => 16_384},
    output_limit: 1_048_576
  }
)
```

The four encrypted input fields are `history::search_contents.query`,
`notes::search_contents.query`, `notes::append_to_file.text` and
`notes::write_file.text`. The runtime forwards their opaque string bytes unchanged.
Existing local reference and host adapters continue publishing plaintext schemas.
The catalog retains direct-model-only exposure and is fixed when the profile is
created.

Implement `Backplane.AgentRuntime.Codex.HistoryNotes` callbacks `execute/3` and
`cancel/3`. Execution receives the admitted operation, owner scope and configured
adapter context. `operation.history_notes_request` supplies the relative
`alpha/history/v2/<operation>` or `alpha/notes/v2/<operation>` path, a body containing
the original arguments plus trusted session/agent `context`, and the two Codex
headers. `x-openai-encrypted-tool-arguments` is `"true"` for the four operations
above. `x-openai-tool-output-truncation-policy` contains JSON with `mode` set to
`"bytes"` or `"tokens"` and a nonnegative `limit`. The host issues a POST through
its selected HTTP client and retains the operation identity and live effect
deadline. Backend selection, credentials and session context come from the host.

An encrypted response uses `{:ok, %{"encrypted_output" => opaque_string}}` with an
optional ordered `"images"` array. Each image has base64 `"data"`, `"mime_type"`
and optional `"detail"`. The runtime returns portable content maps, beginning with
`%{type: :encrypted_content, data: %{"encrypted_content" => opaque_string}}`, followed
by `%{type: :image, data: image}` attachments. AI Protocol constructors and the native
Responses codec accept this representation. Ordinary JSON responses without
`encrypted_output` produce a text block before their attachments. The backend owns
truncation before encryption. Local bounds reject an oversized result whole.

Both callbacks run in the existing Conversation effect lifecycle, keeping the
extension process responsive. Cancellation seals dispatch before invoking the
host's `cancel/3` with the exact registered operation, stop generation and cleanup
deadline. The adapter confirms actual local transport-worker retirement through
the existing `ToolEffects.Cancellation` assertion. The Conversation also observes
its effect worker terminate. Missing proof produces `:unknown_outcome` and retains
the registration. A cancellation receipt records the remote outcome as unknown.
Stored content and images reopen without invoking the adapter or replaying effects.

The reference contract follows the pinned Codex backend and output behavior.
Functional tests cover callback forwarding, opaque output, ordered attachments,
file-store reopen and real local worker retirement. Consumer HTTP integration and
a real-model complete-profile turn remain downstream acceptance steps.
[Codex source](https://github.com/openai/codex/tree/46fdd5ef39735f4159cdcf0ec5e85c10521494e5/codex-rs/ext/history-notes)

## Host Requirements

Profiles are capability-driven and fail closed. Command tools need the selected
workspace, command adapter, caller identity, and `Codex.ResourceRegistry`; plan
needs a host-started `Plan`; collaboration needs `Codex.MultiAgent`; extensions
need `Codex.ExtensionRuntime`; dynamic tools need `Codex.DynamicRuntime` plus the
relevant MCP/plugin adapters. Code Mode needs `Codex.ResourceRegistry`, a built
runner and a verified process-lifecycle capability. Service and hosted tools
need host-owned adapters and credentials. Selecting no profile starts none of
these resources.

Build the runner in the consuming project using
`MIX_ENV=prod mix backplane.code_mode.build --output /absolute/path/to/runner`.
The destination must not exist. The default destination is
`Mix.Project.build_path()/backplane_code_mode_runner`; `--no-compile` packages
existing compiled artifacts. Configure the absolute executable path through
`:code_mode_runner` in the trusted host context or `BACKPLANE_CODE_MODE_RUNNER`.
The executable is `bin/backplane-code-mode-runner` within that artifact. Deploy
the entire directory with its ERTS, lib and releases subdirectories. It does not
load the enclosing application's runtime config or start its supervision tree.
A standard build output is found automatically. A missing runner or invalid
explicitly configured path fails closed; there is no Deno fallback.

Existing consumers can upgrade without selecting a Codex profile; their current
`Execution`, `ExecutionController`, provider, and tool APIs remain available.
To opt in, start only the required host runtimes, call `Codex.profile/4` with the
run's exact grants/revisions, and pass the returned `registry`, `tools`, and
`authority` together to `Conversation`. Do not merge profile fields with an old
catalog or persist `backend_context`, PIDs, callbacks, credentials, or grants.

One `DynamicRuntime` can serve independent callers, runs and incarnations with
overlapping candidate names. Each exact owner has its own candidate corpus and
publication state, retained until Runtime shutdown. `tool_search` uses the
generic metadata and English BM25 algorithm pinned to Codex revision
`46fdd5ef39735f4159cdcf0ec5e85c10521494e5`: names, descriptions, recursive input
properties, namespace descriptions and custom syntax are searchable. It runs in
pure Elixir with packaged data. Specialized Codex MCP indexing and namespace
grouping are outside this compatibility scope. Queries must be nonblank UTF-8
strings; stopword-only queries return no matches. The default limit is 8 and
must fit the configured per-owner bound. Publication still takes effect at the
next model turn. See `docs/agent-runtime/codex-tools/deferred-owner-search-validation.md`.

The standalone local example is `examples/codex_local.exs`:

```sh
mix run --no-start --no-deps-check apps/backplane_agent_runtime/examples/codex_local.exs
```

On Linux it uses the existing `LocalCommand` process-group backend. On other
platforms it uses an explicitly labelled one-shot `System.cmd` example adapter
in this example. Production `LocalCommand` also supports macOS after the explicit
`mix backplane.command.build` native session-helper build; its ordinary pipe
backend verifies kernel process identity and group absence without `/proc`. Verified host adapters can opt into PTY; see
`docs/agent-runtime/codex-tools/command-host-adapters.md` for the capability and
cleanup contract. The default LocalCommand adapter still uses pipes.

## Compatibility Boundary

The exact 66-entry inventory for Codex revision
`46fdd5ef39735f4159cdcf0ec5e85c10521494e5` is packaged as
`priv/codex/source-inventory.json`. Per-family contract, execution,
availability, and parity evidence is maintained under
`docs/agent-runtime/codex-tools/`. Source presence does not establish behavior.

The old direct-call `clock` and time-waiting `wait` names remain Backplane
compatibility aliases and are not in `:pinned_local`. The pinned `wait` name is
the Code Mode continuation. Hosted search is `web_search`, standalone service
search is `web::run`, and image generation is `image_gen::imagegen`.

Compatibility remains adapted rather than unqualified full parity:

- Code Mode uses a packaged QuickBEAM runner with running-cell time slices,
  incremental output, and current-catalog dispatch on `wait`. The legacy
  `codex.tool`/generator interface remains available. The source contract and
  native-engine differential validation limits are documented in
  `docs/agent-runtime/codex-tools/code-mode-conformance.md`.
- The default command adapter and native Code Mode support Linux and macOS (macOS
  with the explicit `mix backplane.command.build` session-helper build).
  First-party PTY/pipe half-close still require Linux; other platforms require
  independently verified host adapters.
- Extension reference state is ephemeral unless a durable host adapter supplies
  and verifies recovery.
- Full pinned output schemas, all schema property descriptions, and native Codex
  event/wire differential coverage remain incomplete.
- Production MCP, web/image services, and provider-hosted tools were not tested
  against live backends.

Code Mode host limits are independent of response budgets. The adapter defaults
to 128 KiB of source, 1 MiB of lifetime output, 32 nested calls and 30 seconds of
engine execution. The QuickBEAM runner has a 64 MiB native heap ceiling. This
is not a total OS-process RSS limit. ResourceRegistry bounds
live cells (16 by default), stored keys (256 per owner/incarnation), and total
stored state (16 MiB). A host can set shorter execution limits.

`tools` and `ALL_TOOLS` derive from the admitted registry and exact grants.
Running cells buffer detached output and hold nested requests until a new `wait`
supplies the current dispatcher, authority, and catalog. Attached notifications
emit a `custom_tool_call_output` event immediately; detached notifications are
retained for the next wait. No callback from an expired invocation can grant
access. Unsettled or crashed nested callbacks remain `unknown_outcome`.
A confirmed JavaScript exception, including a call to a missing `tools.*` name,
settles as `is_error: true` with class `execution_failure`. The model can correct
the program. Worker exit, malformed protocol, budget failure, timeout, and
unconfirmed OS cleanup stay host errors. An exception that arrives while a nested
tool is still unsettled remains `unknown_outcome`. `typeof tools.<name>` stays
`"undefined"` when that name is not admitted, including after a tool leaves the
code-mode catalog. Rebuild the packaged runner when upgrading: older runners do
not identify the source of an execution failure, so their errors remain host errors.

JavaScript may issue several nested calls with `Promise.all` or `Promise.allSettled`.
The worker submits native calls in JavaScript order through the existing
Conversation admission and settlement path. Registry-declared `parallel_safe`
backends may overlap. Other backends and native catalog discovery form FIFO
barriers, waiting for preceding calls' settlement acknowledgements before they
start. Each result resolves its original Promise after its own acknowledgement.
Calls waiting in a detached cell use the next wait's dispatcher and context;
cancellation discards queued calls before they execute and joins every active
backend. Opaque standalone dispatchers execute their queue serially.

The same owned-worker scheduler overlaps consecutive top-level Provider calls
whose pinned registry descriptors explicitly declare `parallel_safe`. Unsafe or
unknown calls, `tool_search`, `exec` and `wait` remain FIFO barriers. Direct calls
retain their original tool call IDs and self-enclosing invocation identities.
Store/Goal acknowledgements serialize even when execution overlaps; canonical
tool messages retain Provider order, and the next Provider/catalog boundary
waits for the whole batch. Cold restore preserves facts without restarting it.

At the host-to-runner boundary, settled native tool errors remain ordinary resolved
values (`ok: true`), including `is_error: true` results. Native runtime Error
values inside ordinary maps/lists expose only `class`, `message`, and recursively
projected `details`; private `cause` is omitted. JavaScript can inspect the result
and call another tool without replaying the settled invocation. Native
Conversation/Store results and invocation identities retain their original form.
Other structs retain their existing JSON encoder behavior. Unsupported values or
details terminate Code Mode as `malformed_result` after confirmed cleanup; an
encoded NDJSON record over 1,048,576 UTF-8 bytes, excluding its newline, terminates
as `budget_exceeded`. Returned context is retained before encoding validation.
Transport errors still reject the nested Promise; explicit `unknown_outcome`
and unconfirmed process cleanup remain terminal uncertainty.

`Codex.Session` optionally owns commands, cells, stored state, and collaboration
identities across separate bounded runs. Hosts bind a fresh run, build its profile,
and pass the returned `session_binding` to Conversation. Natural successful
completion prepares detachment, commits the run finish, then acknowledges
retention. Cancellation/failure/session close fence admission and perform bounded
cleanup; restart creates a fresh session identity and never replays effects.
See `docs/agent-runtime/codex-tools/session-resources.md` for the host API.

A managed child can retain its own Session while sharing its root's MultiAgent
manager and unchanged native collaboration contracts. Return the child's fresh
binding from `child_options/3`; the manager adopts it before starting the child.
Successful follow-ups use that same open Session with fresh run authority.
Child failure or target-only interruption closes local resources; root/recursive
close also reaches idle retained child Sessions. Unknown adoption or close
receipts preserve ownership obligations and prevent replacement. Host-owned
Session infrastructure remains inspectable after resource close.

## Command numbers and response budgets

The initial `exec_command` wait defaults to 10 seconds and is capped at 30 seconds,
matching Codex's ordinary unified execution. A command still running when that
wait expires returns its `session_id` and continues under the same owner; use
`write_stdin` to collect subsequent output or provide input. Empty stdin polls
retain their separate five-minute bound, while nonempty writes wait at most
30 seconds. These yield bounds do not terminate or relaunch the command and are
independent of the host's command execution deadline.

Command handles and `yield_time_ms` accept integer-valued JSON numbers, including
`412.0` and `60000.0`. The local command adapter normalizes only those fields;
the admitted invocation and history retain the original arguments. Session IDs
must be positive, and fractional handles or waits are rejected rather than
truncated or silently replaced by a default. Existing wait bounds still apply.
Invalid command numbers, missing handles, and malformed EOF options are rejected
before dispatch through `ToolEffects.reject/2`, so Conversation can return an
ordinary tool error and continue. Errors after a write or poll retain normal
effect uncertainty; normalization supplies no cleanup or settlement evidence.

`exec_command.max_output_tokens` and `write_stdin.max_output_tokens` bound the
output returned by each call, independently of the host-owned
`Command.output_limit`. The response uses a four-bytes-per-token
estimate (default 10,000); it is not tokenizer accounting. Results expose
`output_budget_unit: :estimated_token_bytes`, `output_truncated`, and
`omitted_output_bytes`. A poll advances past the entire observed backend batch,
including intentionally omitted bytes; the next poll does not repeat that batch.
Truncated responses retain the beginning and end without cutting UTF-8 characters.

Command callers can explicitly select `deadline_limit: :infinity` and
`output_policy: :truncate` in `Command.new/1`. LocalCommand then keeps a bounded
head/tail buffer and discloses omitted bytes while the process continues across
polls and stdin writes. Cursors are monotonic and remain before an incomplete
UTF-8 suffix until its next frame arrives. Other callers retain the finite
deadline and `output_policy: :terminate` defaults. Rebuild the Linux native
helper with `mix backplane.pty.build` after upgrading; the explicit truncation
mode uses native output cap zero and older helpers reject it.

Results retain backend `status`, exit status when available, termination and
cleanup evidence, and `output_limit_exceeded?`. A hard-limit termination is not
a successful command merely because an exit code is missing. LocalCommand keeps
its bounded output buffer and process-group cleanup; descendants that
create a separate session remain outside that backend's cleanup guarantee.

Command output retention is bounded independently from cleanup evidence. A failed
cleanup keeps the invocation/session, owner incarnation, process-group and
workspace association until an explicit reconciler confirms release. Expiring a
completed output record therefore cannot make `session_cleanup_status/1` or
owner cleanup report `:confirmed`; unknown identities remain distinct from known
never-launched reservations and confirmed-release receipts.

Collaboration close is idempotent. Closed or interrupted records retain closure
state and any uncertain settlement evidence, recursive close skips confirmed
descendants, and stale monitor notifications are fenced by run identity. The
manager does not terminate unrelated peers when a descendant cannot establish
settlement.

## Worker framing

The packaged QuickBEAM runner owns its native runtime and bootstrap, and forwards
tool work to the host through bounded NDJSON. UTF-8 decoding
is streaming, only newline-terminated records are parsed, and a record is limited
to 1 MiB before buffering. Malformed JSON, invalid UTF-8, oversized records, and
incomplete records at EOF produce an explicit protocol error and exit the worker.
The Elixir port also assembles bounded records independently of pipe read sizes.
`codex_framing_test.exs` deterministically splits raw records and UTF-8 bytes in
the actual packaged JavaScript source; separate tests exercise the real
`CodeMode.execute` worker with large source and nested results. Those framing
tests alone are not evidence of cross-provider-turn continuation behavior.

## Patch results

`apply_patch` parses operations and ordered line hunks before modifying files.
Anchors, EOF constraints, whitespace/punctuation matching, additions and
rename-with-edit follow the pinned parser/application semantics while preserving
workspace and symlink checks. Move destinations may create parent directories.
The legacy direct-call move form remains a Backplane compatibility extension.

Patches are not whole-patch atomic. Successful operations appear in `files`;
on a later failure they remain in `Error.details.files`. A failed write can
leave uncertain content and reports `:unknown_outcome` with `uncertain_files`.
Callers must inspect this evidence rather than treating an error as proof that
nothing changed. Malformed bodies are rejected before executing any operation.


## Execution lifecycle behavioral references

The tool inventory remains pinned to `46fdd5ef39735f4159cdcf0ec5e85c10521494e5`.
Issue #65 additionally audits Codex `a9b0815167c27ab13719dd12d13b63e02b70d221`:

- [Ordinary task registration](https://github.com/openai/codex/blob/a9b0815167c27ab13719dd12d13b63e02b70d221/codex-rs/core/src/tasks/mod.rs#L312-L424)
  and [regular turns](https://github.com/openai/codex/blob/a9b0815167c27ab13719dd12d13b63e02b70d221/codex-rs/core/src/tasks/regular.rs#L104-L124)
  use cancellation-driven lifetime. Backplane exposes this through explicit
  `run_timeout: :infinity`, preserving finite defaults for existing consumers.
- [Stream observation](https://github.com/openai/codex/blob/a9b0815167c27ab13719dd12d13b63e02b70d221/codex-rs/codex-api/src/sse/responses.rs#L535-L540)
  bounds each `stream.next()` wait. Backplane's optional `provider_idle_timeout`
  observes validated normalized events; raw transport SSE remains host-owned.
- [Approval callbacks](https://github.com/openai/codex/blob/a9b0815167c27ab13719dd12d13b63e02b70d221/codex-rs/core/src/session/mod.rs#L2930-L3001)
  await bound decisions. Infinite Backplane runs use explicit infinite approval
  expiry with the existing identity checks.
- [Unified exec](https://github.com/openai/codex/blob/a9b0815167c27ab13719dd12d13b63e02b70d221/codex-rs/core/src/unified_exec/process_manager.rs#L632-L657)
  distinguishes observation yield from completion-only command timeout;
  [child waits](https://github.com/openai/codex/blob/a9b0815167c27ab13719dd12d13b63e02b70d221/codex-rs/core/src/tools/handlers/multi_agents_v2/wait.rs#L202-L219)
  expire observation without interrupting the child.

## Explicit Provider reconnect policy

`Conversation` keeps terminal-on-failure behavior unless the host enables
`provider_retry: %{stream_max_retries: 5, unbounded_connection_retries: true}`.
The sampling policy follows Codex `af71942309704997f4bdc86c020717646423c080`
(`core/src/responses_retry.rs`): ordinary interrupted generations have five
replacement attempts; classified connection failures use independent
5/10/20/40/60-second capped backoff without consuming those five attempts.
Successful completion resets both counters. Existing work quotas, finite run
deadlines and cancellation still apply. Internal compaction is host-owned and
must use a bounded policy.

The adapter explicitly classifies a normalized failure:

```elixir
%{
  type: :response_failed,
  error: error,
  retry: %{class: :stream, retry_after_ms: nil},
  message: partial_assistant_message,
  usage: observed_usage_or_nil,
  response_id: response_id_or_nil
}
```

`class` accepts `:stream` or `:connection`; absent classification is terminal.
Retry advice must be a nonnegative integer no greater than one day and cannot
shorten the backoff. Runtime never infers retryability from exception messages.
Invalid requests, quota errors, incomplete terminal responses, accounting
failures and cancellation remain terminal unless the adapter incorrectly labels
them. Transport POST retries and same-response cursor recovery belong to the
adapter; hosts must avoid stacking a replacement loop on same-ID recovery.
Automatic replacement does not claim remote idempotency or zero extra billing.

Every failed attempt settles through `provider_completed` with `final?: false`
after its actual worker retires. The Store records original failure metadata,
partial message and observed usage in `conversation.provider_failures`.
Replacement input retains valid text/thinking and stable message IDs while
excluding failed tool calls and hosted event metadata. No failed-response local
tool runs, and already settled tool history is preserved.

After the Store acknowledgement, optional
`hooks.prepare_provider_retry(snapshot, context)` must return `:ok` after any
host Writer acknowledgement. Its snapshot contains `failed_attempt`, `turn_id`,
`error`, `message`, `usage` (the list of observed snapshots), `response_id`, and
`retry`; effect callbacks are absent from its context. Rejection, timeout,
unconfirmed retirement, or accounting failure stops replacement. The hook
defaults to `:ok` for hosts without a separate Writer.

Only then does `provider_retry_scheduled` report the failed identity, class,
retry count and delay. Intermediate failures do not emit terminal
`response_failed`/`turn_failed` events. A cancellable timer carrying the turn and
failed-attempt identity dispatches an ordinary fresh `provider_started`; stale
timers do nothing. Timers and counters are live-only, and restored nonterminal
runs remain `recovery_required` without Provider calls or tool replay.

## Goal behavioral references and adaptations

The existing tool inventory at `46fdd5ef39735f4159cdcf0ec5e85c10521494e5`
already includes Goal extension contracts. The persistent owner ports their
source behavior, with the additional `a9b0815167c27ab13719dd12d13b63e02b70d221`
lifecycle audit retained explicitly:

- [Tool instructions](https://github.com/openai/codex/blob/46fdd5ef39735f4159cdcf0ec5e85c10521494e5/codex-rs/ext/goal/src/spec.rs)
  require explicit creation and constrain model updates to complete, pause or
  block. Host resume, budget changes and clear remain separate operations.
- [Goal accounting](https://github.com/openai/codex/blob/46fdd5ef39735f4159cdcf0ec5e85c10521494e5/codex-rs/ext/goal/src/accounting.rs)
  excludes cached input and avoids adding reasoning output twice, establishes
  current-usage baselines for newly created goals, excludes Plan token charges,
  tracks descendants and stops after three qualifying failed or empty turns.
- [Interruption accounting](https://github.com/openai/codex/blob/a9b0815167c27ab13719dd12d13b63e02b70d221/codex-rs/ext/goal/src/accounting.rs#L478)
  distinguishes `interrupt_turn` from other aborts. Backplane persists the
  deferral and evaluates interrupted emptiness when the host next signals idle;
  it does not claim the two source revisions have identical abort behavior.
- [Continuation runtime](https://github.com/openai/codex/blob/46fdd5ef39735f4159cdcf0ec5e85c10521494e5/codex-rs/ext/goal/src/runtime.rs)
  and [budget steering](https://github.com/openai/codex/blob/46fdd5ef39735f4159cdcf0ec5e85c10521494e5/codex-rs/ext/goal/templates/goals/budget_limit.md)
  supply the continuation/wrap-up policy. Backplane reserves the host's existing
  Session admission; it adds no independent provider loop or child scheduler.
- [Fork inheritance](https://github.com/openai/codex/blob/46fdd5ef39735f4159cdcf0ec5e85c10521494e5/codex-rs/app-server/src/request_processors/thread_fork_goal.rs)
  copies the Goal snapshot into a new thread. Live bindings, run receipts and
  accounting ownership are not copied.

Backplane's explicit adaptations are the host-owned `Goal.Store` CAS contract,
committed Conversation receipt outbox, capability-bound attribution and
snake_case response fields. Public timestamps are seconds; private persistence
retains millisecond timestamps and `goal_id`. Completion steering refers to the
emitted snake_case fields. Missing normalized usage suspends budgeted automatic
admission through the existing unknown-metrics contract; this is a Backplane
accounting guard, not another Codex Goal status or an upstream requirement.
Uncertain responses expose `accounting_uncertain: true`, unavailable remaining
tokens and no completion budget report. Known charged usage remains available
as a partial measurement. Decreasing cumulative provider metrics are refused
before another charge or provider idle refresh.
Elapsed time reports usage rather than enforcing a Goal deadline.

Persistent Goal support is opt-in and needs a validated real host adapter before
production launch. The existing ephemeral extension reference mode remains
explicitly ephemeral. Scoped fixtures establish package behavior, including
receipt recovery and native nested-tool acknowledgement; they do not establish
consumer integration, provider wire compatibility or complete Codex parity.

## First-party Linux PTY

Build the optional native source on the target Linux host:

```sh
mix backplane.pty.build
```

```elixir
alias Backplane.AgentRuntime.{Command, Tools.LocalCommand}
{:ok, backend} = LocalCommand.start_link(pty: true)
{:ok, command} = Command.new(%{adapter: LocalCommand, server: backend})
```

Bind `command` into the existing local Codex profile. `tty: true` uses the native
controlling terminal; omitted/false tty keeps pipes. Trusted backend options
`terminal_rows`/`terminal_columns` accept 1..1000 (default 24/80). Startup probes
the first-party helper and actual PTY/pidfd syscalls; unavailable support returns
a structured error and never silently substitutes a pipe. Pipe-only consumers
need no C compiler. Optional `pty_helper_path` selects a trusted absolute helper.

Output preserves prompts, CR/LF and escape bytes without inserted separators.
Split UTF-8 suffixes wait for the next frame/poll; invalid/final incomplete bytes
use deterministic replacement. `write_stdin` passes input/control bytes through
normal terminal line discipline; Ctrl-C signals the foreground job. Explicit
cancellation/Session close cleans ordinary foreground/background groups in the
terminal session, including after its original leader exits. Deliberately creating
a different session is outside this scope.

Confirmation requires exact guardian cleanup evidence, broker reaping and broker
Port exit. Missing helper proof stays `unknown_outcome`; a successful command
exit alone does not release the session. No OS sandbox or post-crash observer is
added. See [protocol, process ownership and build prerequisites](c_src/README.md).

### Caller-owned MCP resources and interruption

Dynamic MCP list, template-list and read callbacks run in their actual effect
caller. Existing adapters keep their ordinary success/error behavior and now own
MCP handles in that caller; legacy adapters retain uncertain interruption cleanup.
An adapter whose only cancellable work is one MCP resource request can opt in:

```elixir
DynamicRuntime.resource_request(operation, fn ->
  Client.start_read_resource(client, uri, opts)
end)
```

The helper preserves the public MCP success/error for the adapter to convert. It
uses `backplane_mcp_protocol ~> 1.10`. Consumers with an existing lockfile need
at least 1.10.51 for this API. It registers the admitted operation
before starting and binds cancellation to that registration, the original MCP
logical request and live client incarnation. A confirmed cleanup records exact
local request retirement, actual effect Task termination, and Session/Registry
cleanup. Remote cancellation remains unknown. Nested Code Mode also requires the
matching enclosing invocation and real runner cleanup; either proof alone is
insufficient. Missing acknowledgements or an expired cleanup deadline retain
uncertain obligations, and cancellation never synthesizes a successful tool result.
If ordinary completion wins the cancellation race, its result alone does not prove
local cleanup; interruption remains uncertain without that separate evidence.

For several explicit sequential resource requests, use one scope rather than
registering the single-request helper repeatedly:

```elixir
DynamicRuntime.resource_request_scope(operation, fn scope ->
  first = DynamicRuntime.resource_request(scope, fn request_opts ->
    Client.start_list_resources(client_a, Keyword.merge(source_a_opts, request_opts))
  end)

  second = DynamicRuntime.resource_request(scope, fn request_opts ->
    Client.start_read_resource(client_b, uri, Keyword.merge(source_b_opts, request_opts))
  end)

  combine_for_host(first, second)
end)
```

The scope returns the callback's ordinary value. Each request returns the raw MCP
success/error; the host owns source selection, pagination, opaque cursors and
result combination. The callback may use only scoped resource helpers and pure
result aggregation; additional untracked effects cannot be covered by its cleanup
assertion. The one-argument starter runs in the actual effect caller,
starts only its resource request and returns its real handle. Its reserved options
must take precedence over source options: `track_retirement: true`, finite
`timeout` (up to 30,000ms), `registration_timeout` (up to 5,000ms), and absolute
`retirement_deadline`, all clamped to the original live effect deadline.
Missing, paused, expired or stale deadline context refuses dispatch.

One scope registers one Conversation cancellation entry. Its opaque capability is
bound to the actual caller, admitted invocation, Session and scope generation.
Nested/reentrant/concurrent requests and use after callback return are refused
before their starters. A scope admits at most 128 sequential slots; slot 129
returns `:budget_exceeded`. Empty scopes are valid and dispatch nothing.

After every terminal request, the helper collects the public MCP tracked
retirement receipt before another slot can start. A raw result is preserved even
if retirement is unavailable; the unresolved inventory then seals future starts.
An ordinary error with confirmed retirement allows the host to continue. A failed
starter without a real handle retains an uncertain admitted slot. Neither
`request_not_found`, callback return nor owner DOWN manufactures cleanup proof.

Conversation atomically closes the invocation-bound admission gate during its
stop transition. Runtime reservations use compare-and-exchange on that same gate,
so an earlier deadline read cannot admit a new request after the stop fence. A
slot reserved before closure remains an obligation through a pending starter or
handle attachment. Each slot has its own cancellation control. Even a cancelled
request must provide tracked retirement for its complete worker/wire ledger,
including MRTR continuations. Only a sealed exact inventory with every slot
retired produces the separate typed aggregate assertion. Runtime freezes the
count and digest from its original ordered ledger; validation rejects omitted,
reordered or substituted real receipt/identity pairs even if their submitted
digest is self-consistent. Conversation marks registration during its validated
admission transition, before the helper receives the coordination acknowledgement.
The exact coordinator is prebound independently of Session resource ownership,
so that acknowledgement gap cannot drop the registered inventory on owner DOWN.
Empty inventory evidence
has no representative request ID or fictitious cancelled request.

After validating aggregate proof, Conversation stops the original effect Task
and observes DOWN under the same cleanup deadline, including callback computation
between requests. Session/Registry cleanup and, for nested Code Mode, exact outer
invocation and real runner cleanup remain mandatory. Scope records survive callback
return and owner DOWN until authoritative result/cleanup Store acknowledgement,
storage-failure release or coordinator teardown. Missing proof or acknowledgement
keeps recovery requirements; it cannot authorize replay or create tool output.

Confirmed scope cleanup also produces a portable `resource_scope_retirement`
record in `Conversation.status/1.retirement_evidence` and durable cleanup evidence.
It binds the exact original invocation/Session, registration and generations,
sealed ordered inventory, actual effect Task DOWN and confirmed owned-resource
cleanup. Reconciliation validates it against the authoritative started intent and
trusted immutable evidence store, including references from an enclosing
`code_mode_retirement`. Local retirement leaves historical results and unknown
remote/business outcomes unchanged. A generic stopped process or Session close
does not satisfy a started resource obligation.

### Headless native Code Mode

`Codex.Headless` is a facade over one `Conversation` owner. Supply the ordinary
Store, admitted native catalog and resources, with no provider options. The
optional trusted `host_context` map composes original host hooks without a model:

```elixir
{:ok, occurrence} = Headless.start_link(Keyword.merge(opts,
  hooks: MyHostHooks,
  host_context: %{tool_context_resolver: resolver, host_metadata: metadata}
))
{:ok, identity} = Headless.execute(occurrence, source, input: %{"job" => "daily"})
{:ok, result} = Headless.await(occurrence, timeout: 30_000)
```

One instance admits one occurrence. The actual `execute` caller is monitored for
its entire execution; supervisors and later observers do not replace it.
`status/1` and `cancel/1` use the same owner. Await timeout leaves execution alone.
Prompt, steer, follow-up and provider options are rejected. Source/input and the
complete worker command frame are bounded before admission; JSON input is the
worker's `input` global and is never interpolated into source or host callbacks.
`host_context` reaches tool preparation and finite timeout selection with the
exact pinned invocation/catalog. Runtime callbacks, resource ownership and the
original deadline remain authoritative. It is ephemeral trusted host data, never
guest input, provider wire content or serialized history. Descriptor-specific
backend dependencies retain their existing boundary. Both `provider` and
`provider_context` options remain rejected, even when no provider adapter is set.

The Store journals `host_step_started`, then the actual native outer `exec`
intent/result. It records a portable catalog projection and digest, without
executable registry handles. Every nested intent precedes its effect and every
nested result ACK precedes its JavaScript reply. Generator and time-slice yields
are resumed internally with nil under one original deadline and configured timeout.
Ordered output shares one total hard/presentation bound across slices; truncation
is retained. The result preserves the raw supported JSON `value`, `output`,
`output_truncated`, `nested_invocations` and separate `outer_reservations`.
Successful await requires committed terminal completion; cancellation cannot turn
an intermediate persisted raw result into success. Zero nested calls are valid.
Terminal reload is inspection-only; unfinished reload enters `recovery_required`
without provider calls, script replay or ownership reattachment.

### Plugin request observation retirement

Plugin installation adapters run on the actual native effect caller, with
serialized request admission and result publication. An adapter may durably
acknowledge its host request, then opt into narrowly cancellable observation:

```elixir
DynamicRuntime.plugin_install_wait(operation, immutable_host_request_ref, fn ->
  observe_existing_request()
end)
```

The callback only observes that acknowledged request. It must not install,
start an MCP client or dispatch other work. The runtime seals the exact request's
completion gate before stopping its registered caller/waiter. It records actual
DOWN under the original cleanup deadline. Old adapters remain compatible and
retain unknown interruption outcomes. The host request survives independently;
late completion or a later explicit installation cannot rewrite the old run.

`DynamicRuntime.plugin_install_retirement(runtime, exact_identity)` returns a
bounded typed proof for the exact original invocation, request, registration,
Session and stop generation. `Conversation.status/1.retirement_evidence` retains
up to 256 proofs. Hosts must persist needed evidence before losing the runtime;
missing or evicted records remain unavailable. A separate outer Code Mode proof
requires actual executor exit, Session/Registry cleanup and every original nested
settlement or exact retirement proof. These records certify local retirement,
with business outcome unknown, and do not report remote rollback or tool success.

Transparent execution/presentation adapters may preserve the original backend
context and delegate once to `Codex.Backend.execute/1`, then present a normal
result with `ToolEffects.present/3`. Native Code Mode registers its actual owned
worker against the current Runtime invocation through the supplied
`register_code_mode` callback before starting or resuming execution. Preserve that
callback together with `nested_dispatch` and `register_cancellation`; adapters
need no replacement cancellation handler. This registration supports cooperative
outer cancellation independently of the descriptor's adapter module. A
`family: :code_mode` label alone does not establish native execution or retirement.
Exact nested cancellation, actual executor DOWN and confirmed runner/Session/Registry
cleanup are still required. Resumed `wait` invocations bind the existing worker to
their own current identity; an older `exec` registration cannot cover them.

### Image invocation context

`image_gen::imagegen` revision 2 is mutating, not retry-safe or parallel-safe.
The existing `generate(request, opts)` adapter receives reserved
`opts[:runtime_context]`: portable exact invocation/Session identity, resource
ownership, the original effect caller PID and a live `effect_deadline` accessor.
Configured image options cannot replace it. Image timeout is clamped to that
live remaining budget, and stale accessor errors propagate. Process-local
ownership/accessors must not be stored as artifact metadata. Standalone image
calls and adapters ignoring the additive option remain supported. Paid requests
are never automatically replayed; local Task termination does not prove remote
cancellation. Web contracts retain their existing metadata.

### Caller-owned MCP Events

An adapter implementing `list_events/2` enables the native `mcp_events` tool.
Its arguments require an explicit `server` and accept an optional opaque `cursor`.
The host chooses visible sources and pagination policy. Each invocation reads one
page; it creates no subscription or scheduled work.

```elixir
DynamicRuntime.event_request(operation, fn reserved ->
  Client.start_list_events(client, Keyword.merge([cursor: cursor], reserved))
end)
```

The starter runs in the actual effect caller and returns the original typed
`EventRequest`. Reserved tracking options must take precedence. Registration
precedes dispatch, and the helper awaits the request and its full tracked
retirement before returning the ordinary MCP result. Verified cancellation of
one current wire request alone cannot prove retirement of the full MRTR chain.
The receipt retains every original ordered wire ID and confirms local worker and
transport cleanup; remote effects remain unknown. Collection and acceptance use
the original finite deadline, including during cancellation.

The Runtime retains exact evidence until the result Store acknowledgement.
Interruption requires the matching registration and request identity, actual
effect process DOWN, and Session/Registry cleanup before recording
`event_request_retirement`. Nested Code Mode additionally requires enclosing
invocation and runner cleanup. Missing proof or acknowledgement remains
`unknown_outcome`; no normal page or provider continuation is published.
