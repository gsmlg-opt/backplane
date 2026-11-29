defmodule Backplane.Oauth.ResourceOwner do
  @moduledoc """
  Oauth resource owner schema
  """

  @enforce_keys [:sub]
  defstruct sub: nil,
            username: nil,
            last_login_at: nil,
            authenticated_at: nil,
            authentication_methods: nil,
            extra_claims: %{}

  @type t :: %__MODULE__{
          sub: String.t(),
          username: String.t() | nil,
          last_login_at: DateTime.t() | nil,
          authenticated_at: DateTime.t() | nil,
          authentication_methods: [String.t()] | nil,
          extra_claims: Backplane.Oauth.IdToken.claims()
        }

  @doc "Releases claims through the configured resource-owner disclosure policy."
  def claims(%__MODULE__{} = resource_owner, scope) do
    Backplane.Oauth.Config.resource_owners().claims(resource_owner, scope)
    |> Map.delete(:sub)
    |> Map.put("sub", resource_owner.sub)
  end
end
