# Diagnostics acceptance record

This record covers the [design](backplane-diagnostics-design.md), the [implementation plan](../superpowers/plans/2026-11-28-backplane-diagnostics.md), and the [operating procedure](operations.md).

## December 2 diagnostics review

The review compared `0cb154bbe90ae394fbf4c9d422bf2896fc90db36` with local `main` at `61dfd473733df8077ca347e44b969b3bbb7116a3` (32 later commits). The initial checkout was clean. Relevant intervening changes included the Admin workspace, issue regrouping and query pagination, Host Channel additions, and release packaging. All seven failure paths still existed at the start of this repair. The evidence below applies to the local, uncommitted changes on that HEAD.

| Finding | Evidence at the start of the review | Local regression and observable outcome |
| --- | --- | --- |
| F1 | `Detectors.exception/1` excluded `process_exit`. Empty findings only sought existing corroboration. | `projector_test.exs` ingests a Host-only exit and projects an Issue with unknown cause and unavailable stack. The report scheduler and controlled analysis client exercise the real queue. Process/service exit, log and artifact evidence retain a single Occurrence. Normal exits, cancellation and missing heartbeat are covered separately. |
| F2 | Both managed-handler rescue clauses in `MCP.Dispatch` converted exceptions to public strings before observation. | `diagnostics_dispatch_test.exs` registers both real handler arities and drives Dispatch → Reporter → ingest → Projector → report. It checks exception type, nonempty original stack, tool identity, exact counts, ordinary errors, MCP error results, success and recursion protection. |
| F3 | `Spool.settle` cleared confirmed bodies while retaining every key. Sealing and checkpointing left the keys allocated. | `spool_lifecycle_test.exs` drives the real Turso owner and uploader across 24 epochs and 2,400 events under a 2 MiB disk budget. The fixture asserts cumulative canonical bytes exceed four times that budget, successful new admission, and bounded physical usage. All 24 contiguous closures fit in one durable range. Separate cases cover a missing ordinal, restart, and resuming admission from a quota-saturated database with zero body bytes. Other cases interrupt the owner's maintenance transaction, replay closed epochs and upgrade a previous-format spool. `diagnostics_delivery_test.exs` exercises bound closure and replay across real HTTP, WebSocket, PostgreSQL and a Host restart. |
| F4 | `Resolutions.applicable?` compared release, source and optional SHA. A free-text change description could activate observation. | `resolutions_test.exs` runs actual ingest and projection with mismatched repository, source, workload, configuration digest and old or incomplete runs. Matching evidence advances the new scope. Late sampling, truncation or source-gap evidence withdraws the run’s coverage and updates an already resolved Issue without recording a recurrence. External provider/environment recovery lacks an independent v1 identity and stays unobserved. |
| F5 | The unique active Resolution had no replacement operation. Admin hid creation once it existed. | The resolution and Admin tests cover A → verified → recurred → B → verified, correction of an identity, stale writes, distinct-connection contenders and rollback of a failed audit. `diagnostics_resolution_identity_test.exs` upgrades seeded prior conclusions while retaining their historical checks and runs. |
| F6 | `Runner.emit_records` required every item to succeed before clearing the batch. An expired or dead-letter retry returned a generic failure. | `runner_recovery_test.exs` stops the worker after local acceptance and before cursor completion, changes disposition and restarts. New sampling resumes, mixed acknowledgements advance individually, and the cursor retains the terminal loss. Frozen pending content and source identity survive recovery. |
| F7 | The original projection migration created, referenced and dropped an unqualified sequence. Replaying the unmodified HEAD migration against a populated default schema reproduced PostgreSQL's `diagnostics_issue_change_revisions already exists`. | `diagnostics_revision_sequence_test.exs` exercises two prefixes, their defaults, rollback and a legacy cross-schema binding with existing revisions. A forward migration changes only the misbound default and preserves the old sequence for other users. |

Use a disposable PostgreSQL 17/pgvector cluster with its own Unix socket, `MIX_ENV=test`, `PGHOST` pointing at that socket, and a dedicated `MIX_TEST_PARTITION`. Apply migrations to the corresponding `backplane_test<partition>` database first. Tests use local tools, sources and model stubs. The cumulative spool load uses a controlled remote receiver. The separate two-hop fixture uses the actual gateway.

### Reproduce the December review

