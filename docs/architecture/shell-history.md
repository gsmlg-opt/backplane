# Private Shell History

History lets one owner recall commands on their enrolled terminals. Host inventory,
session capture, diagnostics and ordinary Memory use separate switches, stores,
permissions and retention. A command never creates a Memory event, Record, vector
or model job. There is no background scan of home directories.

## Opt in one account at a time

1. Upgrade the gateway with the additive `20261219000100` migration before sharing.
   An unconfigured installation has no device grants. The operator binds a
   registered host ID and its local account to one private group. Use a distinct
   group per owner. A device cannot change group or account through a regrant.
2. On the selected host set `shell_history.enabled` to true and `account` to the
   exact output of `id -un` for the agent process. Restart the agent and use
   [the optional Bash, Zsh or Fish integration](../shell-history-hooks.md).
   The CLI needs Python 3.9+. Existing configs and generated YAML/TOML default
   to disabled. No startup files or key bindings are installed automatically.
3. Keep `sync` false for local use. To share, grant each participating device the
   permissions it needs and set `sync` to true. Use WSS outside loopback.
   The gateway and other authorized devices can read filtered commands. This
   storage does not provide end-to-end encryption. Protect the database, its
   backups and each local account accordingly.

For example, an operator in a trusted gateway console can provision two
already registered test devices using their actual host IDs and account names.

```elixir
alias Backplane.Memory.ShellHistory
alias Backplane.Memory.ShellHistory.Search

for {host, account} <- [{host_a, account_a}, {host_b, account_b}] do
  {:ok, _} = ShellHistory.grant(%{
    group_id: "example-owner",
    host_id: host,
    account: account,
    permissions: [:push, :pull],
    expires_at: DateTime.add(DateTime.utc_now(), 86_400)
  })
end
```

`:push` allows an origin to share its own events. `:pull` allows the device to
mirror and search **all** shared history in its group. Only issue it where that
is appropriate. `:agent` and `:distill` are separate permissions. Ordinary
Memory tools, capture scopes and a host registration alone grant no access.
The channel authenticates the device on each request. Local OS identity is
checked on the host, so a compromised enrolled device remains within the trust
boundary. Processes running as the same OS user can access that user's local
history. Isolate untrusted agents from the user's filesystem and local socket.

### Renewing access

Before the grant expires, use `ShellHistory.renew(host, account, generation, until)`
with the current generation and a later UTC DateTime. This preserves permissions,
pending uploads and existing approvals. It cannot revive an expired or revoked
device or extend an individual task deadline. Reissuing `grant/1` instead rotates
the generation, retires queued sharing and invalidates existing task access.
Reserve reissue for deliberate changes to device authorization.

A failed local history startup leaves the host connection and other services
available. Check the host warning, OS account, socket path length and storage
permissions before restarting the agent. History hooks never spool raw commands
while this service is unavailable.

## Local storage and filters

The agent creates a private `shell_history` subdirectory of its work directory
(mode 0700), with a dedicated Turso database and a local Unix socket (0600).
Keep the socket path below 104 bytes. Set `BACKPLANE_HISTORY_DIR` for a custom
location. The CLI checks ownership and permissions. Nothing is served by the
local HTTP capture listener. There is no raw spool fallback for a failed hook.

| Host setting | Default | Behavior |
| --- | --- | --- |
| `enabled`, `sync`, `agent_search` | false | Independent opt-ins. Agent search also requires sync. |
| `exclude_dirs` | [] | Absolute directory prefixes, including subdirectories. Unknown import directories fail closed if set. |
| `exclude_commands` | [] | Literal command prefixes rejected before local storage. |
| `retention_days` | 90 | Local pruning on access or writes. Pending uploads are protected. |
| `max_entries` | 100000 | Includes markers. The additional 64 MiB text budget excludes database overhead. |

Use private mode for sensitive sessions. Input checks are conservative heuristics,
not a guarantee that every secret will be detected. Only directory and repository
basenames are recorded as context. Commands themselves can still contain paths.
The host checks policy before persistence and the server checks the wire fields
again. No terminal output, keystrokes or full environment is requested.
Preview historical imports separately. Missing timestamps and results remain
unknown. Use `backplane-history status` to inspect the cursor, last sync, mirror
readiness, transport lease (`lease_expires_at`), shared visibility deadline
(`mirror_expires_at`), queue, server rejections and in-process rejection counts.
Reaching a capacity
limit rejects new work. Inspect the backlog before increasing limits. Deleting
an event retains its identity to prevent resurrection.

