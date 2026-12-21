# Plugin composition and Skill upgrades

## Review and save

1. In **Skills → Browse**, open the Skill and select a packaged revision. The totals count distinct plugins, releases and builds. Each row is one package path, so a single build can have several rows. The marketplace status uses the same ranking as distribution. A desired target and a reported installation describe different states.
2. Open the linked release in **Plugins → Catalog**. Its build history records the package path, exact Skill ID, revision and input archive digest where known. A package discovered without a verified pin does not imply a relationship to a same-named Skill.
3. Open **Plugins → Craft → New version** for the local plugin. Choose the base release and build before editing. Changing the base resets the form. When more than one build produced the same release, explicitly select one. The editor never combines their inputs.
4. Keep the selected copies, check **Update** on the paths to replace, or clear a selection to remove it. A new selection uses the revision displayed when selected. The page refresh control retains selected targets. Saving verifies the exact revision again. When a source disappears, keep or remove its existing package copy. A new or upgraded copy requires an available source.
5. **Compare** prepares the package without saving or executing any of its contents. It lists the first 100 changed paths, permission changes and SHA-256 digests. Text comparisons are limited to 4 KiB and 100 lines per side. Binary files, larger texts and sensitive configuration use digests. Leave the MCP replacement field empty to preserve custom declarations. A replacement is a complete custom MCP document.
6. **Create candidate** stores or reuses the release. Marketplaces following **Latest (automatic)** immediately use a newly created release. To test before distribution, fix the current version in **Plugins → Marketplace** first. Saving a candidate leaves fixed selections, global channels and managed targets untouched.

Direct selections follow the current eligible Skill independently of packaged copies. They describe desired host state. Downloads without host reports and unverified historical origins have unknown coverage. A package digest identifies bytes. It cannot establish the origin of individual inputs, authorization, publication or installation.

## Deployment and historical scan

Apply the additive migration `20261219110300_record_plugin_builds` before starting new writers. Drain earlier writers before the final scan. New compositions and imports write the release, build and inputs in one transaction. Build identity includes the base and selected pins. Repeating a request reuses the same build. Reusing an artifact with different verified inputs records a separate build. Skill deletion leaves these records intact. Deleting an upstream still follows its existing release cascade.

Capture release counts, artifact digests, channels and marketplace entries before the scan. From an application console with database and Skill blob access, run one page at a time.

```elixir
page = Backplane.Plugins.Builds.backfill(limit: 20)
```

Persist the returned cursor after each completed page. Continue while the cursor is present.

```elixir
page = Backplane.Plugins.Builds.backfill(limit: 20, after: page.cursor)
```

Each call reads up to 100 releases, one artifact at a time. The cursor orders release UUIDs. The report counts releases with verified or empty inputs in `recorded`, releases containing any unverified input in `unknown`, and unreadable or failed records in `failed`. A fresh run from the beginning retries failures and catches releases inserted before an earlier cursor. Completed originals are skipped. The scan never modifies release bytes, digests, provenance, channels or market pins. Compare those values with the pre-scan snapshot.

Historical pins require both an explicit prior claim and matching revision files and modes. A missing source, conflicting claim or mismatch leaves the origin unverified. A package with only embedded files is labeled **Found in package**. Neither category participates in exact reverse lookups. Check blob access and the integrity of the affected release when a scan fails. This read-only query identifies releases still awaiting their original build.

```sql
SELECT r.id, r.artifact_digest
FROM plugin_releases AS r
WHERE NOT EXISTS (
  SELECT 1 FROM plugin_builds AS b
  WHERE b.release_id = r.id AND b.original
)
ORDER BY r.id
LIMIT 100;
```

To pause, stop requesting the next page. To roll back the application, drain writes and keep the new tables and existing release data. Earlier writers cannot capture new build evidence. Resume from the beginning after upgrading them again. Marketplace rollback remains a separate explicit pin change to a retained, available release.
