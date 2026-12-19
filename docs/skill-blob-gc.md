# Skill archive collection

Skill deletion, replacement and failed publication can leave bytes on disk. Published historical revisions remain readable until their skill is deleted. Only a manual collection pass can reclaim unreferenced objects. There is no scheduled job.

## Rollout and preview

1. Back up PostgreSQL and the archive root together. Apply migration `20261219110200` before deploying the new writers. It adds the first-observation table and an index on `skills.archive_ref`.
2. Drain old writers before resuming writes with the new version. Include source sync, import, backfill, admin and CLI processes on all nodes. Old binaries use incompatible locks and may remove files immediately.
3. Run `mix backplane.skills.blob_gc` with the application's normal database and settings. The preview reads the configured `skills.blob.local_root`. It never writes marks, restores files or removes anything. Review the absolute root, unreferenced candidate count and bytes, per-reason skip counts, errors and quarantine recovery entries.
4. Confirm that the root belongs exclusively to this database, all publishers see the same store and all use the new locking protocol. Require a trusted, stable mount with POSIX atomic rename and open-file semantics. Keep the root and its `sha256` and `.quarantine` directories on one filesystem. Leave collection disabled for shared stores used by different databases, uncertain topology or mixed writer versions. The flags below are explicit operator attestations.

## Applying a pass

After operational approval, replace the example root with the exact absolute path from preview.

```sh
mix backplane.skills.blob_gc --apply --confirm-root /var/lib/backplane/skills_blobs \
  --exclusive-store --writers-upgraded --grace-seconds 86400
```

The default grace is 86,400 seconds. Choose a positive duration that covers operational delays and backups. Keep it consistent across runs. The first applied pass marks unreferenced objects. Run the same command again after the grace period to reclaim eligible bytes. A preview never advances that clock. A missing confirmation or an enclosing transaction forces preview. The task exits with an error on an incomplete apply or reported errors.

PostgreSQL transaction locks protect a digest through the outermost reference commit or rollback. They cover all stores using that database since references contain only the digest. An in-flight writer causes collection to skip that digest as busy. First-observation timestamps are scoped by path, device and directory inode. Each write cancels any old mark for its digest. Each pass checks both `skills.archive_ref` and `skill_revisions.blob_ref` under the same lock. Filesystem timestamps play no role. Readers open a file descriptor before returning a stream, so an active read survives removal of its path.

## Recovery and rollback

An eligible file is verified and moved under lock to `.quarantine/<digest>.tar.gz.<uuid>`. Only that unique path can be unlinked after the mark deletion commits. A crash before the move leaves the original in place. After an interrupted move, preview reports the recovery action. A confirmed rerun restores a verified object if the canonical file is missing, then subjects it to normal eligibility checks. If another publisher recreated the file, recovery verifies both copies before removing the duplicate. Investigate checksum errors, unexpected file types, temporary files or unrecognized names manually. Pause writers before any manual filesystem repair.

To roll back, stop collection, reconcile any quarantine entries, drain new writers, then revert the application. The additive schema may remain in place. Rolling the migration back clears observation history and the lookup index. Restart the full grace period after any older writer ran by clearing the marks during a maintenance window before re-enabling collection. A rollback cannot restore reclaimed bytes. Recover those from the matching backup if needed.
