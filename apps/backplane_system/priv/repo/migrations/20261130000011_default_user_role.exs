defmodule Backplane.Repo.Migrations.DefaultUserRole do
  use Ecto.Migration

  def up do
    execute "LOCK TABLE auth_users IN SHARE ROW EXCLUSIVE MODE"
    execute "DROP TRIGGER invalidate_auth_role ON auth_user_roles"
    execute "DROP TRIGGER invalidate_auth_role ON auth_role_scopes"

    execute """
    INSERT INTO auth_roles (name, label, system, inserted_at, updated_at)
    VALUES ('default_user', 'default user', true, now(), now())
    ON CONFLICT (name) DO UPDATE SET label = EXCLUDED.label, system = true, updated_at = now()
    """

    execute """
    INSERT INTO auth_user_roles (user_id, role_id, inserted_at, updated_at)
    SELECT u.id, r.id, now(), now() FROM auth_users u
    JOIN auth_roles r ON r.name = 'default_user'
    WHERE NOT EXISTS (SELECT 1 FROM auth_user_roles ur WHERE ur.user_id = u.id)
    """

    execute """
    CREATE FUNCTION backplane_ensure_default_user_role() RETURNS trigger LANGUAGE plpgsql AS $$
    DECLARE account_id uuid;
    BEGIN
      IF TG_OP = 'INSERT' THEN
        account_id := NEW.id;
      ELSE
        account_id := OLD.user_id;
      END IF;

      INSERT INTO auth_user_roles (user_id, role_id, inserted_at, updated_at)
      SELECT u.id, r.id, now(), now() FROM auth_users u
      JOIN auth_roles r ON r.name = 'default_user'
      WHERE u.id = account_id
        AND NOT EXISTS (SELECT 1 FROM auth_user_roles ur WHERE ur.user_id = u.id)
      ON CONFLICT (user_id, role_id) DO NOTHING;
      RETURN NULL;
    END $$
    """

    execute """
    CREATE TRIGGER assign_default_user_role AFTER INSERT ON auth_users
    FOR EACH ROW EXECUTE FUNCTION backplane_ensure_default_user_role()
    """

    execute """
    CREATE TRIGGER restore_default_user_role AFTER DELETE ON auth_user_roles
    FOR EACH ROW EXECUTE FUNCTION backplane_ensure_default_user_role()
    """
  end

  def down do
    execute "DROP TRIGGER restore_default_user_role ON auth_user_roles"
    execute "DROP TRIGGER assign_default_user_role ON auth_users"
    execute "DROP FUNCTION backplane_ensure_default_user_role()"

    for table <- [:auth_user_roles, :auth_role_scopes] do
      execute """
      CREATE TRIGGER invalidate_auth_role AFTER UPDATE OR DELETE ON #{table}
      FOR EACH ROW EXECUTE FUNCTION backplane_invalidate_auth_role()
      """
    end
  end
end
