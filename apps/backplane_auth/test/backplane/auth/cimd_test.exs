defmodule Backplane.Auth.CIMDTest do
  use Backplane.Auth.DataCase, async: false

  alias Backplane.Auth.CIMD
  alias Backplane.Auth.CIMD.Document
  alias Backplane.Auth.OAuth
  alias Backplane.Oauth.Client
  alias Backplane.Oauth.Ecto.Client, as: EctoClient
  alias Backplane.Oauth.Ecto.Clients
  alias Backplane.Settings
  alias Backplane.Settings.Setting
  alias Ecto.Adapters.SQL.Sandbox

  @id "https://client.example.test/oauth/metadata.json"
  @redirect "https://client.example.test/oauth/callback"
  @sources_setting "auth.oauth.cimd_sources"

  setup do
    previous = Application.get_env(:backplane_auth, CIMD, [])
    on_exit(fn -> Application.put_env(:backplane_auth, CIMD, previous) end)
    HTTP.Test.verify_on_exit!()

    Application.put_env(:backplane_auth, CIMD,
      sources: %{@id => %{resources: [:mcp], scopes: ["openid"]}},
      resolver: fn "client.example.test" -> {:ok, [{93, 184, 216, 34}]} end,
      adapter: {HTTP.Test, :cimd_test}
    )

    if is_nil(OAuth.get_scope("openid")),
      do:
        assert(
          {:ok, _scope} = OAuth.create_scope(%{name: "openid", label: "OpenID", public: true})
        )

    :ok
  end

  test "approved metadata keeps its external identifier, internal UUID, and local policy" do
    notify = self()

    HTTP.Test.expect(:cimd_test, fn request ->
      send(notify, {:request, request})
      metadata_response(document())
    end)

    assert CIMD.enabled?()
    client = CIMD.resolve(@id)
    assert client.public_identifier == @id
    assert client.registration_source == "cimd"
    assert {:ok, _uuid} = Ecto.UUID.cast(client.id)
    assert client.redirect_uris == [@redirect]
    assert Enum.map(client.authorized_scopes, & &1.name) == ["openid"]
    assert OAuth.client_resources(client) == [:mcp]
    assert client.metadata_revision == 1

    assert_received {:request, request}
    assert URI.to_string(request.url) == @id
    assert request.transport_options[:connect_address] == {93, 184, 216, 34}
    assert request.transport_options[:redirect] == :manual

    assert %{id: id} = client
    assert %Client{id: ^id} = Clients.resolve_protocol_client(@id)
    assert Clients.get_client(id).public_identifier == @id
    assert Clients.resolve_protocol_client(id) == nil
    assert CIMD.resolve(@id).id == id
    assert CIMD.usable?(client)

    Application.put_env(:backplane_auth, CIMD, [])
    refute CIMD.usable?(client)
    refute CIMD.enabled?()
  end

  test "refetch preserves UUID and updates the revision on changed redirect configuration" do
    new_redirect = "https://client.example.test/oauth/new-callback"
    updated = Map.put(document(), "redirect_uris", [new_redirect])

    HTTP.Test.expect(:cimd_test, fn _ -> metadata_response(document(), "max-age=0") end)
    HTTP.Test.expect(:cimd_test, fn _ -> metadata_response(updated) end)

    initial = CIMD.resolve(@id)
    current = CIMD.resolve(@id)
    assert initial.id == current.id
    assert current.metadata_revision == initial.metadata_revision + 1
    assert current.redirect_uris == [new_redirect]
  end

  test "document parser recognizes current Public Client and loopback redirect metadata" do
    assert {:ok, _uri} = Document.client_uri(@id)

    assert {:ok, %{grants: ["authorization_code", "refresh_token"], redirect_uris: [redirect]}} =
             Document.parse(@id, %{
               "client_id" => @id,
               "client_name" => "Sample Native Client",
               "redirect_uris" => ["http://127.0.0.1/callback"],
               "token_endpoint_auth_methods_supported" => ["none", "private_key_jwt"],
               "grant_types" => ["authorization_code", "refresh_token"]
             })

    assert Client.registered_redirect?([redirect], "http://127.0.0.1:41533/callback")
    refute CIMD.resolve("https://other.example.test/oauth/client.json")
  end

  test "runtime sources use database state and updates invalidate cached client policy" do
    use_runtime_sources()
    original = Repo.get(Setting, @sources_setting)
    on_exit(fn -> Sandbox.unboxed_run(Repo, fn -> restore_runtime_sources(original) end) end)
    commit_runtime_sources!(%{})
    refute CIMD.enabled?()
    cached = Settings.get(@sources_setting)
    allow_mcp = %{@id => %{"resources" => ["mcp"], "scopes" => ["openid"]}}

    commit_runtime_sources!(allow_mcp)
    assert Settings.get(@sources_setting) == cached
    assert CIMD.enabled?()
    HTTP.Test.expect(:cimd_test, fn _ -> metadata_response(document()) end)
    first = CIMD.resolve(@id)
    assert OAuth.client_resources(first) == [:mcp]
    assert CIMD.usable?(first)

    commit_runtime_sources!(%{})
    refute CIMD.enabled?()
    refute CIMD.resolve(@id)
    refute CIMD.usable?(first)

    commit_runtime_sources!(allow_mcp)
    refute CIMD.usable?(first)
    HTTP.Test.expect(:cimd_test, fn _ -> metadata_response(document()) end)
    renewed = CIMD.resolve(@id)
    assert renewed.id == first.id
    assert renewed.metadata_revision == first.metadata_revision + 1
    assert CIMD.usable?(renewed)
  end

  test "malformed runtime rules and missing database connections fail closed" do
    use_runtime_sources()

    for source <- [
          %{@id => %{"resources" => ["mcp"], "scopes" => ["openid"], "extra" => true}},
          %{@id => %{"resources" => [false], "scopes" => ["openid"]}},
          %{@id => %{"resources" => ["mcp"], "scopes" => ["system::admin"]}},
          %{"http://client.example.test/metadata.json" => %{"resources" => [], "scopes" => []}}
        ] do
      put_runtime_sources!(source)
      refute CIMD.enabled?()
      refute CIMD.resolve(@id)
    end

    put_runtime_sources!(%{@id => %{"resources" => [], "scopes" => ["openid"]}})
    previous_repo = Repo.put_dynamic_repo(:cimd_unavailable_repo)

    try do
      refute CIMD.enabled?()
      refute CIMD.resolve(@id)
      refute CIMD.usable?(%EctoClient{registration_source: "cimd", public_identifier: @id})
    after
      Repo.put_dynamic_repo(previous_repo)
    end
  end

  test "an explicit boot policy takes precedence over the runtime source map" do
    put_runtime_sources!(%{@id => %{"resources" => ["skill_protocol"], "scopes" => ["openid"]}})
    HTTP.Test.expect(:cimd_test, fn _ -> metadata_response(document()) end)
    assert OAuth.client_resources(CIMD.resolve(@id)) == [:mcp]
  end

  defp use_runtime_sources do
    config = Application.fetch_env!(:backplane_auth, CIMD)
    Application.put_env(:backplane_auth, CIMD, Keyword.delete(config, :sources))
  end

  defp put_runtime_sources!(sources) do
    restore_runtime_sources(%Setting{
      key: @sources_setting,
      value_type: "json",
      value: %{"v" => sources},
      updated_at: DateTime.utc_now()
    })
  end

  defp commit_runtime_sources!(sources) do
    Task.async(fn ->
      Sandbox.unboxed_run(Repo, fn -> put_runtime_sources!(sources) end)
    end)
    |> Task.await()
  end

  defp restore_runtime_sources(nil) do
    Repo.delete_all(from setting in Setting, where: setting.key == @sources_setting)
  end

  defp restore_runtime_sources(%Setting{} = setting) do
    Repo.insert!(setting,
      on_conflict: {:replace, [:value_type, :value, :updated_at]},
      conflict_target: :key
    )
  end

  defp document do
    %{
      "client_id" => @id,
      "client_name" => "Sample Web Client",
      "redirect_uris" => [@redirect],
      "token_endpoint_auth_method" => "none",
      "grant_types" => ["authorization_code", "refresh_token"],
      "scope" => "system::admin"
    }
  end

  defp metadata_response(document, cache_control \\ "max-age=300") do
    document
    |> HTTP.Test.json()
    |> HTTP.Test.headers([{"content-type", "application/json"}, {"cache-control", cache_control}])
  end
end
