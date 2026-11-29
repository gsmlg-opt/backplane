defmodule Backplane.Api.Auth.ConsentTransactionTest do
  use Backplane.Api.ConnCase, async: false
  import Backplane.Auth.Fixtures
  alias Backplane.Auth.{Accounts, Resources}

  test "independent tabs keep their own application, state, scopes and decision", %{conn: conn} do
    user = auth_user_fixture!()
    first = oauth_client_fixture!(name: "Calendar")
    second = oauth_client_fixture!(name: "Notebook")
    {:ok, %{token: session}} = Accounts.create_session(user, %{amr: ["pwd"]})

    browser =
      init_test_session(conn, auth_browser_binding: "known-browser", auth_session_token: session)

    one = get(browser, "/oauth/authorize", request(first, "one", "openid email"))
    two = get(browser, "/oauth/authorize", request(second, "two", "openid profile"))

    {allow, form_one} = form(one)
    {deny, form_two} = form(two)
    assert allow =~ "Calendar"
    assert deny =~ "Notebook"
    assert form_one["transaction"] != form_two["transaction"]

    denied =
      two
      |> recycle()
      |> post("/oauth/consent", Map.put(form_two, "decision", "deny"))
      |> callback()

    assert %{"state" => "two", "error" => "access_denied", "iss" => issuer} = denied
    assert issuer == Backplane.WebOrigins.api_base_url()

    allowed =
      one
      |> recycle()
      |> post("/oauth/consent", Map.put(form_one, "decision", "allow"))
      |> callback()

    assert %{"state" => "one", "code" => code, "iss" => ^issuer} = allowed

    assert {:ok, %{scope: "openid email"}, nil} =
             Backplane.Auth.TokenResources.lookup_code(first.id, code)

    assert :not_found = Backplane.Auth.TokenResources.lookup_code(second.id, code)
    assert [%{client_id: id}] = Backplane.Auth.Grants.list(user)
    assert id == first.id
  end

  test "a displayed consent cannot survive a client policy change", %{conn: conn} do
    user = auth_user_fixture!()
    client = oauth_client_fixture!()
    {:ok, %{token: token}} = Accounts.create_session(user, %{amr: ["pwd"]})

    consent =
      conn
      |> init_test_session(auth_session_token: token)
      |> get("/oauth/authorize", request(client, "policy", "openid"))

    {_, inputs} = form(consent)
    # An operator can change the client policy between rendering and confirmation.
    {:ok, _} =
      Backplane.Auth.OAuth.assign_client_scopes(Backplane.Auth.OAuth.get_client(client.id), [
        "openid",
        "profile"
      ])

    response =
      consent
      |> recycle()
      |> post("/oauth/consent", Map.put(inputs, "decision", "allow"))
      |> callback()

    assert %{"state" => "policy", "error" => "invalid_scope"} = response
    refute Map.has_key?(response, "code")
    assert Backplane.Auth.Grants.list(user) == []
  end

  test "account operations only affect the authenticated owner's profile, sessions and grants", %{
    conn: conn
  } do
    owner = auth_user_fixture!(name: "Original")
    visitor = auth_user_fixture!(name: "Visitor")
    client = oauth_client_fixture!()
    {:ok, %{token: owned_token, session: owned}} = Accounts.create_session(owner)
    {:ok, %{token: visitor_token}} = Accounts.create_session(visitor)
    browser = init_test_session(conn, auth_session_token: visitor_token)

    grant =
      Backplane.Repo.transaction(fn ->
        Backplane.Auth.Grants.allow!(owner, client, nil, "openid")
      end)
      |> elem(1)

    assert post(browser, "/account/sessions/#{owned.id}/revoke").status == 404
    assert post(browser, "/account/applications/#{grant.id}/revoke").status == 404
    assert post(browser, "/account/applications/revoke-all").status == 303

    assert post(browser, "/account/profile", %{"id" => owner.id, "name" => "New visitor name"}).status ==
             303

    assert Accounts.get_user(owner.id).name == "Original"
    assert Accounts.get_user(visitor.id).name == "New visitor name"
    assert {:ok, _} = Accounts.get_session_by_token(owned_token)
    assert [%{id: id}] = Backplane.Auth.Grants.list(owner)
    assert id == grant.id
  end

  test "silent and forced authentication evaluate this browser's evidence", %{conn: conn} do
    user = auth_user_fixture!()
    app = oauth_client_fixture!()
    params = request(app, "silent", "openid")

    assert %{"error" => "login_required"} =
             conn |> get("/oauth/authorize", Map.put(params, "prompt", "none")) |> callback()

    {:ok, %{token: session}} = Accounts.create_session(user, %{amr: ["pwd"]})
    browser = init_test_session(conn, auth_session_token: session)

    assert %{"error" => "consent_required"} =
             browser |> get("/oauth/authorize", Map.put(params, "prompt", "none")) |> callback()

    for pair <- [{"prompt", "login"}, {"max_age", "0"}] do
      result = get(browser, "/oauth/authorize", Map.put(params, elem(pair, 0), elem(pair, 1)))
      assert redirected_to(result) =~ "/login?transaction="
    end
  end

  test "required resource policy ignores development bypass even with no clients", %{conn: conn} do
    previous = Application.fetch_env!(:backplane_auth, :resource_auth_mode)
    Application.put_env(:backplane_auth, :resource_auth_mode, :required)
    on_exit(fn -> Application.put_env(:backplane_auth, :resource_auth_mode, previous) end)
    assert :oauth_required = Backplane.Auth.ResourceAuthPlug.anonymous_access(:mcp, true)

    assert response(get(conn, "/.well-known/oauth-protected-resource/mcp"), 200) =~
             Resources.uri(:mcp)

    user = auth_user_fixture!()
    client = oauth_client_fixture!(resources: [:mcp])

    assert {:ok, _} =
             Backplane.Auth.OAuth.disable_client(Backplane.Auth.OAuth.get_client(client.id))

    assert :oauth_required = Backplane.Auth.ResourceAuthPlug.anonymous_access(:mcp, true)
    assert {:ok, _} = Accounts.disable_user(user)
  end

  defp form(conn) do
    html = html_response(conn, 200)
    inputs = html |> Floki.parse_document!() |> Floki.find("#oauth-consent-form input")

    {html,
     Map.new(inputs, fn x -> {hd(Floki.attribute(x, "name")), hd(Floki.attribute(x, "value"))} end)}
  end

  defp callback(conn),
    do: conn |> redirected_to(302) |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

  defp request(app, state, scope) do
    %{
      "response_type" => "code",
      "client_id" => app.id,
      "redirect_uri" => hd(app.redirect_uris),
      "scope" => scope,
      "state" => state,
      "code_challenge" => Backplane.Auth.Transactions.random(),
      "code_challenge_method" => "S256"
    }
  end
end
