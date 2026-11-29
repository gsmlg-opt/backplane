defmodule Backplane.Oauth.Migrations.AddOauthRefreshFamilies do
  @moduledoc false

  defmacro __using__(_args) do
    quote do
      def change do
        create table(:oauth_refresh_families, primary_key: false) do
          add :id, :uuid, primary_key: true
          add :client_id, references(:oauth_clients, type: :uuid, on_delete: :nilify_all)
          add :sub, :string
          add :generation, :integer, null: false, default: 0
          add :expires_at, :utc_datetime_usec, null: false
          add :idle_expires_at, :utc_datetime_usec, null: false
          add :revoked_at, :utc_datetime_usec
          timestamps(type: :utc_datetime_usec)
        end

        create index(:oauth_refresh_families, [:client_id, :sub])

        alter table(:oauth_tokens) do
          add :family_id, references(:oauth_refresh_families, type: :uuid, on_delete: :delete_all)
          add :generation, :integer
          add :authenticated_at, :utc_datetime_usec
          add :authentication_methods, {:array, :string}
        end

        create unique_index(:oauth_tokens, [:family_id, :generation],
                 where: "family_id IS NOT NULL"
               )

        create constraint(:oauth_tokens, :oauth_tokens_family_generation,
                 check: """
                 (family_id IS NULL AND generation IS NULL) OR
                   (family_id IS NOT NULL AND generation IS NOT NULL AND generation >= 0)
                 """
               )
      end
    end
  end
end
