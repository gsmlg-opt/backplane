defmodule Backplane.Oauth.Migrations.AddOauthClientIdentifiers do
  @moduledoc false

  defmacro __using__(_args) do
    quote do
      def change do
        alter table(:oauth_clients) do
          add :public_identifier, :text
          add :registration_source, :string, null: false, default: "static"
          add :metadata_revision, :integer, null: false, default: 1
          add :metadata_expires_at, :utc_datetime_usec
          add :metadata_policy, :string
        end

        create unique_index(:oauth_clients, [:public_identifier])

        create constraint(:oauth_clients, :oauth_clients_registration_source,
                 check: """
                 (registration_source = 'static' AND public_identifier IS NULL) OR
                   (registration_source = 'cimd' AND public_identifier IS NOT NULL)
                 """
               )
      end
    end
  end
end
