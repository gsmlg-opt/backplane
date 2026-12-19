defmodule Backplane.Api.MarketplaceAuthorization do
  @moduledoc "Shared request and pre-delivery authorization for marketplace reads."
  use Plug.Builder

  # Git upload-pack is a POST, so marketplace anonymous reads include that method.
  plug Backplane.Auth.ResourceAuthPlug,
    resource: :mcp,
    allow_client_bypass: true,
    public_read: :marketplace,
    public_read_methods: ~w(GET HEAD POST),
    required_scope: {Backplane.Api.PluginAuthorization, :required_scope, []}

  plug Backplane.Api.PluginAuthorization
end
