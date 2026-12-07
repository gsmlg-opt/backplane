# Managed Image MCP

The Image service creates one static image per operation. A submission returns a durable receipt. An authorized client can disconnect, query the receipt later, download the original, and use the asset ID for an edit. Both the legacy MCP endpoint and the stateless modern endpoint use this contract.

## Installation and upgrade

1. Apply the shared Repo migrations, including `20261206000001_create_image_operations_and_assets`. For a packaged gateway, run `bin/backplane migrate`. Restart the gateway to load the worker, routes and managed tool registration.
2. Provide a persistent, private directory writable by the gateway OS user. The default is `images` beneath the platform user-data directory for Backplane. The gateway container declares the volume `/app/.local/share/backplane/images`. Mount a persistent volume there and include it and PostgreSQL in backups. An operator can set an absolute path in `image.storage_dir` through Backplane Settings. To relocate an existing store, stop the gateway, copy the whole directory preserving permissions, update the setting, and restart.
3. The decoder uses Python 3 and Pillow with PNG, JPEG and WebP support. The gateway Docker image installs the system package and exercises all three codecs as its runtime user. For a standalone release, install those codecs on the host and run `python3 -I -B lib/backplane_llama-*/priv/images/preview.py --self-test` from the release directory. `BACKPLANE_IMAGE_PYTHON` can select an interpreter with Pillow installed. The standalone host agent does not execute image jobs.
4. Use a single gateway instance with the local directory. Disk-local files on different hosts are independent. Database deduplication alone does not make a volume accessible on another host.
5. The service reserves the MCP prefix `image`. Move any existing upstream using that prefix to another prefix before enabling the service. The initial full-access switch is off.

## Configure routes and access

In **Llama → Providers**, configure the provider connection, OpenAI API surface, credential reference and outbound proxy. In **Llama → Images**, add an Images route with generation and/or editing enabled, its model policy and optional default model. Use the route's advanced settings for the total request timeout and byte limits. **Edit limits** sets managed queue, concurrency, media and retention budgets.

Platform uses the route's API-key credential. Codex uses the eligible Codex preset, Codex backend base URL and an OpenAI OAuth credential with its configured account. A saved configuration indicates local eligibility. The latest operation status reflects the actual selected backend. Saving configuration and opening these pages send no billable probe. The native HTTP `/v1/images/generations` and `/v1/images/edits` continue to serve the Platform API-key proxy protocol.

Enable **Image** in **MCP → Managed**. Open its settings to bind default generation and edit services separately. A default binding requires a default model. **Pause new operations** also prevents a queued operation from first contacting its provider while admission is paused. Status, cancellation and reads remain available to authorized owners. Disabling the entire service closes these access paths.

The four tool scopes are `image::generate`, `image::edit`, `image::get_result` and `image::cancel`. Binary upload uses `image::upload_asset`. Reading originals, receiving previews and referencing inputs requires `image::read_asset`. A client allowed the complete workflow can use `image::*`. Use an issued DB client or an OAuth access token for the appropriate MCP resource. Named endpoints require the `image` prefix and an allowed image model. Root MCP, named MCP resources, OAuth clients and subjects, and DB client identities have separate ownership. Rotating credentials on the same authorized client preserves access. Development-open access does not establish an image owner.

## Generate, retrieve and edit

MCP clients can use the normal discovery and tool-call methods. The examples give the tool name and its `arguments` object. An explicit `provider/model` pins the provider. A bare model must resolve unambiguously. Omitting the model uses the corresponding managed default.

1. Call `image::generate` with a fresh logical key.

   ```json
   {"prompt":"Draw a watercolor of a heron beside reeds.","idempotency_key":"heron-01","size":"1024x1024"}
   ```

2. Save the returned `operation_id`. Call `image::get_result` with either `{"operation_id":"<operation-id>"}` or `{"idempotency_key":"heron-01"}`. Honor `retry_after_ms` while pending. Use `include_preview: false` to omit inline media.
3. At success, the text receipt and `structuredContent.assets[0]` give the asset ID and original URI. `resources/read` on `backplane-image://assets/<asset-id>/original` or `/preview` returns a MIME type and Base64 blob. For larger originals use an authenticated HTTP download. A protected resource link and a bounded inline image preview are included according to permission and budget.
4. Call `image::edit` with a new key, a prompt and the original asset ID.

   ```json
   {"prompt":"Add snow to the reeds and preserve the heron.","idempotency_key":"heron-snow-01","target_asset_id":"<asset-id>"}
   ```

