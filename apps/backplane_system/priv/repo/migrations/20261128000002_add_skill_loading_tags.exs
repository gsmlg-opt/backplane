defmodule Backplane.Repo.Migrations.AddSkillLoadingTags do
  use Ecto.Migration

  @key "skills.always_return_tags"

  def up do
    execute("""
    INSERT INTO #{qualified("system_settings")}(key, value, value_type)
    VALUES ('#{@key}', '{"v":null}', 'json') ON CONFLICT (key) DO NOTHING
    """)

    execute("""
    CREATE FUNCTION #{qualified("skill_returns_at_start")}(tags text[], individual boolean, policy jsonb)
    RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
      SELECT CASE WHEN jsonb_typeof(policy->'v') = 'array'
        THEN (policy->'v') ?| coalesce(tags, ARRAY[]::text[])
        ELSE individual
      END
    $$
    """)

    install_trigger_function(true)
  end

  def down do
    install_trigger_function(false)
    execute("DROP FUNCTION #{qualified("skill_returns_at_start")}(text[], boolean, jsonb)")
  end

  defp install_trigger_function(tag_policy?) do
    execute("""
    CREATE OR REPLACE FUNCTION #{qualified("notify_skill_protocol_change")}() RETURNS trigger AS $$
    DECLARE
      field_name text;
      changed boolean := TG_OP <> 'UPDATE';
      old_key text;
      new_key text;
      loading_policy_changed boolean := false;
      old_policy jsonb;
      new_policy jsonb;
      changed_skills text[];
      merged_ids text[];
      requires_reset boolean;
      old_generation uuid;
      new_generation uuid := gen_random_uuid();
      previous_transaction bigint;
      this_transaction bigint := txid_current();
    BEGIN
      IF TG_TABLE_NAME = 'system_settings' AND TG_OP <> 'TRUNCATE' THEN
        IF TG_OP <> 'INSERT' THEN old_key := OLD.key; END IF;
        IF TG_OP <> 'DELETE' THEN new_key := NEW.key; END IF;

        IF old_key IS DISTINCT FROM 'clients.auth_bypass.enabled'
          AND new_key IS DISTINCT FROM 'clients.auth_bypass.enabled' THEN
          #{setting_filter(tag_policy?)}
        END IF;
      END IF;

      IF TG_OP = 'UPDATE' THEN
        FOREACH field_name IN ARRAY TG_ARGV LOOP
          IF to_jsonb(OLD)->field_name IS DISTINCT FROM to_jsonb(NEW)->field_name THEN
            changed := true;
            EXIT;
          END IF;
        END LOOP;
      END IF;

      IF NOT changed THEN RETURN NULL; END IF;

      IF TG_OP <> 'TRUNCATE' THEN
        IF TG_TABLE_NAME = 'skills' THEN
          changed_skills := ARRAY[CASE WHEN TG_OP = 'DELETE' THEN OLD.id ELSE NEW.id END];
        ELSIF TG_TABLE_NAME = 'skill_revisions' THEN
          changed_skills := ARRAY[CASE WHEN TG_OP = 'DELETE' THEN OLD.skill_id ELSE NEW.skill_id END];
        END IF;
      END IF;

      SELECT generation, change_transaction INTO old_generation, previous_transaction
      FROM #{qualified("skill_protocol_state")} WHERE id = 1 FOR UPDATE;

      #{loading_delta(tag_policy?)}

      requires_reset := changed_skills IS NULL OR cardinality(changed_skills) > 512;

      IF previous_transaction = this_transaction THEN
        SELECT ARRAY(
          SELECT DISTINCT skill_id FROM unnest(skill_ids || changed_skills) AS ids(skill_id)
          ORDER BY skill_id
        ), reset OR requires_reset
        INTO merged_ids, requires_reset
        FROM #{qualified("skill_protocol_changes")} WHERE generation = old_generation;

        requires_reset := requires_reset OR cardinality(merged_ids) > 512;
        UPDATE #{qualified("skill_protocol_changes")}
        SET generation = new_generation,
            skill_ids = CASE WHEN requires_reset THEN ARRAY[]::text[] ELSE merged_ids END,
            reset = requires_reset
        WHERE generation = old_generation;
      ELSE
        INSERT INTO #{qualified("skill_protocol_changes")}
          (generation, previous_generation, skill_ids, reset)
        VALUES
          (new_generation, old_generation,
           CASE WHEN requires_reset THEN ARRAY[]::text[] ELSE changed_skills END, requires_reset);

        DELETE FROM #{qualified("skill_protocol_changes")}
        WHERE position IN (
          SELECT position FROM #{qualified("skill_protocol_changes")}
          ORDER BY position DESC OFFSET 256
        );
      END IF;

      UPDATE #{qualified("skill_protocol_state")}
      SET generation = new_generation, change_transaction = this_transaction WHERE id = 1;
      PERFORM pg_notify('backplane_skill_protocol_changed', '');
      RETURN NULL;
    END;
    $$ LANGUAGE plpgsql
    """)
  end

  defp setting_filter(false), do: "RETURN NULL;"

  defp setting_filter(true) do
    """
    IF old_key IS DISTINCT FROM '#{@key}' AND new_key IS DISTINCT FROM '#{@key}' THEN
      RETURN NULL;
    END IF;
    loading_policy_changed := true;
    IF old_key = '#{@key}' THEN old_policy := OLD.value; END IF;
    IF new_key = '#{@key}' THEN new_policy := NEW.value; END IF;
    """
  end

  defp loading_delta(false), do: ""

  defp loading_delta(true) do
    returns_at_start = qualified("skill_returns_at_start")

    """
    IF loading_policy_changed THEN
      changed_skills := ARRAY(
        SELECT id FROM #{qualified("skills")}
        WHERE enabled AND publication_status = 'ready' AND current_revision IS NOT NULL
          AND #{returns_at_start}(tags, always_return, old_policy) IS DISTINCT FROM
              #{returns_at_start}(tags, always_return, new_policy)
        LIMIT 513
      );
      IF cardinality(changed_skills) = 0 THEN RETURN NULL; END IF;
    END IF;
    """
  end

  defp qualified(name) do
    [prefix(), name]
    |> Enum.reject(&is_nil/1)
    |> Enum.map_join(".", fn identifier ->
      ~s("#{identifier |> to_string() |> String.replace("\"", "\"\"")}")
    end)
  end
end
