# Host Agent ETF protocol benchmark

This benchmark measures the shared ETF implementation and a JSON V2 baseline over
an uncompressed localhost WebSocket. The client uses Elixir `JSON`, matching the
socket client's default. The server uses the resolved `Formata.JSON`, matching
Backplane's Phoenix configuration. Both directions assert their opcode, decode the
whole envelope and compare the recovered semantic message byte for byte.
[Benchmark script](../../scripts/host_agent_etf_benchmark.exs)

The listener performs an HTTP Upgrade, validates WebSocket masking, receives FIN
messages and returns an encoded reply. It runs a protocol echo fixture. Migration
integration verification must additionally cover Phoenix channel scheduling,
authentication, Repo writes, actual HTTP provider work and installer execution.
Results apply to one concurrent transaction on a shared workstation.

## Reproduce

Use Elixir 1.18 or newer and an already-resolved Formata dependency. Compile the
pure protocol into a temporary directory. This avoids the umbrella build state.
Run from the repository root.

```sh
protocol_ebin=$(mktemp -d /tmp/backplane-etf-benchmark.XXXXXX)
rg --files apps/backplane_host_protocol/lib -g '*.ex' -0 |
  xargs -0 elixirc -o "$protocol_ebin"
elixir -pa "$protocol_ebin" -pa _build/dev/lib/formata/ebin \
  scripts/host_agent_etf_benchmark.exs > /tmp/backplane-host-etf-benchmark.json
```

The JSON report contains each repetition's encode, decode, server encode, server
decode and round-trip p50/p95/p99, throughput, reductions, VM GC collections and
reclaimed words, VM memory snapshots, envelope and complete WebSocket frame sizes,
and slow-consumer observations. It also records runtime and protocol module MD5s.
`BENCH_RUNS` changes the default three repetitions. `BENCH_SCALE` scales the sample
counts and requires a decimal value, for example `0.1`.

Every stage warms five transactions. Control fixtures use 500 measured samples
per repetition, batches use 50, a single raw chunk uses 200, and stream and bundle
transactions use 20. Each stream contains 32 separate 48 KiB chunks. Each bundle
contains five 48 KiB chunks and one 16 KiB final chunk, totaling 256 KiB.

JSON raw-data fixtures use Base64 and their v1 protocol names. ETF fixtures carry
identical decoded bytes using v2. The binary fixture contains NUL, invalid UTF-8,
ETF prefix bytes and ASCII that resembles Base64. The dense memory fixture has
98,000 integers equal to 256 and a 128,000-byte string. It exercises ETF growth
within the structural and complete-message budgets. Business schema acceptance
remains the responsibility of the domain tests.

Frame sizes include the FIN/opcode, length and client mask bytes. HTTP Upgrade,
TCP/IP headers and TLS overhead are outside these byte totals. Compression is
absent in both formats. The round-trip measurement includes client and server
encoding/decoding, masking, socket I/O and semantic equality checking.

GC and memory snapshots cover this isolated benchmark VM. Reclaimed words are a
GC allocation-pressure metric. VM memory deltas also include allocator and
measurement effects. Process `memory` and referenced binary bytes are reported
separately, and referenced binaries can be shared between processes.

## Measured baseline

Captured 2026-12-11T02:57:03.048499Z on 11th Gen Intel(R) Core(TM) i7-11700B @ 3.20GHz, Linux x86-64,
16 BEAM schedulers, Elixir 1.18.5, OTP 28, ERTS 16.4.0.5.
The Backplane checkout was `main` at `56bdd0233c2878d54f3029c13b2913a553fc30ef`
with uncommitted ETF changes. Formata was the resolved 0.4.1 build. All 18
format/fixture combinations completed three repetitions with their default sample counts.
All opcode, masking, envelope equality and arbitrary-byte assertions passed.

Values below are medians across the three repetitions. Each latency percentile
is calculated within a repetition before taking that median. With 20 or 50
samples, p99 is the largest sample in that repetition. Payload throughput counts
the semantic source bytes once per round trip.

| Fixture | JSON C→S / S→C bytes | ETF C→S / S→C bytes |
| --- | ---: | ---: |
| join | 147 / 143 | 184 / 180 |
| heartbeat | 49 / 45 | 69 / 65 |
| host_status | 138 / 134 | 184 / 180 |
| tool_result | 151 / 147 | 194 / 190 |
| diagnostics_batch | 509,104 / 509,100 | 509,489 / 509,485 |
| dense_memory_batch | 520,127 / 520,123 | 618,164 / 618,160 |
| chunk_48k | 65,713 / 65,709 | 49,364 / 49,360 |
| api_stream_32_chunks | 2,102,838 / 2,102,710 | 1,579,648 / 1,579,520 |
| bundle_256k | 351,237 / 351,213 | 264,189 / 264,165 |