5. Query the second operation. The output has a new ID. Its receipt records target, ordered references and optional mask. The source remains readable until its expiry.

Generation and editing accept optional `model`, `size`, `quality`, `background`, `output_format`, `client_reference`, and ordered `reference_images` entries of the form `{"asset_id":"<uuid>","role":"style"}` or `"content"`. Input roles accompany their ordered bytes in the upstream request. The adapter maps generation with references to the edit endpoint when supported. Platform masks require a same-size transparent PNG within the backend byte limit. Codex uses its verified static PNG request shape. Unsupported combinations are rejected. No tool accepts a filesystem path, arbitrary URL, account ID, custom headers or an output count.

### Upload an external image

Set `MCP_URL` to the client's root or named MCP URL, for example `http://localhost:4220/endpoints/studio/mcp`. Supply its bearer via your ordinary credential mechanism. A raw, single-image request uses the same MCP audience as the tools.

```sh
curl --fail-with-body --silent --show-error \
  -H "Authorization: Bearer $MCP_TOKEN" -H 'Content-Type: image/png' \
  --data-binary @reference.png "$MCP_URL/images/assets"

curl --fail --silent --show-error \
  -H "Authorization: Bearer $MCP_TOKEN" \
  "$MCP_URL/images/assets/$ASSET_ID" --output original.png
```

Use the upload response's `asset_id` in a tool call. `?variant=preview` retrieves the stored preview. Downloads require current authorization on every request. Both protocol versions advertise resource templates for known asset IDs. The service does not enumerate other owners' assets.

## Receipts, cancellation and failure recovery

The version-1 receipt carries the chosen route, action, status, timestamps, assets, available usage, request ID, cancellation evidence and a structured error when applicable. Usage is null with `usage_source: "unavailable"` when the upstream supplies none. A pre-admission refusal has a null operation ID. A failed or unknown operation has an ID and can still be queried.

| Status | Meaning and next action |
| --- | --- |
| `queued` | Persisted and awaiting execution. A restart can safely resume this work. |
| `submitting` | A worker won the database claim and is preparing the request. |
| `running` | The single local send attempt is authorized. The upstream may have received the request. |
| `cancel_requested` | The request may already have left the gateway. Query again for a result. |
| `cancelled` | The queued or pre-send cancellation prevented the first POST. |
| `succeeded` | Validated original and preview are durably published. |
| `failed` | Inspect the safe error code and `submission_state`. |
| `unknown_outcome` | A send may have occurred without a recoverable result. Query the original operation before deciding whether to authorize another charge. |

Use `image::cancel` with `operation_id`. Queued cancellation and the send transition are mutually exclusive. A repeated cancellation returns the current receipt. A completed result survives a concurrent cancellation. Neither backend provides confirmed remote cancellation in this workflow. For a request already sent, the worker can still collect the paid result until its local deadline.

Image operations have their own persistent IDs. Legacy MCP clients should omit the optional `task` field on `tools/call` and poll `image::get_result`. The gateway rejects `tasks/create` and task-augmented calls for image tools.

Keys are unique per owner across both actions. The normalized request fingerprint detects changed parameters. The first admitted request pins the service, provider, model and connection identity. Retrying the same key retrieves that operation. A new key authorizes a new operation. Conflicts, timeouts, 401s, dropped connections, 5xx responses and restarts never trigger an automatic second image POST or provider fallback.

A worker lease covers the service deadline plus a recovery margin. On an abrupt stop, an in-flight receipt can remain pending until the lease expires. Recovery examines the locally captured original and manifest before assigning a terminal state. An interrupted preview or transaction can be completed from valid local data. A restart cannot reconstruct bytes lost before capture. Preserve the image volume and database together. A transient polling failure is safe to retry.

Defaults are one output, up to five references, four concurrent workers with two per owner, and 64 queued operations. Uploads default to 10 MiB, original outputs to 32 MiB, decoded pixels to 32 million and inline previews/resources to 2 MiB after Base64 encoding. Previews fit within 1024 pixels on the longer side. Original bytes and SHA-256 are preserved. Assets default to 30 days and keys/operation records to 90 days. Asset and receipt expiry timestamps are returned in UTC. Expired assets are inaccessible immediately. Cleanup defers file deletion for inputs referenced by active work.

