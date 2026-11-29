defmodule BackplaneAuth.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    if Application.get_env(:backplane_auth, :require_identity_cutover, false) and
         !Backplane.Auth.IdentityMigration.ready?() do
      raise "Run the trusted-host auth.preflight and identity cutover before starting the gateway"
    end

    # Backplane.Oauth.Cache is supervised by the :backplane_oauth application itself.
    Supervisor.start_link([], strategy: :one_for_one, name: BackplaneAuth.Supervisor)
  end
end
