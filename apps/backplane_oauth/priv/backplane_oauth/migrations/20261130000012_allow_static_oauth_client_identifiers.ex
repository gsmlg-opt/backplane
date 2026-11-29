defmodule Backplane.Oauth.Migrations.AllowStaticOauthClientIdentifiers do
  @moduledoc false

  defmacro __using__(_args) do
    quote do
      def up do
        drop constraint(:oauth_clients, :oauth_clients_registration_source)

        create constraint(:oauth_clients, :oauth_clients_registration_source,
                 check: """
                 (registration_source = 'static' AND
                   (public_identifier IS NULL OR
                     (public_identifier ~ '^[A-Za-z0-9][-A-Za-z0-9._~]{0,127}$'
                      AND public_identifier !~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$')))
                   OR (registration_source = 'cimd' AND public_identifier IS NOT NULL)
                 """
               )
      end

      def down do
        drop constraint(:oauth_clients, :oauth_clients_registration_source)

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
