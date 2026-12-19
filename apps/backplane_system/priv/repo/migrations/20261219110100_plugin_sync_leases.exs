defmodule Backplane.Repo.Migrations.PluginSyncLeases do
  use Ecto.Migration

  def up do
    alter table(:plugin_sources) do
      add(:config_version, :bigint, null: false, default: 1)
      add(:sync_paused, :boolean, null: false, default: false)
      add(:repository_credentials, :map, null: false, default: %{})
      add(:next_retry_at, :utc_datetime_usec)
      add(:failure_count, :integer, null: false, default: 0)
    end

    create table(:plugin_sync_runs, primary_key: false) do
      add(:id, :uuid, primary_key: true)

      add(:source_id, references(:plugin_sources, type: :uuid, on_delete: :delete_all),
        null: false
      )

      add(:config_version, :bigint, null: false)
      add(:owner, :text, null: false)
      add(:trigger, :text, null: false)
      add(:status, :text, null: false)
      add(:started_at, :utc_datetime_usec, null: false)
      add(:lease_until, :utc_datetime_usec, null: false)
      add(:finished_at, :utc_datetime_usec)
      add(:reason, :text)
    end

    create(unique_index(:plugin_sync_runs, [:source_id], where: "status = 'running'"))
    create(index(:plugin_sync_runs, [:source_id, :started_at]))

    create table(:plugin_sync_inputs, primary_key: false) do
      add(:source_id, references(:plugin_sources, type: :uuid, on_delete: :delete_all),
        primary_key: true
      )

      add(:identity, :text, primary_key: true)
      add(:input_digest, :binary, null: false)

      add(:release_id, references(:plugin_releases, type: :uuid, on_delete: :delete_all),
        null: false
      )
    end

    create(index(:plugin_sync_inputs, [:release_id]))

    # All configuration writers participate, including bulk and out-of-band updates.
    # A disable/re-enable cycle must invalidate an in-flight snapshot even when its
    # final settings are identical. Heartbeats and diagnostic writes never bump it.
    execute("""
    CREATE FUNCTION #{qualified("plugin_sync_config_changed")}() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      IF ROW(NEW.name, NEW.url, NEW.ref, NEW.path, NEW.kind, NEW.credential_name,
             NEW.repository_credentials, NEW.outbound_proxy_id, NEW.auto_publish,
             NEW.enabled, NEW.sync_paused, NEW.priority, NEW.interval_seconds)
         IS DISTINCT FROM
         ROW(OLD.name, OLD.url, OLD.ref, OLD.path, OLD.kind, OLD.credential_name,
             OLD.repository_credentials, OLD.outbound_proxy_id, OLD.auto_publish,
             OLD.enabled, OLD.sync_paused, OLD.priority, OLD.interval_seconds) THEN
        NEW.config_version := OLD.config_version + 1;
        NEW.next_retry_at := NULL;
        NEW.failure_count := 0;
        UPDATE #{qualified("plugin_sync_runs")} SET status = 'superseded',
               reason = 'source_changed', finished_at = clock_timestamp() AT TIME ZONE 'UTC'
         WHERE source_id = OLD.id AND status = 'running';
      END IF;
      RETURN NEW;
    END;
    $$
    """)

    execute("""
    CREATE TRIGGER plugin_sync_config_changed BEFORE UPDATE ON #{qualified("plugin_sources")}
    FOR EACH ROW EXECUTE FUNCTION #{qualified("plugin_sync_config_changed")}()
    """)
  end

  def down do
    execute("DROP TRIGGER plugin_sync_config_changed ON #{qualified("plugin_sources")}")
    execute("DROP FUNCTION #{qualified("plugin_sync_config_changed")}()")
    drop(table(:plugin_sync_inputs))
    drop(table(:plugin_sync_runs))

    alter table(:plugin_sources) do
      remove(:failure_count)
      remove(:next_retry_at)
      remove(:repository_credentials)
      remove(:sync_paused)
      remove(:config_version)
    end
  end

  defp qualified(name) do
    [prefix(), name]
    |> Enum.reject(&is_nil/1)
    |> Enum.map_join(".", fn identifier ->
      ~s("#{identifier |> to_string() |> String.replace("\"", "\"\"")}")
    end)
  end
end
