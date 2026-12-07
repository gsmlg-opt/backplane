defmodule Backplane.LLM.Images.Policy do
  @moduledoc false
  alias Backplane.{Clients, Endpoints, Settings}
  alias Backplane.Auth.{Resources, Tokens}

  def enabled?, do: Settings.get("services.image.enabled") == true
  def accepting?, do: enabled?() and Settings.get("image.accept_submissions") == true

  def limit(key, ceiling) do
    case Settings.get("image." <> key) do
      n when is_integer(n) and n >= 0 -> min(n, ceiling)
      _ -> 0
    end
  end

  def retention_days(key) do
    setting = "image." <> key
    minimum = if key == "operation_days", do: 90, else: 1

    case Settings.get(setting) do
      n when is_integer(n) and n >= minimum and n <= 3650 -> n
      _ -> Settings.default_value(setting)
    end
  end

  def authorize(
        %{kind: kind, subject: _subject, client_id: id, resource: resource, scopes: scopes} = auth,
        action
      )
      when kind in [:client_token, :oauth] and is_binary(id) and is_list(scopes) do
    scope = "image::#{action}"

    with true <- enabled?(),
         {:ok, _} <- Ecto.UUID.cast(id),
         true <- Clients.scope_matches?(scopes, scope),
         :ok <- valid_principal(auth, scope),
         :ok <- endpoint(resource, kind, id, nil) do
      {:ok, :crypto.hash(:sha256, :erlang.term_to_binary({kind, id, auth.subject, resource}))}
    else
      _ -> {:error, :forbidden}
    end
  end

  def authorize(_, _), do: {:error, :unauthorized}

  def model(auth, route), do: endpoint(auth.resource, auth.kind, auth.client_id, route)

  def snapshot(auth) do
    %{
      "kind" => to_string(auth.kind),
      "client_id" => auth.client_id,
      "subject" => auth.subject,
      "resource" => Resources.to_persisted(auth.resource),
      "scopes" => auth.scopes,
      "request_id" => request_id(),
      "access_token_id" => Map.get(auth, :access_token_id)
    }
  end

  defp request_id do
    id = Logger.metadata()[:request_id]

    if is_binary(id) and byte_size(id) in 1..128 and Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, id),
      do: id
  end

  def restore(%{"resource" => resource, "kind" => kind} = snapshot) do
    {:ok, resource} = Resources.from_persisted(resource)

    %{
      kind: String.to_existing_atom(kind),
      subject: snapshot["subject"],
      client_id: snapshot["client_id"],
      resource: resource,
      scopes: snapshot["scopes"],
      access_token_id: snapshot["access_token_id"]
    }
  end

  defp valid_principal(%{kind: :client_token, client_id: id, subject: nil}, scope) do
    case Clients.get_client(id) do
      %{active: true, token_digest: digest, scopes: current} when is_binary(digest) ->
        if Clients.scope_matches?(current, scope), do: :ok, else: :denied

      _ ->
        :denied
    end
  end

  defp valid_principal(%{kind: :oauth, access_token_id: token_id} = auth, scope),
    do:
      Tokens.revalidate_resource_grant(
        token_id,
        auth.client_id,
        auth.subject,
        auth.resource,
        scope
      )

  defp valid_principal(_, _), do: :denied

  defp endpoint(:mcp, _, _, _), do: :ok

  defp endpoint({:endpoint, name, :mcp}, kind, id, route) do
    with {:ok, endpoint} <- Endpoints.active(name, :mcp),
         true <- "image" in endpoint.mcp_prefixes,
         true <- Endpoints.client_allowed?(endpoint, kind, id),
         true <-
           is_nil(route) or Endpoints.model_allowed?(endpoint, route["model"]) or
             Endpoints.model_allowed?(endpoint, route["provider"] <> "/" <> route["model"]) do
      :ok
    else
      _ -> {:error, :forbidden}
    end
  end

  defp endpoint(_, _, _, _), do: {:error, :forbidden}
end
