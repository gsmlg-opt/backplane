defmodule Backplane.Auth.OAuthExchangeTest do
  use ExUnit.Case, async: false

  import Backplane.Auth.Fixtures
  import Ecto.Query

  alias Backplane.Auth.{OAuth, ResourceOwners, Tokens}
  alias Backplane.Auth.Schemas.SigningKey
  alias Backplane.Oauth.{AuthorizationCodeRequest, Cache, Error, RefreshTokenRequest}
  alias Backplane.Oauth.Ecto.{Codes, Exchange, OauthMapper, RefreshFamily, Token, TokenStore}
  alias Backplane.Repo
  alias Ecto.Adapters.SQL.Sandbox

  setup do
    {:ok, {user, client, codes, scope, signing_key}} =
      Sandbox.unboxed_run(Repo, fn ->
        Repo.transact(fn ->
          existing_scope = OAuth.get_scope("openid")
          existing_key = Repo.exists?(where(SigningKey, active: true))
          user = auth_user_fixture!()
          client = oauth_client_fixture!(confidential: false, scopes: ["openid"])
          codes = [issue_code(user, client), issue_code(user, client)]
          {:ok, key} = Tokens.ensure_active_signing_key()

          {:ok,
           {user, client, codes, !existing_scope && OAuth.get_scope("openid"),
            !existing_key && key}}
        end)
      end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Repo.delete_all(from t in Token, where: t.client_id == ^client.id)
        Repo.delete_all(from f in RefreshFamily, where: f.client_id == ^client.id)
        Repo.delete!(client)
        Repo.delete!(user)
        if scope, do: Repo.delete!(scope)
        if signing_key, do: Repo.delete!(signing_key)
      end)
    end)

    %{client: client, codes: codes}
  end

  test "a failed application write rolls back code consumption and successor creation", %{
    codes: [code | _]
  } do
    previous = Application.fetch_env!(:backplane_oauth, Backplane.Oauth)
    on_exit(fn -> Application.put_env(:backplane_oauth, Backplane.Oauth, previous) end)

    Application.put_env(
      :backplane_oauth,
      Backplane.Oauth,
      Keyword.put(previous, :cache_credentials, true)
    )

    start_supervised!(Cache)

    err = %Error{
      status: :internal_server_error,
      error: :server_error,
      error_description: "Application persistence failed."
    }

    Sandbox.unboxed_run(Repo, fn ->
      assert {:error, ^err} =
               Exchange.token(code,
                 persist: fn successor, _context ->
                   assert {:error, "Not cached."} = TokenStore.get(value: successor.value)
                   send(self(), {:rolled_back, successor.value})
                   {:error, err}
                 end
               )

      assert_received {:rolled_back, value}
      assert {:error, "Not cached."} = TokenStore.get(value: value)
      assert Repo.get_by!(Token, value: code.code).revoked_at == nil
      refute Repo.get_by(Token, previous_code: code.code)

      assert {:ok, %{token: access, id_token: id_token}} = Exchange.token(code, [])
      assert Repo.get!(Token, access.id).generation == 0
      assert {:ok, claims} = Joken.peek_claims(id_token.value)
      assert claims["auth_time"] == 1_700_000_000
      assert claims["amr"] == ["pwd", "otp"]
      refute Map.has_key?(claims, "email")
    end)
  end

  test "simultaneous rotation serializes the family while another device remains authorized", %{
    client: client,
    codes: [first, second]
  } do
    {refresh_request, first_family, second_family} =
      Sandbox.unboxed_run(Repo, fn ->
        assert {:ok, %{token: first_token}} = Exchange.token(first, [])
        assert {:ok, %{token: second_token}} = Exchange.token(second, [])

        refresh_request = %RefreshTokenRequest{
          client_id: client.id,
          client_authentication: %{type: "post", value: nil},
          refresh_token: first_token.refresh_token,
          scope: nil
        }

        {refresh_request, first_token.family_id, second_token.family_id}
      end)

    assert {{:ok, %{token: %{family_id: ^first_family, generation: 1} = successor}},
            {:error, %Error{error: :invalid_grant}}} = competing_exchanges(refresh_request)

    assert DateTime.to_unix(successor.authenticated_at) == 1_700_000_000
    assert successor.authentication_methods == ["pwd", "otp"]

    Sandbox.unboxed_run(Repo, fn ->
      assert Repo.aggregate(from(t in Token, where: t.family_id == ^first_family), :count) == 2
      refute RefreshFamily.active?(first_family)
      assert RefreshFamily.active?(second_family)
    end)
  end

  test "concurrent code exchanges create a single token lineage", %{codes: [code | _]} do
    assert {{:ok, %{token: %{family_id: family}}}, {:error, %Error{error: :invalid_grant}}} =
             competing_exchanges(code)

    Sandbox.unboxed_run(Repo, fn ->
      assert Repo.aggregate(from(t in Token, where: t.previous_code == ^code.code), :count) == 1
      assert RefreshFamily.active?(family)
    end)
  end

  test "a stored client above the TTL cap must be updated before exchanging a code", %{
    client: client,
    codes: [code | _]
  } do
    Sandbox.unboxed_run(Repo, fn ->
      high_ttl = Backplane.Oauth.Config.access_token_max_ttl() + 1
      query = from(c in Backplane.Oauth.Ecto.Client, where: c.id == ^client.id)
      Repo.update_all(query, set: [access_token_ttl: high_ttl])

      assert {:error, %Error{error: :unauthorized_client}} = Exchange.token(code, [])
      assert Repo.get_by!(Token, value: code.code).revoked_at == nil
    end)
  end

  defp competing_exchanges(request) do
    owner = self()

    first_exchange =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          Exchange.token(request,
            persist: fn _issued, _ctx ->
              send(owner, :persisting)
              receive do: (:commit -> :ok)
            end
          )
        end)
      end)

    assert_receive :persisting, 3_000

    competing_exchange =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          send(owner, :competing)
          Exchange.token(request, [])
        end)
      end)

    assert_receive :competing, 3_000
    refute Task.yield(competing_exchange, 100)
    send(first_exchange.pid, :commit)

    {Task.await(first_exchange), Task.await(competing_exchange)}
  end

  defp issue_code(user, client) do
    verifier = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
    s256 = :crypto.hash(:sha256, verifier) |> Base.url_encode64(padding: false)
    redirect_uri = hd(client.redirect_uris)

    owner = %{
      ResourceOwners.from_user(user)
      | authenticated_at: DateTime.from_unix!(1_700_000_000_000_000, :microsecond),
        authentication_methods: ["pwd", "otp"]
    }

    assert {:ok, code} =
             Codes.create(%{
               client: OauthMapper.to_oauth_schema(client),
               resource_owner: owner,
               redirect_uri: redirect_uri,
               sub: user.id,
               scope: "openid",
               state: "state",
               nonce: "nonce",
               code_challenge: s256,
               code_challenge_method: "S256"
             })

    %AuthorizationCodeRequest{
      client_id: client.id,
      client_authentication: %{type: "post", value: nil},
      code: code.value,
      redirect_uri: redirect_uri,
      code_verifier: verifier
    }
  end
end