CPU-stage times use microseconds and include the v1 Base64 projection where applicable.

| Fixture | JSON client encode / decode p50 | ETF client encode / decode p50 | JSON server encode / decode p50 | ETF server encode / decode p50 |
| --- | ---: | ---: | ---: | ---: |
| join | 0.99 / 1.04 | 1.39 / 7.40 | 1.06 / 2.19 | 1.41 / 7.42 |
| heartbeat | 0.43 / 0.51 | 0.61 / 6.58 | 0.48 / 1.25 | 0.68 / 6.54 |
| host_status | 1.26 / 1.64 | 1.52 / 7.67 | 1.39 / 2.80 | 1.55 / 7.63 |
| tool_result | 1.17 / 1.27 | 1.73 / 7.96 | 1.25 / 2.42 | 1.75 / 7.83 |
| diagnostics_batch | 572.48 / 540.29 | 919.24 / 965.05 | 573.46 / 1,087.59 | 906.12 / 984.82 |
| dense_memory_batch | 7,702.45 / 5,906.42 | 3,517.62 / 3,082.43 | 7,766.95 / 22,286.29 | 3,534.22 / 3,175.89 |
| chunk_48k | 191.91 / 349.24 | 2.83 / 9.08 | 181.80 / 399.10 | 2.75 / 9.62 |
| api_stream_32_chunks | 5,947.14 / 11,040.15 | 75.91 / 305.18 | 5,948.46 / 13,464.14 | 72.77 / 308.28 |
| bundle_256k | 988.30 / 1,880.96 | 23.59 / 66.30 | 983.15 / 2,186.15 | 23.81 / 65.67 |

| Fixture | Format | Round-trip p50 / p95 / p99 µs | Transactions/s | Semantic MiB/s |
| --- | --- | ---: | ---: | ---: |
| join | json | 31.98 / 45.08 / 77.32 | 28,853.23 | 2.12 |
| join | etf | 52.23 / 69.56 / 95.70 | 18,185.72 | 1.34 |
| heartbeat | json | 25.64 / 37.16 / 47.42 | 36,282.33 | 0.07 |
| heartbeat | etf | 43.62 / 58.13 / 70.93 | 21,521.92 | 0.04 |
| host_status | json | 35.33 / 49.39 / 67.61 | 26,261.57 | 1.75 |
| host_status | etf | 53.96 / 70.03 / 95.09 | 17,817.80 | 1.19 |
| tool_result | json | 31.62 / 47.26 / 69.39 | 28,211.89 | 2.10 |
| tool_result | etf | 52.22 / 74.13 / 98.69 | 17,871.59 | 1.33 |
| diagnostics_batch | json | 5,180.24 / 5,877.39 / 5,907.65 | 190.36 | 92.41 |
| diagnostics_batch | etf | 6,776.97 / 7,427.11 / 7,921.31 | 147.33 | 71.52 |
| dense_memory_batch | json | 46,999.55 / 51,605.08 / 54,103.46 | 21.16 | 10.50 |
| dense_memory_batch | etf | 16,436.17 / 17,722.73 / 18,176.85 | 60.50 | 30.00 |
| chunk_48k | json | 1,481.92 / 1,608.25 / 1,670.27 | 666.36 | 31.24 |
| chunk_48k | etf | 303.42 / 325.93 / 364.00 | 3,257.23 | 152.68 |
| api_stream_32_chunks | json | 48,153.60 / 50,197.54 / 51,437.74 | 20.63 | 30.95 |
| api_stream_32_chunks | etf | 9,374.19 / 9,951.90 / 10,016.49 | 106.39 | 159.59 |
| bundle_256k | json | 7,960.70 / 8,507.56 / 8,779.86 | 124.08 | 31.02 |
| bundle_256k | etf | 1,612.82 / 1,739.54 / 1,867.33 | 609.49 | 152.37 |

### GC and memory

The following counters sum all three measured repetitions. The GC columns show
collections and reclaimed words. Warmup work precedes each measured stage.

