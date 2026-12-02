# Backplane Diagnostics operations

Diagnostics separates an application observation, its Host Agent acknowledgement, Backplane's durable event, and the derived issue. Read [the wire protocol](protocol/v1/README.md) for receipt behavior and [the acceptance record](acceptance.md) for tested boundaries.

## Register one source

1. Apply the Backplane migrations in the target environment using the existing release migration workflow. Enable **Host diagnostics upload** in **System → Diagnostics → Analysis Settings**. The channel checks the current Host token assignment on each diagnostics batch.
2. Register the source through `Backplane.Diagnostics.Sources.register(host_id, attrs)` from a trusted Backplane release console. `host_id` is the existing Host Agent UUID. Use a stable source ID and bind the application, repository and optional service instance to the actual source.
3. Configure the same source on the Host Agent. Use a separate random enrollment token for each application, supplied through the process environment. Keep account credentials and production tokens out of fixtures.

```yaml
diagnostics:
  enabled: true
  delivery_enabled: true
  sources:
    - id: sigma-pilot
      application: sigma
      repository: gsmlg-opt/sigma
      token_env: BACKPLANE_SIGMA_DIAGNOSTICS_TOKEN
```

The Host HTTP listener defaults to loopback. A container or remote process requires an explicitly reachable protected listener. For the Sigma, Synapsis, and Samgita candidate builds, set `BACKPLANE_DIAGNOSTICS_CLIENT_PATH` to the SDK checkout or unpacked candidate package before resolving build dependencies. At runtime set `BACKPLANE_DIAGNOSTICS_HOST_URL`, `BACKPLANE_DIAGNOSTICS_SOURCE_ID`, and `BACKPLANE_DIAGNOSTICS_TOKEN`. The application-side value must match the source token on the Host. Set `BACKPLANE_DIAGNOSTICS_GIT_SHA` and `BACKPLANE_DIAGNOSTICS_RELEASE` from the deployed artifact, and `BACKPLANE_DIAGNOSTICS_SERVICE_INSTANCE` if the registration binds an instance. The [SDK README](../../apps/backplane_diagnostics_client/README.md) shows a standalone Reporter setup.

For periodic or failure-triggered Host evidence, register an explicit target under `diagnostics.targets`. Use a PID or a `service` with `manager` and `name`. For example, the Linux provider can target `systemd` and an exact unit name. On macOS select a `launchd` label. Optional `log_path`, `rotated_log_path`, `crash_path` and `disk_path` must refer to the intended local evidence source. Configure a Docker Unix socket explicitly when using the `docker` adapter. Collector availability varies by platform and privileges. Use a separate registration for Host-origin observations if the Host needs its own source identity.

## Monitor and recover delivery

- `Reporter.health/0` exposes bounded in-memory admission and local confirmation. Inspect source-scoped `GET /diagnostics/v1/status` using the source credential and `x-backplane-diagnostics-source` header. The Admin **Collection Health** page shows the last Host runtime status and pending central projection count.
- During gateway outage, the Host retains its unconfirmed entries and retries the same forward bytes. A 401/403 or unsupported capability pauses or defers sends while preserving those records. Rotate or restore the assigned credential and confirm a new capability probe before checking the queue.
- Inspect retained loss metadata with `Backplane.HostAgent.Diagnostics.Operations.dead_letters(source_id)` in a trusted Host release console. After fixing the underlying condition, use `.requeue(source_id, event_id)` to reoffer an eligible retained dead-letter body unchanged. Submit independent corrected evidence with a new event ID. Expired or purged bodies retain their disposition metadata.
- For a legacy or interrupted producer, establish that it has stopped using the epoch and that its application retry window has closed before calling `Backplane.HostAgent.Diagnostics.Operations.seal_epoch(source_id, epoch)`. The command returns the bound gateway acknowledgement for that specific source and epoch. An empty queue alone cannot establish retirement. In normal operation the Reporter rotates at 2,048 allocated events or 24 hours and closes epochs after outstanding local submissions settle. Empty rotations reuse the current epoch. Each collector source rotates after 128 persisted samples, 24 hours or a Runner restart. Its cursor preserves the predecessor and pending submissions. Keep a disabled source's spool and cursor available until its accepted entries have reached a durable or recorded terminal disposition.
- Inspect `storage` in Host health for body bytes, retained receipts, closed and confirmed epochs, physical bytes and the last capacity refusal. Collector health includes per-target terminal loss totals, reasons and the last lost event identity. A retryable or unrecognized response keeps the frozen item pending. Within one batch, completed items and confirmed losses advance independently.
- The Host owner maintains `diagnostics/events.db` together with its WAL. A producer first stops allocating identities in its retired epoch and finishes its local submissions. The Host records that closure, drains or accounts for every pending item, and submits the seal on the authenticated Channel. Central defers the seal while projection work remains. After a matching acknowledgement the Host can reclaim per-event receipts in bounded transactions, retain epoch and loss counts, checkpoint the WAL and reuse free pages. The owner reserves space for schema upgrades and closure so that a full legacy receipt table can be retired within its existing disk budget. Reopen the same spool after interruption. Leave the files in place, including during quota refusal.
- The Host combines adjacent confirmed epochs for each ordered producer incarnation into one range after reclaiming their last receipts. A hole remains admissible until its own closure is confirmed. Legacy opaque epochs and separate producer incarnations keep their own markers. The health fields `compact_ranges` and `compacted_epochs` distinguish the number of stored ranges from the number of epochs they cover.
- A previous Host's local seal marker can predate the remote acknowledgement. The upgraded uploader confirms that marker again before reclamation. A previous gateway's unbound seal reply defers local reclamation until a gateway with the identity-bound response is available. Active epochs retain deduplication keys throughout their retry window. Trusted history import into a centrally sealed epoch remains available through `Backplane.Diagnostics.Events.import_history(host_id, entry, actor)`.