## Synchronization, recall and deletion

The host negotiates `shell_history_hello` over the existing authenticated
connection. There is no fallback into `memory_events` on an older gateway.
A sync pass runs every ten seconds after the previous pass completes. Pulls
catch up with deletes before push when the device has both rights. Enabling
sharing does not enroll earlier local-only entries.

* A session and monotonically increasing local sequence identify an execution.
  Start and completion use the same event ID. A completion can arrive first.
  Duplicate deliveries are acknowledged per item. Repeating the same command
  creates another event.
* The gateway locks the group before allocating positions. Each row keeps its
  latest state and position. Pages contain at most 50 changes. A device applies
  the page and its cursor in one local transaction and acknowledges it on the
  next pull. Pulled rows never re-enter the outbox.
* `backplane-history search` and `shell_history_search` use literal, case-sensitive
  fragments, optional host, shell, repo, directory, execution time and exit
  filters. Results use descending time, then host and event ID. Missing times
  come last. The picker only fills the edit buffer.
* Only a completed pull renews mirror visibility, up to the device lease
  deadline (at most 15 minutes). A temporary network error or capacity failure
  leaves the previous deadline unchanged even if the handshake succeeds.
  Partially applied pages hide the mirror until the final page commits.
  While the device lease remains valid, resume from the last committed cursor.
  When the device lease expires or is revoked, clear the mirror and restart
  from zero. Local commands remain available. A disconnected machine cannot
  be remotely erased instantly.
* `backplane-history delete EVENT_ID` deletes an origin entry. Deleting a
  local-only event never uploads its ID, even after enabling sharing.
  An origin can still explicitly delete a previously shared event after
  renewing its grant. For a reviewed
  server batch use `ShellHistory.preview_delete(host, from, until_time)` with
  Unix seconds and a half-open interval. Use nil bounds to include all times.
  Review up to 100 IDs, then call `ShellHistory.delete_selected(group, rows)`.
  Only unchanged versions are affected. Repeat the preview for another batch.
  A tombstone clears the body and wins over every late revision. Never truncate
  the tombstone table to force a resync.
* Gateway body retention defaults to 90 days from the last accepted update.
  Configure `:backplane_memory, :shell_history_retention_days` independently.
  Expired rows are hidden immediately and converted to tombstones in batches.
  A tombstone is a logical deletion. It does not erase storage backups.

## Restricted task search

Grant `:agent` to both the requesting device and each selected origin only
after explicit consent. Reissuing a grant rotates the generation and invalidates
outstanding task access. Issue `Search.authorize(host_b, account_b, [host_a],
5, DateTime.add(DateTime.utc_now(), 600))` in the operator console. Supply the
returned handle in `BACKPLANE_HISTORY_TASK` only to the approved task's
`backplane-history mcp` process. No tool is added globally. Enable
`agent_search` only on an approved host. Revoke with `Search.revoke(task_id)`.

The read-only `shell_history::search` tool returns untrusted origin, shell,
time, exit status and an allowlisted tool name or `other`. It strips commands,
arguments and directories. Searches can still reveal whether a term occurred.
The server rechecks the grants and enforces a one-hour maximum, 1–20 results
per task and at most five per call. Even an empty search costs one unit.

## Verify and disable

Use a disposable migrated test database. The demo uses two temporary Turso
stores, a direct channel callback into the real history context and an Ecto
sandbox transaction. It covers duplicate delivery, lost acknowledgements,
offline recall, deletion and revocation without installing any hooks.

```sh
MIX_ENV=test mix run --no-start scripts/shell_history_demo.exs
mix test apps/backplane_memory/test/backplane/memory/shell_history_test.exs
mix test apps/backplane_host_agent/test/backplane/host_agent/shell_history
mix test apps/backplane_api/test/backplane/api/channels/host_agent_channel_test.exs
python3 apps/backplane_host_agent/test/backplane/host_agent/shell_history/test_hooks.py
```

For planned removal, finish any requested deletes and check pending uploads
first. Revoke each device with `ShellHistory.revoke(host, account)`. A rejected
lease or a change of generation retires old queued sharing. Restart the host
with `sync: false` to discard its shared mirror, then remove the optional shell
integration and set `enabled: false`. Disabling the feature preserves local
history and server state. Handle data erasure separately with owner approval.
Do not drop the tables on a routine rollback or enable snapshot writes.
