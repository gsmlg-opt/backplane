# Backplane plugin registry

`Backplane.Plugins` owns publication and distribution; the protocol app validates
packages and the runtime executes consumer components. Import and synchronization
never start plugin MCP servers or modify the gateway's tool registry.

`import_files/2` and `import_archive/2` create candidates. Files are validated and
canonically archived; releases keep the original manifest bytes, optional upstream
version, SHA-256 artifact digest, and source commit. Published artifact content is
never replaced. `publish_release/2` marks a release published and changes a named
channel, defaulting to `stable`. Explicit old releases remain resolvable after an
upgrade while the plugin is enabled. `catalog/1`, `resolve/3`, and
`artifact_by_digest/1` expose published content from enabled plugins. IDs are UUID strings; descriptors include `plugin_id`, `release_id`,
`artifact_digest`, `artifact_url`, `manifest`, `source_commit` and diagnostics.

During native MCP import a stdio `cwd` of `.` becomes `${PLUGIN_ROOT}`.
The portable server keeps its command, arguments or HTTP endpoint. Display
metadata stays in the native declaration. For remote OAuth servers the portable
manifest records requirements by server name in
`extensions["org.gsmlg.backplane"]["mcpOAuth"]`, including any declared
`scopes` and `oauth_resource`. The host supplies the bearer binding for that
server. The provider verifies the token and its grants. Unsupported runtime or
authentication fields produce component diagnostics.

Native Codex skills are projected into `skills/<declared-name>/SKILL.md`.
The importer copies a relocated skill's resources and modes with the skill.
It preserves the body and invocation controls, converts structured metadata
values to JSON strings, and joins list-valued tool restrictions only when
each item is one unambiguous token. An overwritten native document is kept
under `.backplane/native/` at its original relative path.
`extensions["org.backplane.native-skills"]` records the source and portable
paths, digests, and converted metadata keys. The protocol loader verifies
these records before hiding an original alias. Unsupported fields and
identity collisions produce skill-specific diagnostics. Reimporting the same
upstream commit can produce a new immutable artifact with its own digest.

`compose/4` accepts a manifest, exact `%{skill_id: ..., revision: ..., name: ...}`
selections, additional files, and import attributes. It copies every file from the
selected immutable skill archives. It never follows a moving skill revision.

Sources store an HTTPS Git repository URL, `ref`, `path`, `kind` (`plugin` or
`marketplace`), optional vault `credential_name`, `auto_publish`, `enabled`, and
`interval_seconds`. `sync_source/2` resolves one Git commit before reading files.
Every sync processes the whole marketplace index, including new entries. Local
packages use that index commit and remote entries resolve their own commits. Each release records
both the catalog commit and plugin origin. Failed entries retain diagnostics and
leave old published releases available. Sources preserve their last successful
sync time when attempts fail or are partial. Disabling a source disables its Catalog
plugins. Deleting it removes its plugins and their registry records. Both operations
can finish while Git is fetching. Before writing any fetched releases, a sync checks
that the source still exists, is enabled, and has not changed since the fetch began.
Scheduled work runs every thirty seconds and
respects each source's interval, which is at least one hour; disable it with
`config :backplane_plugins, :sync_enabled, false` for tests. Manual and scheduled
syncs serialize on the source ID.

Installation records separate desired release/enabled state from actual release,
actual enabled state, component status, and report time. A failed report that omits
the actual release retains the previous actual release. Reports retain only known
component status values; raw provider errors and credential-bearing payloads are
not persisted. Client activation and authentication remain consumer responsibilities.

`Backplane.Plugins.Codex.snapshot/1` returns a Codex native marketplace file map;
`export/2` writes it to a new local directory. Every selected release file is copied
unchanged beneath `plugins/<plugin UUID>/`; IDs and artifact hashes live in
`.agents/plugins/backplane-releases.json`, outside `plugin.json`. The marketplace
uses `{source: "local", path: "./plugins/..."}` entries, checked against Codex
`rust-v0.163.0`'s `core-plugins/src/marketplace.rs`. `publish_git/2` is an explicit
side-effecting operation: clone the configured HTTPS Git repository/branch, use its vault
credential, replace the previous managed snapshot, commit and push. Export alone
never pushes. This does not prove Codex has installed or activated an update.

