defmodule Backplane.LLM.Antigravity.ModelDiscoveryTest do
  use BackplaneLlama.DataCase, async: false

  alias Backplane.LLM.Antigravity.Client
  alias Backplane.LLM.{ModelDiscovery, Provider, ProviderApi, ProviderModel}
  alias Backplane.Settings.Credentials

  setup do
    HTTP.Test.verify_on_exit!()
    previous = Application.get_env(:backplane, :llm_model_discovery_http_options)

    Application.put_env(:backplane, :llm_model_discovery_http_options,
      adapter: {HTTP.Test, __MODULE__}
    )

    on_exit(fn ->
      if previous,
        do: Application.put_env(:backplane, :llm_model_discovery_http_options, previous),
        else: Application.delete_env(:backplane, :llm_model_discovery_http_options)
    end)

    {:ok, _} =
      Credentials.store_device_token("antigravity-discovery-oauth", "google_oauth", %{
        "access_token" => "oauth-discovery-secret",
        "refresh_token" => "refresh-token",
        "expires_at" => System.system_time(:millisecond) + 3_600_000
      })

    {:ok, provider} =
      Provider.create(%{
        name: "antigravity-discovery",
        preset_key: "google-antigravity",
        credential: "antigravity-discovery-oauth"
      })

    {:ok, api} =
      ProviderApi.create(%{
        provider_id: provider.id,
        api_surface: :antigravity,
        base_url: "https://cloudcode.example.test",
        model_discovery_enabled: true,
        model_discovery_path: "/v1internal:fetchAvailableModels",
        backend_config: %{"project_id" => "managed-project", "client_version" => "1.0"}
      })

    %{provider: Provider.get(provider.id), api: api}
  end

  test "posts native discovery and preserves model metadata and quota", %{
    provider: provider,
    api: api
  } do
    HTTP.Test.stub(__MODULE__, fn request ->
      assert request.method == :post
      assert request.url.path == "/v1internal:fetchAvailableModels"

      assert HTTP.Headers.get_all(request.headers, "authorization") == [
               "Bearer oauth-discovery-secret"
             ]

      assert HTTP.Headers.get_all(request.headers, "x-client-version") == ["1.0"]

      assert HTTP.Headers.get_all(request.headers, "user-agent") == [Client.default_user_agent()]

      assert Formata.JSON.decode!(IO.iodata_to_binary(request.body)) == %{
               "project" => "managed-project"
             }

      json(%{
        "models" => %{
          "gemini-3-pro" => %{
            "displayName" => "Gemini 3 Pro",
            "quotaInfo" => %{"remainingFraction" => 0.75},
            "unknownNativeField" => %{"keep" => true}
          }
        }
      })
    end)

    assert %{discovered: 1, created: 1, errors: []} = ModelDiscovery.reload_api(provider, api)

    model = ProviderModel.get_by_provider_and_model(provider.id, "gemini-3-pro")
    assert model.display_name == "Gemini 3 Pro"
    assert model.metadata["quotaInfo"] == %{"remainingFraction" => 0.75}
    assert model.metadata["unknownNativeField"] == %{"keep" => true}
    assert model.metadata["provenance"] == "antigravity_fetch_available_models"
  end

  test "legacy Cloud Code desktop settings discover the CLI catalog without changing the API", %{
    provider: provider,
    api: api
  } do
    config = Map.put(api.backend_config, "user_agent", "antigravity/2.11.0 darwin/x64")

    {:ok, api} =
      ProviderApi.update(api, %{
        base_url: "https://cloudcode-pa.googleapis.com",
        backend_config: config
      })

    HTTP.Test.stub(__MODULE__, fn request ->
      assert request.url.host == "cloudcode-pa.googleapis.com"

      assert HTTP.Headers.get_all(request.headers, "user-agent") == [Client.default_user_agent()]

      assert HTTP.Headers.get_all(request.headers, "x-client-version") == ["1.0"]
      json(%{"models" => %{"gemini-4-neon-high" => %{"displayName" => "Gemini Neon (High)"}}})
    end)

    assert %{discovered: 1, errors: []} =
             ModelDiscovery.reload_provider(Provider.get(provider.id))

    assert ProviderApi.get(api.id).backend_config == config
  end

  test "honors custom user agents and does not rewrite a custom gateway's desktop identity", %{
    provider: provider,
    api: api
  } do
    for {url, user_agent} <- [
          {api.base_url, "antigravity/2.11.0 darwin/x64"},
          {"https://daily-cloudcode-pa.googleapis.com", "MyClient/3.2"},
          {"https://cloudcode-pa.googleapis.com", "antigravity/cli/1.7.0 (aidev_client)"}
        ] do
      {:ok, api} =
        ProviderApi.update(ProviderApi.get(api.id), %{
          base_url: url,
          backend_config: Map.put(api.backend_config, "user_agent", user_agent)
        })

      HTTP.Test.stub(__MODULE__, fn request ->
        assert HTTP.Headers.get_all(request.headers, "user-agent") == [user_agent]
        json(%{"models" => %{"configured" => %{}}})
      end)

      assert %{discovered: 1, errors: []} = ModelDiscovery.reload_api(provider, api)
    end
  end

  test "uses all agent groups once, excluding auxiliary models even when recommended", %{
    provider: provider,
    api: api
  } do
    models = %{
      "gemini-4-neon-high" => %{"tagTitle" => "New", "quotaInfo" => %{"remainingFraction" => 0.5}},
      "gemini-4-neon-low" => %{},
      "claude-sonnet-5-5-low" => %{},
      "gemini-helium-tiered-high" => %{"recommended" => true},
      "gemini-nano-banana-3" => %{"displayName" => "Nano Banana 3"},
      "tab_flash_lite_preview" => %{}
    }

    HTTP.Test.stub(__MODULE__, fn _ ->
      json(%{
        "models" => models,
        "agentModelSorts" => [
          %{"groups" => [%{"modelIds" => ["gemini-4-neon-high", "gemini-4-neon-low"]}]},
          %{
            "groups" => [
              %{"modelIds" => ["gemini-4-neon-high"]},
              %{"modelIds" => ["claude-sonnet-5-5-low"]}
            ]
          }
        ]
      })
    end)

    assert %{discovered: 3, created: 3, errors: []} = ModelDiscovery.reload_api(provider, api)
    assert %{discovered: 3, updated: 3, errors: []} = ModelDiscovery.reload_api(provider, api)
    rows = ProviderModel.list_for_provider(provider.id)

    assert Enum.map(rows, & &1.model) ==
             ~w(claude-sonnet-5-5-low gemini-4-neon-high gemini-4-neon-low)

    assert Enum.at(rows, 1).metadata["quotaInfo"] == %{"remainingFraction" => 0.5}
  end

  test "empty, malformed or inconsistent agent selections cannot replace the last good list", %{
    provider: provider,
    api: api
  } do
    HTTP.Test.stub(__MODULE__, fn _ -> json(%{"models" => %{"existing" => %{}}}) end)
    assert %{created: 1, errors: []} = ModelDiscovery.reload_api(provider, api)
    previous = ProviderApi.get(api.id).last_discovered_at

    for sorts <- [
          [],
          nil,
          [%{"groups" => "invalid"}],
          [%{"groups" => [%{"modelIds" => ["new", "missing"]}]}],
          [%{"groups" => [%{"modelIds" => ["new"]}, %{}]}]
        ] do
      HTTP.Test.stub(__MODULE__, fn _ ->
        json(%{"models" => %{"new" => %{}}, "agentModelSorts" => sorts})
      end)

      assert %{discovered: 0, errors: [_]} = ModelDiscovery.reload_api(provider, api)
      assert ProviderApi.get(api.id).last_discovered_at == previous

      assert [%{model: "existing", enabled: true, surfaces: [_]}] =
               ProviderModel.list_for_provider(provider.id)
    end
  end

  test "refresh removes retired labels and quota on the model and surface while keeping local edits",
       %{
         provider: provider,
         api: api
       } do
    metadata = %{
      "displayName" => "Neon",
      "tagTitle" => "New",
      "tagDescription" => "Preview",
      "recommended" => true,
      "quotaInfo" => %{"remainingFraction" => 0.75}
    }

    HTTP.Test.stub(__MODULE__, fn _ ->
      json(%{
        "models" => %{"neon" => metadata},
        "agentModelSorts" => [%{"groups" => [%{"modelIds" => ["neon"]}]}]
      })
    end)

    assert %{created: 1, errors: []} = ModelDiscovery.reload_api(provider, api)
    model = ProviderModel.get_by_provider_and_model(provider.id, "neon")
    assert model.metadata["tagTitle"] == "New"
    assert model.metadata["backplane_agent_model"]["position"] == 0

    {:ok, _} =
      ProviderModel.update(model, %{
        enabled: false,
        display_name: "Local name",
        metadata: Map.put(model.metadata, "local_note", "keep")
      })

    HTTP.Test.stub(__MODULE__, fn _ ->
      json(%{"models" => %{"neon" => %{"displayName" => "Renamed"}}})
    end)

    assert %{updated: 1, errors: []} = ModelDiscovery.reload_api(provider, api)
    model = ProviderModel.get(model.id)
    refute model.enabled
    assert model.display_name == "Local name"
    assert [surface] = model.surfaces

    for row <- [model, surface] do
      assert row.metadata["local_note"] == "keep"
      assert row.metadata["displayName"] == "Renamed"
      refute row.metadata["backplane_agent_model"]

      for field <- ~w(tagTitle tagDescription quotaInfo recommended),
          do: refute(Map.has_key?(row.metadata, field))
    end
  end

  test "refreshes expired OAuth credentials before capturing the discovery generation", %{
    provider: provider,
    api: api
  } do
    refresher = Backplane.Settings.OAuthRefresher
    previous = Application.get_env(:backplane, refresher)
    Application.put_env(:backplane, refresher, http_options: [adapter: {HTTP.Test, __MODULE__}])

    on_exit(fn ->
      if previous,
        do: Application.put_env(:backplane, refresher, previous),
        else: Application.delete_env(:backplane, refresher)
    end)

    {:ok, _} =
      Credentials.store_device_token(provider.credential, "google_oauth", %{
        "access_token" => "expired",
        "refresh_token" => "refresh-token",
        "expires_at" => System.system_time(:millisecond) - 60_000
      })

    HTTP.Test.stub(__MODULE__, fn request ->
      if request.url.path == "/v1internal:fetchAvailableModels" do
        assert HTTP.Headers.get_all(request.headers, "authorization") == [
                 "Bearer refreshed-token"
               ]

        json(%{"models" => %{"refreshed-model" => %{"displayName" => "Refreshed"}}})
      else
        json(%{"access_token" => "refreshed-token", "expires_in" => 3600})
      end
    end)

    assert %{created: 1, discovered: 1, errors: []} = ModelDiscovery.reload_api(provider, api)
    assert ProviderModel.get_by_provider_and_model(provider.id, "refreshed-model")
  end

  test "drops results when backend configuration rotates in flight", %{
    provider: provider,
    api: api
  } do
    HTTP.Test.stub(__MODULE__, fn _request ->
      {:ok, _api} =
        ProviderApi.update(ProviderApi.get(api.id), %{
          backend_config: %{"project_id" => "rotated-project"}
        })

      json(%{"models" => %{"late-model" => %{"displayName" => "Late"}}})
    end)

    assert %{discovered: 0, errors: [error]} = ModelDiscovery.reload_api(provider, api)
    assert error =~ "discovery_configuration_changed"
    refute ProviderModel.get_by_provider_and_model(provider.id, "late-model")
  end

  test "late results cannot revive revoked provider, API, credential or model bindings", %{
    provider: provider,
    api: api
  } do
    {:ok, model} =
      ProviderModel.create(%{provider_id: provider.id, model: "existing", source: :manual})

    for mutation <- [:provider, :api, :credential, :model] do
      {:ok, _} = Provider.update(Provider.get(provider.id), %{enabled: true})
      {:ok, _} = ProviderApi.update(ProviderApi.get(api.id), %{enabled: true})

      HTTP.Test.stub(__MODULE__, fn _request ->
        case mutation do
          :provider ->
            Provider.update(Provider.get(provider.id), %{enabled: false})

          :api ->
            ProviderApi.update(ProviderApi.get(api.id), %{enabled: false})

          :model ->
            ProviderModel.update(ProviderModel.get(model.id), %{enabled: false})

          :credential ->
            Credentials.store_device_token("antigravity-discovery-oauth", "google_oauth", %{
              "access_token" => "rotated",
              "refresh_token" => "refresh",
              "expires_at" => System.system_time(:millisecond) + 3_600_000
            })
        end

        json(%{"models" => %{"existing" => %{}, "late-model" => %{}}})
      end)

      assert %{discovered: 0, errors: [_]} = ModelDiscovery.reload_api(provider, api)
      refute ProviderModel.get_by_provider_and_model(provider.id, "late-model")
    end

    refute ProviderModel.get(model.id).enabled
  end

  test "discovery uses trusted protocol headers and never retries provider errors", %{
    provider: provider,
    api: api
  } do
    {:ok, api} =
      ProviderApi.update(api, %{
        default_headers: %{
          "x-client-name" => "spoof",
          "x-goog-user-project" => "spoof",
          "x-api-key" => "spoof"
        }
      })

    owner = self()

    HTTP.Test.stub(__MODULE__, fn request ->
      assert HTTP.Headers.get_all(request.headers, "x-client-name") == ["antigravity"]
      assert HTTP.Headers.get_all(request.headers, "x-goog-user-project") == []
      assert HTTP.Headers.get_all(request.headers, "x-api-key") == []
      send(owner, :ag_discovery_attempt)
      HTTP.Test.response(429, "private upstream body")
    end)

    assert %{discovered: 0, errors: [error]} = ModelDiscovery.reload_api(provider, api)
    assert error =~ "429"
    refute error =~ "private"
    assert_received :ag_discovery_attempt
    refute_received :ag_discovery_attempt
  end

  defp json(body) do
    HTTP.Test.json(body)
  end
end