| Fixture | Format | Client encode GCs / words | Client decode GCs / words | Loopback GCs / words | Loopback reductions |
| --- | --- | ---: | ---: | ---: | ---: |
| heartbeat | json | 2 / 148,762 | 3 / 226,453 | 253 / 1,381,816 | 1,493,899 |
| heartbeat | etf | 1 / 74,285 | 376 / 201,063 | 751 / 1,301,721 | 2,089,992 |
| diagnostics_batch | json | 76 / 386,136 | 9 / 270,791 | 1,983 / 2,071,437 | 137,997,198 |
| diagnostics_batch | etf | 412 / 396,818 | 767 / 559,934 | 3,202 / 2,116,287 | 338,705,822 |
| dense_memory_batch | json | 465 / 102,980,128 | 292 / 103,864,279 | 8,539 / 764,891,693 | 620,424,764 |
| dense_memory_batch | etf | 327,139 / 74,149,538 | 2,014 / 97,406,292 | 7,905 / 345,727,443 | 299,659,878 |
| chunk_48k | json | 266 / 191,833 | 174 / 217,181 | 2,401 / 1,284,238 | 248,168,790 |
| chunk_48k | etf | 87 / 147,237 | 741 / 276,342 | 2,508 / 1,059,990 | 13,253,129 |
| api_stream_32_chunks | json | 768 / 524,435 | 549 / 500,513 | 7,680 / 4,039,521 | 794,118,096 |
| api_stream_32_chunks | etf | 276 / 386,220 | 2,370 / 703,074 | 8,029 / 3,306,485 | 42,377,795 |
| bundle_256k | json | 123 / 181,201 | 99 / 190,192 | 1,215 / 1,022,829 | 132,409,836 |
| bundle_256k | etf | 45 / 146,622 | 1,158 / 252,877 | 2,828 / 875,542 | 7,429,965 |

VM memory snapshots ranged from 51,779,600 to 76,418,560 bytes.
These snapshots cover the runtime and retained fixtures as well as the measured
work. They provide coarse allocation context, and the per-run JSON retains all
before/after pairs.

### Measured performance limits

Small ETF control messages add roughly 18–22 µs to the median round trip in
this run. The monitored decoder process, validation and result delivery are
included in that cost. Native ETF parsing alone takes 0.23 µs for the heartbeat
fixture, compared with 6.58 µs for the complete bounded decode.

The large-text Diagnostics fixture takes 6.78 ms per ETF round trip and
5.18 ms for JSON. Independently measured ETF components locate the dominant
cost in required UTF-8 validation. Validation takes 931.76 µs, external size
calculation 0.98 µs and ETF serialization 16.93 µs. These are separate timed
stages with different GC states. Their medians need not sum to the complete
encoder median. Large text workloads retain this performance limitation.

The dense fixture grows from 520,127 JSON WebSocket bytes to 618,164 ETF bytes
in the client direction. Its complete envelope still fits 640 KiB. Actual
wire budgeting is required for structures that exceed that boundary.

The 48 KiB raw-data fixture uses 49,364 ETF WebSocket bytes and 65,713 JSON
bytes in the client direction. These figures measure the complete frames for
this fixture. The protocol and resource checks stay enabled throughout.

### Slow consumer

Each format ran in a fresh producer process with a 2 ms server processing
delay, one in-flight frame and 64 consecutive 48 KiB chunks, totaling 3 MiB.
The observer sampled process memory, referenced binaries and mailbox length
every millisecond. Final-frame drain time covers the last send through receipt
and semantic validation of its reply.

| Format | Elapsed / final-frame drain µs | Producer / consumer peak mailbox | Producer / consumer peak process bytes | Producer / consumer peak referenced binary bytes |
| --- | ---: | ---: | ---: | ---: |
| json | 255,875 / 3,976 | 0 / 0 | 12,328 / 26,984 | 378,081 / 361,264 |
| etf | 191,649 / 2,993 | 1 / 0 | 17,224 / 26,624 | 296,216 / 345,251 |

Both producer and consumer mailboxes were empty after the final reply. After an
explicit full GC on both processes, referenced binary bytes were zero in both
formats. JSON producer/consumer process memory was 4,208 / 8,912 bytes. ETF
memory was 3,048 / 13,800 bytes. This stop-and-wait fixture exercises delayed
consumption on real sockets. Actual Host API caller ownership, ACK loss,
cancellation and request side effects require the domain regression checks.

### Source identity and checks

| Loaded protocol module | BEAM module MD5 |
| --- | --- |
| HostProtocol | `560f333ee52b7bd2e5686c1636fdbc86` |
| Validation | `b700519ef1bca215da4d8bb37f2f0314` |
| Limits | `dfd5f0071989a3d15ae92a5b113df474` |
| BoundedDecoder | `5d5547ec36559e6d7fe6d9ee68df2446` |

The final run used an isolated `elixirc --warnings-as-errors` compilation of the
current protocol sources. The benchmark passed formatting and exact-file strict
Credo. The report was produced with the reproduction command above and is
available in the task environment at `/tmp/backplane-host-etf-benchmark.json`.
An earlier umbrella-wide Credo invocation reported an out-of-scope arity finding
at `apps/backplane_llama/lib/backplane/audio/http.ex:9`. The exact benchmark
file check completed with no findings. Release and deployment verification
belongs to the migration implementation report.
