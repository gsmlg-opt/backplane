defmodule Backplane.Auth.OAuthQueryRedactionTest do
  use Backplane.Auth.DataCase, async: false

  import Backplane.Auth.Fixtures
  import ExUnit.CaptureLog

  alias Backplane.Auth.{OAuth, ResourceOwners, TokenResources, Tokens}
  alias Backplane.Oauth.{AuthorizationCodeRequest, Cache, RefreshTokenRequest}
  alias Backplane.Oauth.Ecto.{Admin, ClientStore, Codes, Exchange, OauthMapper, TokenStore}

  @secret "synthetic-oauth-query-client-secret"
  @state "synthetic-oauth-query-state"
  @nonce "synthetic-oauth-query-nonce"
  @control "synthetic-safe-query-control"
  @cache_control "synthetic-safe-cache-control"

  test "credential writes and reads omit codes, tokens, and secrets from query logs and telemetry" do
    user = auth_user_fixture!()
    test = self()
    level = Logger.level()
    handler_id = {__MODULE__, self()}
    query_event = Keyword.get(Repo.config(), :telemetry_prefix, [:backplane, :repo]) ++ [:query]

    assert Supervisor.which_children(Backplane.Oauth.Supervisor) == []
    start_supervised!({Cache, telemetry: true})
    prefix = Nebulex.Telemetry.default_prefix(Cache)

    events =
      [query_event] ++
        Enum.map([:start, :stop, :exception], &(prefix ++ [:command, &1])) ++
        Enum.map([:start, :stop, :exception], &(prefix ++ [:primary, :command, &1])) ++
        [prefix ++ [:replication, :discarded]]

    :ok = :telemetry.attach_many(handler_id, events, &__MODULE__.capture_event/4, test)

    on_exit(fn ->
      :telemetry.detach(handler_id)
      Logger.configure(level: level)
    end)

    Logger.configure(level: :debug)

    log =
      capture_log([level: :debug], fn ->
        assert {:ok, client} =
                 Admin.create_client(%{
                   name: "Synthetic OAuth logging fixture",
                   redirect_uris: ["https://client.example.test/callback"],
                   pkce: true,
                   confidential: true,
                   secret: @secret,
                   supported_grant_types: ["authorization_code", "refresh_token"]
                 })

        assert OAuth.get_client(client.id).secret == @secret
        assert {:ok, _} = client |> OauthMapper.to_oauth_schema() |> ClientStore.put()
        assert {:error, "Client not cached."} = ClientStore.get_client(client.id)
        {code, verifier} = issue_code(user, client)

        assert {:ok, _binding} = TokenResources.bind_issued("code", client.id, code.value, :mcp)

        assert {:ok, %{token: access_token}} =
                 Exchange.token(
                   %AuthorizationCodeRequest{
                     client_id: client.id,
                     redirect_uri: hd(client.redirect_uris),
                     code: code.value,
                     code_verifier: verifier,
                     client_authentication: %{type: "post", value: @secret}
                   },
                   []
                 )

        assert {:ok, _} =
                 TokenResources.bind_issued("access_token", client.id, access_token.value, :mcp)

        assert {:ok, _} = Tokens.find_active_access_token(access_token.value)
        assert {:ok, _} = TokenStore.put(access_token)
        assert {:error, "Not cached."} = TokenStore.get(value: access_token.value)

        assert {:ok, %{token: successor}} =
                 Exchange.token(
                   %RefreshTokenRequest{
                     client_id: client.id,
                     refresh_token: access_token.refresh_token,
                     client_authentication: %{type: "post", value: @secret}
                   },
                   []
                 )

        send(
          test,
          {:credential_values,
           [
             code.value,
             access_token.value,
             access_token.refresh_token,
             successor.value,
             successor.refresh_token
           ]}
        )

        assert %{rows: [[@control]]} = Repo.query!("SELECT $1::text", [@control])
        assert :ok = Cache.put(@cache_control, true)
      end)

    assert_received {:credential_values, issued}
    :ok = :telemetry.detach(handler_id)
    telemetry = collect_queries() |> inspect(limit: :infinity, printable_limit: :infinity)

    assert log =~ @control
    assert telemetry =~ @control
    assert telemetry =~ @cache_control

    Enum.each([@secret, @state, @nonce | issued], fn credential ->
      refute String.contains?(log, credential)
      refute String.contains?(telemetry, credential)
    end)
  end

  def capture_event(_event, _measurements, metadata, test) do
    if self() == test, do: send(test, {:query, metadata})
    :ok
  end

  defp collect_queries do
    receive do
      {:query, metadata} -> [metadata | collect_queries()]
    after
      0 -> []
    end
  end

  defp issue_code(user, client) do
    verifier = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
    challenge = :crypto.hash(:sha256, verifier) |> Base.url_encode64(padding: false)

    assert {:ok, code} =
             Codes.create(%{
               client: OauthMapper.to_oauth_schema(client),
               resource_owner: ResourceOwners.from_user(user),
               redirect_uri: hd(client.redirect_uris),
               sub: user.id,
               scope: "",
               state: @state,
               nonce: @nonce,
               code_challenge: challenge,
               code_challenge_method: "S256"
             })

    {code, verifier}
  end
end
