defmodule Backplane.Auth.Metadata do
  @moduledoc """
  Builds OAuth and OpenID Connect metadata for Backplane's public API origin.
  """

  alias Backplane.Auth.Resources
  alias Backplane.WebOrigins

  @spec authorization_server() :: map()
  def authorization_server do
    %{
      client_id_metadata_document_supported: Backplane.Auth.CIMD.enabled?(),
      issuer: WebOrigins.api_base_url(),
      authorization_response_iss_parameter_supported: true,
      authorization_endpoint: WebOrigins.api_url("/oauth/authorize"),
      token_endpoint: WebOrigins.api_url("/oauth/token"),
      jwks_uri: WebOrigins.api_url("/oauth/jwks"),
      introspection_endpoint: WebOrigins.api_url("/oauth/introspect"),
      revocation_endpoint: WebOrigins.api_url("/oauth/revoke"),
      response_types_supported: ["code"],
      grant_types_supported: ["authorization_code", "refresh_token"],
      token_endpoint_auth_methods_supported: [
        "client_secret_basic",
        "client_secret_post",
        "none"
      ],
      protected_resources: Enum.map(Resources.keys(), &Resources.uri/1),
      code_challenge_methods_supported: ["S256"]
    }
    |> registration_endpoint()
  end

  defp registration_endpoint(metadata) do
    if Backplane.Auth.DynamicRegistration.enabled?() do
      Map.put(metadata, :registration_endpoint, WebOrigins.api_url("/oauth/register"))
    else
      metadata
    end
  end

  @spec openid_configuration() :: map()
  def openid_configuration do
    authorization_server()
    |> Map.merge(%{
      userinfo_endpoint: WebOrigins.api_url("/oauth/userinfo"),
      subject_types_supported: ["public"],
      id_token_signing_alg_values_supported: ["RS256"]
    })
  end

  @spec protected_resource(Resources.key()) :: map()
  def protected_resource({:endpoint, name, base} = key) do
    label = if base == :mcp, do: "MCP", else: "LLM API"

    base
    |> protected_resource()
    |> Map.merge(%{
      resource: Resources.uri(key),
      resource_name: "Backplane endpoint #{name} (#{label})"
    })
  end

  def protected_resource(:mcp) do
    protected_resource_metadata(:mcp, "Backplane MCP Hub")
  end

  def protected_resource(:skill_protocol) do
    :skill_protocol
    |> protected_resource_metadata("Backplane Skill Protocol")
    |> Map.put(:scopes_supported, ["skill::read", "skill::write"])
  end

  def protected_resource(:v1) do
    :v1
    |> protected_resource_metadata("Backplane LLM API")
    |> Map.put(:scopes_supported, [
      "llm::models",
      "llm::invoke",
      "llm::manage",
      "llm::codex-history-notes"
    ])
  end

  defp protected_resource_metadata(resource, name) do
    %{
      resource: Resources.uri(resource),
      authorization_servers: [WebOrigins.api_base_url()],
      bearer_methods_supported: ["header"],
      resource_name: name,
      resource_documentation: Resources.documentation_uri(resource)
    }
  end
end
