# Client model catalogs

Open **Llama → Model Catalog** at `/llama/model-catalog` to manage three independent
model lists. The existing Codex selection is preserved on upgrade. Sigma and
Synapsis start with empty lists. Publish their selections before switching clients
to the new API.

| Client | Discovery request | Native model protocol |
| --- | --- | --- |
| Codex | `GET /v1/model-catalog/codex` | OpenAI Responses |
| Sigma | `GET /v1/model-catalog/sigma` | OpenAI Responses |
| Sigma with an Anthropic connection | `GET /v1/model-catalog/sigma?protocol=anthropic_messages` | Anthropic Messages |
| Synapsis | `GET /v1/model-catalog/synapsis` | OpenAI Responses |

The requests use the same resource policy and `llm::models` scope as
`GET /v1/models`. The old `GET /v1/codex/models` path returns the same response as
the Codex catalog. Generic OpenAI discovery still returns `data`, and named endpoints
continue to use their restricted `/endpoints/{name}/v1/models` listing. A catalog
controls discovery. Invocation still requires a working route and the applicable
invocation permissions.

All three catalogs use Codex `ModelsResponse`. This abbreviated example uses an
existing Backplane model alias. Clients send the exact `slug` in model requests.

```json
{
  "models": [
    {
      "slug": "deepseek-flash",
      "display_name": "DeepSeek Flash",
      "description": null,
      "input_modalities": ["text", "image"],
      "supported_reasoning_levels": [{"effort": "high", "description": "High"}],
      "default_reasoning_level": "high",
      "shell_type": "unified_exec",
      "visibility": "list",
      "supported_in_api": true,
      "priority": 30,
      "context_window": 131072
    }
  ]
}
```

## Configure a catalog

1. Configure a provider and its model in **Llama → LLM**, or use an existing model
   alias. The target must support the client's native protocol.
2. Choose a client tab, open **Add model**, and pick a route. The form fills in
   the model name, context window, input types and reasoning settings from the
   route where available. Lower priority numbers appear first, followed by model ID.
3. Edit the defaults as needed. A default reasoning effort must be one of the
   listed values. Saving enables a new model immediately. The row actions let you
   edit its settings, hide or republish it, copy it, or remove it from the catalog.
4. Check **Preview JSON** before connecting a client. It shows each protocol's
   published response. Hidden models and routes that become unavailable remain
   saved and are omitted from discovery. An empty catalog returns `{"models":[]}`.

The Codex tab also supports importing and refreshing an OpenAI Codex provider.
The original upstream descriptor is stored with its public slug. Refresh updates
the provider snapshot and keeps local edits, unknown upstream fields still present
in the snapshot, and the enabled state. A failed refresh retains saved entries.

## Copy, export and import

- Copy a row to prefill an editable form. To make a second entry in the same list,
  choose a different routable ID. For a batch, select rows across pages and use
  **Copy selected to another catalog**. Copies of Codex provider snapshots use
  the full `provider/model` route so they keep working after the source entry
  is hidden or removed. Review the destination IDs before saving.
- **Export** downloads the selected models or all saved models if nothing is
  selected. The file uses the same `models` envelope and includes saved hidden
  entries. It carries model descriptors only. It does not configure providers,
  aliases, credentials, or the original enabled state.
- **Import JSON** accepts a file up to 4 MiB or pasted JSON. The minimum entry is
  `{"slug":"provider/model"}`. A route must exist on the destination. Backplane
  preserves additional descriptor fields. Review lists new and existing IDs.
  Existing IDs are skipped. New entries are enabled together upon confirmation.
  Repeated IDs in one file, malformed entries, incompatible routes and conflicting
  concurrent additions prevent a partial write.

## Sigma and Synapsis

Sigma's **Backplane** connection uses its configured LLM base URL. Open
**Settings → Models**, use **Discover candidates**, then **Add selected** to
import the preselected new models. Synapsis uses the Backplane preset or shared
connection. Use **Discover Models** and **Import All** under **Settings → Models**.
Both clients keep existing local model settings and do not retry an empty or
failed catalog request against the general model list.

## Codex configuration

Enable model discovery in Codex and point it at the published catalog.

```toml
model = "gpt-6.1-sol"
model_provider = "backplane"

[model_providers.backplane]
name = "Backplane"
base_url = "https://backplane.gsmlg.net/v1"
model_catalog_url = "https://backplane.gsmlg.net/v1/model-catalog/codex"
env_key = "BP_TOKEN"
wire_api = "responses"
requires_openai_auth = false

[features]
api_key_model_discovery = true
```

`api_key_model_discovery` is a Codex-side setting. Backplane cannot enable it
inside an externally started Codex app-server.
