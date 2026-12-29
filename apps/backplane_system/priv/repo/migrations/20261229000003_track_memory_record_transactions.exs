defmodule Backplane.Repo.Migrations.TrackMemoryRecordTransactions do
  use Ecto.Migration

  def up do
    alter table(:memory_records) do
      add :sync_xid, :bigint, null: false, default: 0
    end

    create index(:memory_records, [:host_id, :sync_xid, :id])

    execute """
    CREATE FUNCTION #{qualified("memory_record_sync_xid")}() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      NEW.sync_xid := pg_current_xact_id()::text::bigint;
      RETURN NEW;
    END;
    $$;
    """

    # Vector backfill is private index maintenance and must not make hosts pull
    # the same record again. Logical changes carry the transaction's full XID.
    execute """
    CREATE TRIGGER memory_record_sync_xid
    BEFORE INSERT OR UPDATE OF
      kind, title, content, subjects, subject_keys, property, tags, confidence,
      status, superseded_by, forgotten_reason, forgotten_at, writer, host_id,
      agent_id, integration, session_id, client_id, source_event_ids,
      request_key, observed_at, updated_at
    ON #{qualified("memory_records")}
    FOR EACH ROW EXECUTE FUNCTION #{qualified("memory_record_sync_xid")}();
    """
  end

  def down do
    execute "DROP TRIGGER memory_record_sync_xid ON #{qualified("memory_records")}"
    execute "DROP FUNCTION #{qualified("memory_record_sync_xid")}()"
    drop index(:memory_records, [:host_id, :sync_xid, :id])

    alter table(:memory_records) do
      remove :sync_xid
    end
  end

  defp qualified(name) do
    [prefix() || "public", name]
    |> Enum.map_join(".", &~s("#{String.replace(&1, "\"", "\"\"")}"))
  end
end
