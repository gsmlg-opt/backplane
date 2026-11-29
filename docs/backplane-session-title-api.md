# Session title API

Sigma and Synapsis can ask Backplane to name a new conversation after its first eligible user message has been saved. Backplane returns a candidate. The application that owns the session decides whether the candidate still applies.

## Configuration

Open **Llama → Session Titles** at `/llama/titles` and choose **Add**. A new policy defaults to `gpt-6-luna` on OpenAI Responses HTTP. If the bare public ID cannot run on this transport and exactly one eligible provider offers the same model, the form selects its explicit `provider/gpt-6-luna` ID. You can select another registered model or routing alias.

The three supported native HTTP protocols are OpenAI Responses, OpenAI Chat Completions and Anthropic Messages. Configure an enabled model surface on a direct provider with an API-key credential. Codex, Google, Host Agent and streaming-only transports are ineligible. Saving a policy validates local configuration. The enable/disable button controls availability. The first inference occurs on an authorized title request.

The title prompt accepts the literal placeholders `{{language}}` and `{{max_length}}`. Backplane sends the user text separately from these instructions. Default limits are 60 graphemes, 256 output tokens, a 10-second deadline and 8 simultaneous requests. The configurable maxima are 80 graphemes, 1,024 tokens, 15 seconds and 32 requests.

In each agent's settings, enable session titles and select its Backplane connection. Set the endpoint name when using a named endpoint. The agent obtains the LLM credential for the selected connection at request time.

## Request

Send a JSON object with `Content-Type: application/json` to one of these paths.

| Path | Authorization |
| --- | --- |
| `POST /api/llm/titles` | Existing main LLM resource policy and `llm::invoke` |
| `POST /endpoints/:name/api/llm/titles` | Enabled named LLM resource, the matching audience, eligible client, `llm::invoke`, and the policy's public model ID on the endpoint allowlist |

```json
{
  "input": "Repair session export after restart",
  "generation_id": "a9dda99c-bc46-4630-b224-ac72f450c10a",
  "language": "auto",
  "max_length": 40
}
```

`input` and `generation_id` are required. Supply a nonblank UTF-8 string up to 6,000 graphemes and 24 KiB, and a UUID for this attempt. The HTTP body limit is 32 KiB. Optional `language` accepts `auto` or a language tag up to 64 ASCII bytes. Optional `max_length` must be a positive integer within the configured limit. Additional request fields receive a validation error.

## Response

A successful request returns HTTP 200.

```json
{
  "title": "Repair session export",
  "generation_id": "a9dda99c-bc46-4630-b224-ac72f450c10a",
  "request_id": "GOyBNklfcu8B7ycAAHwB",
  "policy_version": "1f5d9f5b-a40a-44e7-ac74-42ca806f2d20"
}
```

Backplane normalizes the candidate to NFC and limits its displayed length in graphemes. Clients match the echoed generation ID and treat the request ID and policy version as opaque strings. Each POST can incur one model charge. Reusing the generation ID does not deduplicate requests.

| HTTP status | Meaning |
| --- | --- |
| 400 / 413 / 415 | Invalid fields or JSON, size limit exceeded, or unsupported content type |
| 401 / 403 | Credential, audience, client, scope, or model policy rejected the request |
| 404 | Named LLM endpoint unavailable, or the server lacks the title route |
| 429 | Concurrency or provider rate limit reached |
| 502 | Provider failed or returned an unusable title |
| 503 | Title policy unconfigured or disabled, or the native target or credential unavailable |
| 504 | Title deadline expired |

Title errors carry `error.code`, `error.message` and `request_id`. Authentication failures can use the existing LLM resource error envelope. Clients keep the current title on failure and send at most one automatic request per session.

## Client and logging behavior

A client sends at most 2,000 graphemes and 8 KiB of the first eligible user text, observes a 20-second deadline and caps the response at 8 KiB. Session history, tool output and attachments are excluded. Title requests run independently of the conversation. A later manual rename, deletion or identity change invalidates an outstanding candidate. Historical sessions retain their previous title state. Synapsis treats imported titles as protected history, including imports at the 500-message limit.

Access records use the operation `titles.generate`. They carry correlation IDs, the policy version, route, outcome, actual upstream attempt count, and available provider usage. Title text and source text are excluded from payload logging.