The local run used the repository Nix profile with Elixir 1.18.5, OTP 28, PostgreSQL 17.11, pgvector 0.8.2 and the locked `ex_turso` 3.2.0. On this Apple Silicon machine the system linker produced an unloadable native library. Relinking the locked crate in the temporary build with Nix LLVM 21.1.8 and the Nix macOS SDK 14.4 allowed the Turso owner and recovery tests to run. The repository lockfile and release configuration were preserved.

```sh
# In the repo Nix environment, with PGHOST and MIX_TEST_PARTITION set to the disposable database
export MIX_ENV=test
export BACKPLANE_DIAGNOSTICS_PREVIOUS_REF=9334ba6a8c02c5483b001a85d076b967495ffcea
mix test apps/backplane_diagnostics_client/test apps/backplane_diagnostics/test \
  apps/backplane_host_agent/test/backplane/host_agent/diagnostics \
  apps/backplane_host_agent/test/backplane/host_agent/{application,memory_router}_test.exs \
  apps/backplane_api/test/backplane/api/{diagnostics_delivery,channels/host_agent_channel}_test.exs \
  apps/backplane_admin/test/backplane/admin/{live/diagnostics,layouts,route_boundary,endpoint}_test.exs \
  apps/backplane_mcp/test/backplane/{mcp/dispatch,mcp/diagnostics_dispatch,services/diagnostics}_test.exs \
  apps/backplane_system/test/backplane/repo/migrations/{diagnostics_resolution_identity,diagnostics_revision_sequence}_test.exs
(cd apps/backplane_system && mix test test/backplane/repo/migrations/{reconcile_indexed_client_credentials,diagnostics_revision_sequence}_test.exs)
bash scripts/verify_diagnostics_client_package.sh
mix compile --warnings-as-errors
mix format --check-formatted
mix credo --strict
mix dialyzer --force-check
mix run --no-start test/ci_workflow_test.exs
mix run --no-start -e 'Enum.each(~w(test/release_config_test.exs test/hex_release_dependencies_test.exs test/release_workflow_split_test.exs), &Code.require_file/1)'
```

### Results and remaining checks