A `local_durable` receipt confirms the Host transaction under its configured storage policy. A `remote_durable` success confirms the central Event and its projection work. Expiry and dead-letter counts document losses. Logical source and priority quotas and the physical disk budget continue to apply.

## Capture and classification

A Host process probe can open an Issue when it observes an identifiable process instance exit. The deterministic report records unknown cause and unavailable stack where appropriate. Known successful exits and explicit cancellations are excluded. A lost heartbeat or unavailable Host provides no process-exit confirmation. A log error or crash artifact on its own supplies evidence. Correlated observations of the same exit attach to the existing Occurrence. An application's HTTP source credential cannot assert Host origin.

Managed MCP Dispatch captures a handler exception and its original stack in the rescue that returns the public tool error. Expected error returns and MCP `isError` results are tool attempts with their own classifications. Exception capture preserves the tool invocation and available run/request context. Diagnostics tools are excluded from recursive capture. A qualifying Issue can enter the configured model queue under its existing limits.

## Analysis, reports, and fix verification

Deterministic reports are generated even without a model. To enable model analysis, configure a Backplane model alias and positive budgets under **Analysis Settings**. Set `BACKPLANE_DIAGNOSTICS_PROXY_URL` to the loopback gateway base URL and `BACKPLANE_DIAGNOSTICS_ORIGIN_TOKEN` to a dedicated random marker token of at least 24 bytes. If the proxy requires authentication, set `BACKPLANE_DIAGNOSTICS_PROXY_TOKEN_ENV` to the environment variable holding the dedicated client token. The origin marker is removed before provider dispatch. Use the diagnostics Settings limits for calls, input/output tokens, cooldown, cost reservation and retention. Exact-version code lookup requires a trusted repository-to-local-checkout configuration under `:backplane_diagnostics, :source_repositories`.

The read-only MCP tools require the exact `diagnostics::read` scope on the authenticated main MCP resource. The existing trusted Admin listener owns management operations. Use evidence references from the report to inspect bounded redacted data. Expired evidence cannot be replayed as current evidence.

In **Fix Verification**, bind a software fix to its deployed Git SHA or a configuration fix to the SHA-256 digest of a **non-secret** configuration manifest. Supply the latter through `BACKPLANE_DIAGNOSTICS_CONFIG_DIGEST` or the Reporter's `version.config_digest`. Never derive this identifier from credential values. Match repository, source, release and workload, then record implementation and regression-test evidence. Fresh eligible terminal runs provide deployment and coverage evidence. Sampled, truncated, incomplete and pre-activation runs cannot close the Issue. If a late source gap, sampling, truncation or clock-skew observation disqualifies previously credited coverage, the projector records one `resolution_run_coverage_invalidated` audit action for the run. A resolved Issue returns to observing when coverage falls below its threshold. The original run outcome and deployment record remain available. External environment or provider recovery needs its own verifiable evidence contract and stays unobserved with the current protocol.

Use **Replace or correct fix scope** to correct an identity or begin another round after recurrence. The selected active revision becomes the predecessor of a new proposal in one audited transaction. The successor needs its own test evidence, deployment observation and healthy runs. Its current report reflects verification transitions. The migration preserves prior checks and runs, and starts a fresh observation for legacy conclusions that relied on unsupported identity evidence.

## Rollout and rollback

The projection migration qualifies the revision sequence in the target PostgreSQL schema. The forward repair checks the actual column default, localizes an older cross-schema binding and copies its allocation position. Rolling back an isolated installation removes its own sequence. The identity upgrade keeps older resolution evidence on its predecessor. Existing sources can continue to ingest without setting a configuration digest.

Roll out the central migration and server first, then the Host and a single application source. Confirm both acknowledgement levels and queue recovery before enabling more sources. Legacy trace and Memory traffic use their own capabilities throughout. To pause new diagnostics production, disable Host intake or remove the application's diagnostics environment at restart. Set `delivery_enabled: false` to retain and pause the Host queue. Clear the configured analysis model to pause provider dispatch. Preserve the diagnostics tables and spool while reversing an application or Host rollout.