Publishing and source synchronization accept HTTPS Git hosts such as GitHub,
GitLab, and Gitea, including nested group paths and non-default ports, without URL
userinfo, query, or fragment. Vault credentials use the `api_key` contract: HTTP
Basic with metadata `git_username` (default `x-access-token`; GitLab commonly uses
`oauth2`) as username and the stored token as password. The target must support
this method; live GitLab and Gitea authentication has not been verified. The
authorization header matches only the selected target URL. Publishing always
disables HTTP redirects. Synchronization disables them while a credential is
attached, so the token is not forwarded to another origin. SSH and local targets
are unsupported except for explicit local test fixtures.

Source snapshots use Git with hooks disabled and never check out source content.
Regular Git files are supported. Symlinks and submodules are omitted and never
followed, so the remaining package can still import. Local repository
URLs are supported only through the explicit `allow_local: true` test option.

The admin offers four Plugins menus. Plugin tables default to 20 rows per page and use the shared admin page size selector. The Catalog header checkbox selects or clears the current page. The marketplace configuration header checkbox selects or clears eligible plugins across all pages. Both tables retain selections when changing pages.

- **Marketplace** (`/plugins/marketplace`) lists the plugins, versions and sources published by the built-in `backplane` marketplace. **Connect a client** shows the shared read-only Git URL and client setup instructions. **Configure marketplace** opens its dedicated checkbox table with every local plugin and its current selection. Saving publishes the checked versions, including candidates, through the marketplace endpoints. Global channel assignments and the marketplace's exact release choices are independent.
- **Catalog** (`/plugins`) lists plugin names alongside their upstream source name or local publisher. Select rows to enable or disable plugins in bulk. Disabling hides them from the global registry and all marketplaces. Enabling restores access through their existing channels and marketplace pins. The detail page shows package contents and metadata for the stable release, or the latest import if there is no stable release. Opening a plugin from Marketplace shows the release pinned there.
- **Craft** (`/plugins/craft`) opens a dedicated creation page from **Add**. Check skills by name to pin their current revisions, optionally include hosted MCP endpoints, or import a complete archive. New plugins use the local publisher `local` automatically. **New version** starts with the package and skill pins from the release selected when the form opened. Saving creates a candidate. To upgrade a marketplace, select that candidate on the marketplace edit page and publish the change.
- **Upstreams** (`/plugins/upstreams`) synchronizes an entire external marketplace or a standalone plugin repository. The built-in OpenAI and Cursor sources can each be configured and synchronized in one action.

The public API serves one read-only Git repository at `/marketplaces/<slug>`.
Codex reads `.agents/plugins/marketplace.json`. Claude Code reads
`.claude-plugin/marketplace.json`, Cursor reads `.cursor-plugin/marketplace.json`,
Grok Build reads `.grok-plugin/marketplace.json`, agy reads
`.agy-plugin/marketplace.json`, Sigma reads `.sigma-plugin/marketplace.json`, and
Synapsis reads `.synapsis-plugin/marketplace.json`. Each index points to packages
from the same marketplace pins. Older `*.git` URLs redirect to this repository.
agy plugin manifests are `.antigravity-plugin/plugin.json`.
Codex interprets its own extensions; only the sample skill and stdio MCP behavior
are verified with Codex 0.163.0. Original metadata and diagnostics remain viewable as JSON.
Original executable file permissions are retained in artifacts and exports.
Native Codex entries keep the original manifest name (Codex requires equality).
An export with equal names from different publishers returns
`:duplicate_codex_plugin_name`; select a channel or pass `plugin_ids: [id, ...]`
to choose an explicit scope. All original identities remain independent in the registry.

Marketplace parsing isolates malformed entries: each gets an index-based safe
diagnostic while valid entries continue. Invalid top-level documents leave the
last successful source commit and releases intact. Local `.` and `./` paths mean
the repository root; only actual traversal segments are rejected, so names such
as `foo..bar` are supported. A marketplace reads its index first, then fetches the referenced package
subtrees at the pinned commit. An unsupported file inside a package produces a
diagnostic for that entry. Files outside the indexed package roots are skipped.
