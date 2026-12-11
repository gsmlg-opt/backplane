# Backplane Host Protocol

`Backplane.HostProtocol` implements the private, uncompressed ETF V1 channel format
selected by `vsn=3.0.0`. The library has no application dependencies or permanent
processes. Adapters convert their socket messages to a plain map with `join_ref`,
`ref`, `topic`, `event` and `payload` keys, then call `encode/1` or `decode/2`.

The wire tuple is `{"bph", 1, join_ref, ref, topic, event, payload}`. All metadata
and ordinary payload strings use UTF-8. Map keys must be strings. Allowed values
are maps, proper lists, numbers, booleans, nil and binary strings. The decoder
rejects arbitrary atoms, structs, nested tuples and runtime handles. `DTO.project/1`
provides an explicit outbound projection for known date/time and Decimal values,
atom keys and enums. Normalized key collisions fail with `duplicate_key`.

Raw byte fields are admitted at these exact paths when the event and protocol
match. Business adapters still validate their selected connection capability,
authorization and body/chunk size limits.

| Event | Required payload fields | Raw path |
| --- | --- | --- |
| `api_request` | `protocol=host_api.v2` | `body` |
| `api_response` | `protocol=host_api.v2`, `type=chunk` | `data` |
| `phx_reply` | `status=ok`, `response.ok=true`, `response.result.protocol=skill_bundle.v2`, `response.result.encoding=binary` | `response.result.data` |

`Limits` fixes the message limit at 640 KiB, refs at 128 bytes, topic at 512 bytes,
event at 128 bytes, nesting depth at 64 and visited nodes at 100,000. Map keys count
toward the node budget. Root payload depth is zero. Each connection calls the
synchronous decoder from its owning process, giving that connection one active
decode operation. Parsing with `safe` and `used` and all structural validation run
inside one monitored worker with a 2,000,000-word heap budget and a 1,000 ms timer.
The timer also expires if the connection owner dies. Timeout cleanup waits for
worker termination and drains its reply. Heap limits and timers supplement the
wire limit. They do not provide a system-wide off-heap or BIF scheduling guarantee.

The complete ETF input must be consumed. Compressed ETF, trailing terms, malformed
tags and wrong opcodes fail. Binary field contents are opaque and receive no tag
scanning or recursive decoding. ETF output uses `minor_version=2` and carries no
content identity contract. Canonical JSON hashes and persisted formats belong to
their business domains.

`wire_size/1` returns the complete encoded size of structurally valid input,
including values exceeding the message limit. `budget/3` reserves both refs at
their maximum length for preselection. `encode/1` applies the final size check.
Errors contain stable atoms and exclude message contents.

Run the independent protocol regression tests from this directory with
`MIX_BUILD_PATH=/tmp/backplane-host-protocol-build mix test --no-start`.