## Verification

The public transport regression is `apps/backplane_api/test/backplane/api/image_mcp_endpoint_test.exs`. The operation, store and provider tests are in `apps/backplane_llama/test/backplane/llm/images/`. Use a migrated isolated test database and an interpreter containing Pillow. The fixture HTTP provider exercises transport, multipart-independent managed edits, concurrency, authorization and persisted media. Consumer UI integration in Sigma and Synapsis requires separate client-side verification.

### Local acceptance evidence

Implementation started on Backplane `16b404ddacf8405bf7bdd8688d0b93b491deaa1b`. The managed service reuses the native Images service definitions and outbound proxy policy present at this revision. The following checks used isolated PostgreSQL data and controlled upstream responses.

| Area | Observed result |
| --- | --- |
| Root and named MCP | Both protocol versions returned receipts, valid previews and links for generated and edited assets. Downloads and resource reads matched the stored SHA-256. Revoked scopes, changed audiences and other owners lost access. |
| Duplicate and slow submissions | Two separate PostgreSQL sessions competed for the same owner and key. One operation and one HTTP POST resulted. A provider that waited over 30 seconds still allowed the client to receive and poll a queued receipt. |
| Recovery | A second gateway VM read the same completed assets and resumed queued work. Tests recovered a captured original after interrupted publication, and kept a possibly sent request in `unknown_outcome` without another POST. |
| Failure before submission | With the decoder unavailable or the volume unwritable, the worker recorded `not_attempted` and the upstream counted zero POSTs. After repair, a new operation made one POST and produced a readable asset. |
| Backend contracts | Platform API-key and Codex OAuth fixtures checked request paths, credentials, input ordering and error outcomes. The existing native HTTP regression suite exercised the pass-through response and multipart contracts. |
| Usage | When a provider returned malformed image data, the operation receipt and access log retained the numeric usage it supplied. Missing counts remained unavailable. |
| Packaging | In the full Linux arm64 gateway image, one non-root release container published a transparent PNG and another recovered its original and preview on the same volume. Linux amd64 runtime-stage codec and volume checks also passed under QEMU. |
| Admin | Desktop and mobile browser checks exercised default-service and limit dialogs, keyboard focus and persisted settings. |

The final focused run passed 464 ExUnit tests across seven applications on Elixir 1.19.5 and OTP 28.5.0.5. The four offline smoke-client tests and nine CI workflow tests also passed. The gateway passed compilation with warnings treated as errors, formatting, strict Credo, Dialyzer and production release asset checks.

Real Platform and real Codex generation and editing remain independently unverified. The live check below requires an operator-selected test identity, model and budget.

### Account-backed verification

Run the live smoke separately for each backend with an explicitly budgeted account, using the Python interpreter with Pillow. Supply `BACKPLANE_IMAGE_SMOKE_TOKEN` securely. The other required variables are shown below. Use an exact deployed SHA, a qualified test model and a stable run ID. The operation-count budget permits one generation and one edit. Actual provider prices or subscription quotas are independent.

```sh
export BACKPLANE_IMAGE_SMOKE_URL='https://your-gateway.example/endpoints/studio/mcp'
export BACKPLANE_IMAGE_SMOKE_BACKEND='platform'
export BACKPLANE_IMAGE_SMOKE_MODEL='your-platform-provider/gpt-image-1'
export BACKPLANE_IMAGE_SMOKE_MAX_OPERATIONS='2'
export BACKPLANE_IMAGE_SMOKE_RUN_ID='acceptance-platform-01'
export BACKPLANE_IMAGE_SMOKE_SHA='<40-hex deployed commit>'
python3 scripts/image_mcp_smoke.py --execute
```

Use `codex`, the matching qualified model and a separate run ID for Codex. The runner verifies both artifacts, repeated lookups, actual backend, digest, MIME and dimensions, and prints a safe JSON report. To resume the same logical test, keep the same identity, URL, run ID and parameters during key retention. Platform and Codex each require their own successful account-backed report.

The Codex protocol reference for these fixtures is [the pinned ImagesClient](https://github.com/openai/codex/blob/0c28cdec2bf05c19938a6fe58a251d1cfc1b4eb2/codex-rs/codex-api/src/endpoint/images.rs). Platform edit inputs follow the [Images edit API](https://developers.openai.com/api/reference/resources/images/methods/edit).
