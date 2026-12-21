# Marketplace publication

Open **Plugins → Marketplace → Configure**. New selections default to **Latest (automatic)**. Once selected, a plugin tracks its most recently imported immutable release, including candidates, without another marketplace publication. Import order, not the version string, determines the latest release. Reusing an existing release does not advance it. To keep a plugin at one release, choose that version instead.

Migration `20261221000000` switches all existing selections in the built-in `backplane` marketplace to automatic, including older pins. Review the effective versions before reopening traffic and reselect any required fixed versions. Custom marketplaces retain their existing pins. Explicit `release_ids` still select fixed releases. Neither policy updates existing client installations.

Changing a checkbox or version updates the preview before publication. Search and pagination preserve pending edits. The header checkbox affects only plugins with versions on the current page.

A release can be active here while unpublished globally. The marketplace uses its own pins. The global registry continues to use published releases and channels. Unchecking all eligible plugins publishes an empty catalog. Disabled pins remain visible in a separate read-only section and may become active again when re-enabled.

## Reading the preview

The resolver groups by the name in each **selected release manifest**. Names can change between releases of a single plugin. Disabled plugins and disabled sources cannot win. Of the remaining pins, the lowest priority number wins, with 100 for local releases. Ties prefer local releases and then ascending plugin identity. All other eligible pins remain on standby. Preview, catalog, resolution, artifact delivery and Git use the same ordering. An exact ID or digest filter cannot promote a standby release.

The preview lists additions, removals, source switches, version changes and policy changes, even if the effective version stays the same. Compare versions and digest prefixes directly. Publishing an earlier release uses the same selection flow. Recorded assignments indicate known targets, without claiming what is running on them.

A source priority change can switch the winner in several markets. Disabling a source disables all its members. Re-enabling it permits syncing again, but individual plugins still require enabling. Deleting a source removes its releases and pins. The default **Delete only** leaves client copies in place. Choose **Delete and revoke** to queue disable requests for recorded managed assignments. External copies and active sessions may remain.

## Concurrent edits

Editors record original and proposed policies and effective release IDs for changed plugins. Submission locks affected sources, plugins, markets and assignments in that order, then compares the affected selection, priorities, eligibility and winners. A new import that changes an affected automatic selection requires a fresh preview. An empty publication and full replacements check the entire market. Unrelated edits merge without overwriting each other.

A conflict leaves the form intact and shows current pins. **Refresh and reapply my edits** loads current choices and replays only pending changes. Check the resulting preview, especially if a selected release was removed or disabled, before publishing again. To start over, cancel and reopen the editor.

The server holds the comparison data. Clients submit choices rather than a trusted baseline. Public descriptors omit disabled and standby pins, assignment details and internal comparison data.