- The final scope command passed **297 tests, 0 failures**. Counts by app were Client 19, System migrations 4, Diagnostics 47, MCP 42, Admin 35, Host 97 and API 53. The Host suite included targeted operator seal retries before and after compaction, a full older schema upgrade and collector recovery with two independently rotating sources. The earlier gateway capability fixture ran against the pinned Git revision above. Sigma, Synapsis and Samgita were outside this review run.
- The isolated package consumer compiled and delivered an event. The workflow contract passed 9 tests and the release contracts passed 57. Warnings-as-errors compilation, repository formatting and explicit changed-file formatting passed.
- Chrome DevTools verified Fix Verification in the real Admin LiveView at 1440 × 1000 and 390 × 844. Invalid input retained the previous active fix. A corrected submission changed the active revision and displayed predecessor history. The Issue, Run, Collection Health, Analysis Settings and Fix Verification pages each selected the expected navigation item. Moonlight and Sunshine showed no horizontal overflow. Assets were built in a temporary directory from the declared dependencies because the existing local assets were stale.
- The broader System migration command completed 19 tests with one failure. The unchanged public-first fresh-install test now reaches `20261130000002_create_canonical_auth_identities.exs` and fails on `auth_identity_cutovers_pkey`. Both Diagnostics prefix tests passed, including complete installs with the schema-specific search path required by the later migrations.
- Repository-wide strict Credo reported one existing finding in `backplane_auth/lib/backplane/auth/oauth.ex:500`. Strict Credo on the changed Elixir sources and tests passed. Test-environment Dialyzer emitted 19 unsuppressed diagnostics in unchanged files, including `backplane_diagnostics/lib/backplane/diagnostics/analyses.ex:327` at `Task.yield/2`. These warnings point to files unchanged by these repairs. CI also reported a Dialyzer failure for the unmodified HEAD in its separate development environment. [Current HEAD Dialyzer job](https://github.com/gsmlg-opt/backplane/actions/runs/46670143862/job/142722805624)
- The named historical Test run reports success for its Memory app job. On the unmodified current HEAD, the remote Memory app job failed downloading Ubuntu’s `build-essential` before tests began. This review has no current performance measurement for Memory. [Historical Test run](https://github.com/gsmlg-opt/backplane/actions/runs/46181045340) · [Current HEAD Memory job](https://github.com/gsmlg-opt/backplane/actions/runs/46670143953/job/142722806902)

## Historical candidate and test environment

| Component | Checked-out base plus diagnostics changes |
| --- | --- |
| Backplane and Host Agent | `9334ba6a8c02c5483b001a85d076b967495ffcea`, Backplane/Host Agent 1.10.106 |
| Standalone SDK | `backplane_diagnostics_client` 0.1.0, locally built Hex tarball |
| Sigma | `3b0bb0ad07527458c88954d467cc9f25bfb5b6ea` |
| Synapsis | `a90555cf2564da400c11a993cfdc3c399f4b2bcc` |
| Samgita | `df4d76958b3eac7db600af3dcedce9898ec712e7` |

The integration fixtures used local synthetic data on Darwin arm64 with Elixir 1.20.4, OTP 28, PostgreSQL 17.12 with pgvector, and `ex_turso` 3.1.18. The focused integration suite and the browser/model trials used disposable database instances. The source versions above identify the historical starting commits, with the diagnostics implementation still in each working tree. Product pilot results below are historical candidate evidence. This repair run exercised only Backplane and its packaged client.

The SDK has its own process-local context and closed event schema. Existing Observability Context informed correlation, while Event and Redaction needed stricter wire rules. Buffer and RuntimeSink admission, TraceStore's asynchronous writes, and LLM LogWriter enqueue are observations rather than durable confirmations. Memory CaptureUploader supplied retry and partial-receipt patterns. Diagnostics uses its own storage, receipt identities, and acknowledgement levels. Independently generated fixture bytes and SHA-256 are in [protocol/v1](protocol/v1/README.md).

A separate BEAM opened Turso with WAL and `synchronous=FULL`. Its owner reported a 4,096-byte database and 82,432-byte WAL after committing a 65,536-byte row. Killing that BEAM during a second uncommitted insert and reopening the database recovered exactly the committed row. This tests process interruption under the stated storage settings. Power loss has a separate hardware and filesystem durability boundary.

## Historical candidate reproduction commands

Use a disposable test database configuration and run from the Backplane root. Test paths in the matrix are relative to their owning app's `test` directory. Product checks run from the named product root with the local candidate SDK path and again with SDK integration disabled.

```sh
mix test apps/backplane_diagnostics_client/test apps/backplane_diagnostics/test
mix test apps/backplane_host_agent/test/backplane/host_agent/diagnostics \
  apps/backplane_host_agent/test/backplane/host_agent/memory_router_test.exs
BACKPLANE_DIAGNOSTICS_SIGMA_ADAPTER=/absolute/path/to/sigma/apps/sigma_agent/lib/sigma_agent/backplane/diagnostics.ex \
BACKPLANE_DIAGNOSTICS_PREVIOUS_REF=9334ba6a8c02c5483b001a85d076b967495ffcea \
  mix test apps/backplane_api/test/backplane/api/diagnostics_delivery_test.exs \
  apps/backplane_api/test/backplane/api/channels/host_agent_channel_test.exs \
  apps/backplane_api/test/backplane/api/endpoints_mcp_test.exs
mix test apps/backplane_admin/test/backplane/admin/live/diagnostics_test.exs \
  apps/backplane_mcp/test/backplane/services/diagnostics_test.exs
mix test apps/backplane_agent_runtime/test/backplane/agent_runtime/codex_settled_error_test.exs \
  apps/backplane_llama/test/backplane/llm/access_event_test.exs \
  apps/backplane_llama/test/backplane/llm/router_test.exs
bash scripts/verify_diagnostics_client_package.sh
```

## Historical failure and recovery matrix

| Case | Evidence |
| --- | --- |
| A01 | SDK `integrations_test.exs` exercised an actual crashing OTP Task. The API suite also drove the locked Phoenix Router exception callback and checked the original exception and request ID. The Task fixture recorded its stack and run context. Application release and Git SHA are explicit deployment metadata. |
| A02 | SDK integration and Agent Runtime settled-error fixtures exercised capture before public error conversion. The original result and exception stack remained observable to the caller. |
| A03 | Central `projector_test.exs` grouped three correlated observations into one occurrence. The Phoenix and Logger inputs used controlled fixture metadata. |
| A04 | Central projector counted two distinct attempts as two occurrences under one issue. |
| A05 | The Sigma adapter sent failed and successful retry facts, explicit lineage, and a successful final run through real loopback HTTP and WebSocket. Central projector also retains the failed attempt after recovery. |
| A06 | Central `detectors_test.exs` kept legitimate waits separate from stale or missing progress. Projector and adapter fixtures preserved cancellation and successful terminal state. |
| A07 | A disposable launchd BEAM was killed with SIGKILL. The macOS runner emitted process and service exit observations with matching process and occurrence IDs and launchd exit status 9. Kickstarting the same job produced a new process instance. All three observations sealed as v1 with `quality.stack = unavailable`. |
| A08 | Real two-hop delivery test dropped a Host HTTP reply after commit. The retry emptied the Reporter queue and left exactly one Host spool record. |
| A09 | The same test dropped a real Host Channel reply after PostgreSQL commit, restarted the spool, and retried. Event, projection, and occurrence identities are checked by the integration and projector fixtures. |
| A10 | Central `events_test.exs` distinguished a changed event and a reused epoch/sequence from valid duplicates. |
| A11 | Uploader fixture applied a mixed reply, confirmed the valid item, and retained rejection details in dead-letter. Requeue preserved the event ID and digest. |
| A12 | Protocol, Reporter, and uploader tests covered missing, unknown, duplicate, wrong-digest, and contradictory receipts. |
| A13 | Events and spool tests accepted the same sequence in a fresh epoch and refused collisions in the existing epoch. |
| A14 | Projector sources preserved gaps, conflicts, and older revisions without rewinding the current run. |
| A15 | Projector rolled back a failed claim and issue update together and retried with exact counts. |
| A16 | Projector replay returned the existing claim result and preserved event, occurrence, and run counts. The trusted history import was separately checked against a sealed epoch with no outbox work. |
| A17 | Unavailable Reporter/Host and upstream transport fixtures preserved caller results or queued data. The fresh Samgita checks included an unreachable Host with persisted native outcomes. |
| A18 | Spool tests forced a write rejection using Turso owner connection read-only mode, exercised quota refusal and expiry, and accepted the same event once writes were restored. |
| A19 | Concurrent normal and priority admissions, bounded Reporter failure storm, and Host traffic limits are recorded in the [performance report](performance.md). |
| A20 | Host ingress rejected unauthenticated and forged sources. The Host Channel rejected the next batch after assignment revocation and denied a token without diagnostics scope. |
| A21 | Synthetic credential markers were excluded at canonical bytes, Host and PostgreSQL boundaries, and evidence/report reads. Retention tests cover structured redaction and absent raw attachments. MCP uses these same bounded query results. |
| A22 | Detector and projector fixtures produced a versioned contract finding from expected/actual summaries and a confirmed terminal fact. |
| A23 | Missing heartbeats and inadequate source observations produced disconnected or insufficient-evidence states. |
| A24 | Analysis tests advanced 300 repeat revisions while coalescing them into one queued job and one notification candidate. |
| A25 | Tests exercised model unavailable, exhausted budget, and execution timeout while the deterministic report remained available. |
| A26 | The model-facing evidence tests included untrusted instruction text as data. Proxy analysis advertises no tools, and the validator rejects tool calls and fabricated references. |
| A27 | The resolution state machine recorded a passing regression without a deployment signal. |
| A28 | The resolution fixture required a matching release, source, workload, and run identities. Only adequate healthy coverage qualified for resolved state. |
| A29 | A new matching-release recurrence reopened the issue and queued analysis. |
| A30 | The same occurrence from a late prior build updated history while leaving the fixed-build state unchanged. |
| A31 | Over two real WebSocket listeners, the same Host transport exercised trace and Memory messages against both the current channel and the exact previous channel source. The previous channel returned `unsupported_protocol` for the new capability and the new Host retained its pending event. The same spool subsequently confirmed that event against the current channel. Legacy delivery still worked before and after both steps. |
| A32 | An isolated Ubuntu arm64 systemd unit became active, restarted with a different boot/PID/start identity, and stopped. A macOS launchd job traversed the collector runner through start, restart, and exit. |
| A33 | Retention pruned bodies on its own timer. A tighter TTL blocked reads immediately and cleared frozen copies on prune. The report retained explicit expiry state and retransmission remained deduplicated. |
| A34 | SDK Tasks preserved separate concurrent run contexts. Projector fixtures kept explicit child, attempt, and service relationships. Synapsis and Samgita checks retained native correlation and parent/child or persisted attempt identity. |
| A35 | The detector ignored diagnostics-origin events and independent Host and analysis health remained available. The proxy identifies its own locally authenticated marker before header stripping; untrusted copies fail the boundary check. |
| A36 | Controlled model fixtures produced both a validated Analysis/RepairTask and `analysis_invalid` with no repair. The supervised Qwen2.5-7B-Instruct MLX trial projected, reported, and analyzed a synthetic exception through the real Backplane LLM proxy. It cited `event:1`, returned low confidence, recorded 397 input and 259 output tokens, and created a repair task. An earlier Qwen2.5-3B-Instruct trial fabricated a source reference. The validator rejected it, preserved its 373 input and 345 output tokens, and kept the deterministic report available. |
| A37 | An ACK-loss/restart fixture retained the original Host ingress disposition and frozen forward bytes across a policy change. |
| A38 | Uploader reconciliation processed all entries before acknowledgement and kept the conflicted member even though its first receipt said stored. |
| A39 | Spool fixtures checked competing sources and priority limits. The controlled load test measured refusal, body budget, and backlog drain. |
| A40 | A restarted spool with reclaimed bodies still recognized original identity and refused unseen events from a sealed epoch. |
| A41 | Disposable PostgreSQL tests used distinct connections to exercise simultaneous projector work and exact issue counts. An injected transaction failure rolled back and was retried. |

## Historical product and platform checks

- **Backplane and Host Agent.** The protocol fixture, autonomous OTP capture, and real two-hop loopback use the same candidate SDK. Chrome connected to the Admin LiveView and loaded hashed CSS and JavaScript over HTTP 200. Keyboard focus opened the issue and navigated to the run. The state form displayed its confirmation and updated the visible status. At 390 px the workspace had no horizontal document overflow in Moonlight or Sunshine. The checked views had no console errors.
- **Sigma.** Four adapter tests passed with the SDK and three passed in the default build. They exercised a handled provider failure before DTO conversion, a typed 429, a tool identity, and a committed child run. The single-source loopback pilot delivered three committed provider/turn facts, with unknown usage preserved. The broader ChildIO suite had one existing fixture failure on `context_window_unavailable`, reproduced with the checked-in Provider and ChildIO modules from the base commit.
- **Synapsis.** The SDK-enabled adapter, Runs, and lifecycle fault suite passed 21 tests. The same build passed four adapter tests after disabling the SDK and confirmed that no diagnostics child started. Two existing ProviderAdapter tests fail before reaching the adapter because they call removed `Synapsis.Tool.Skill` and `Synapsis.Tool.Registry` APIs at the checked-out commit.
- **Samgita.** Five SDK-enabled and three default-build tests covered durable native append, linked terminal Attempt results, duplicate delivery, replay, rollback, and an unreachable Host. The encrypted native payload stayed in its existing store. Healthy coverage uses the `managed_attempt` workload and explicit resolved outcomes.
- **Collectors.** macOS used the full collector runner with an actual launchd job. The Linux probe was run against actual systemd in a disposable Ubuntu 24.04 ARM64 VM using the checked-in collector module source, Elixir 1.18.4, and OTP 25. This checks platform evidence. A full Linux OTP 28 Host release was outside that probe.
- **Packaging.** The SDK tarball was extracted into a fresh stand-alone Mix consumer. Its production compilation and Reporter smoke test passed, with no Backplane, Repo, Ecto SQL, Admin, or Host Agent app started. A local Host Agent release reported the SDK and no Backplane Repo module. No package was published, and the trials made no production changes.

## Historical local model trial

Run `python -m mlx_lm server --host 127.0.0.1 --port <port> --model mlx-community/Qwen2.5-7B-Instruct-4bit`. The trial used MLX 0.32.5, MLX LM 0.32.2, and a loopback OpenAI Chat Completions provider registered in a disposable Backplane database. Apply the normal Backplane configuration and start the diagnostics workers. Register a fixture source, emit one synthetic `FixtureError`, and inspect `Analyses.latest(issue_id)`, `Reports.get(issue_id)`, and `RepairTasks.get(issue_id)` after projection and report scheduling. The trial retained only the validator's status, structured result, and reported usage. Monetary cost was unavailable, and private reasoning was discarded.

## Historical repository checks

The integrated Backplane suite passed 252 focused tests with the Sigma adapter and archived-channel trial enabled. Repository-wide formatting, warnings-as-errors compilation, strict Credo, and all nine CI workflow checks passed. Dialyzer ran and reported one unsuppressed `guard_fail` in the unchanged [Web X Search code](../../apps/backplane_mcp/lib/backplane/services/web_x_search.ex#L231). The test compiler also emitted an existing type warning in the MCP observability test helper.
