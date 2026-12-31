defmodule Backplane.LLM.RouterModelsMetadataTest do
  use BackplaneLlama.DataCase, async: false

  import Plug.Test

  alias Backplane.LLM.{
    AutoModel,
    AutoModelRoute,
    AutoModelTarget,
    ClientCatalog,
    CodexCatalog,
    ModelAlias,
    ModelMetadata,
    ModelResolver,
    Provider,
    ProviderApi,
    ProviderModel,
    ProviderModelSurface,
    Router
  }

  alias Backplane.Settings
  alias Backplane.Settings.Credentials

  defmodule CodexUpstream do
    import Plug.Conn

    def init(opts), do: opts

    def call(%{method: "GET", path_info: ["models"]} = conn, _opts) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, ~s({"models":[{"slug":"gpt-codex"}]}))
    end

    def call(%{method: "POST", path_info: ["responses"]} = conn, _opts) do
      {:ok, body, conn} = read_body(conn)

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(201, body)
    end
  end

  setup do
    auth_config =
      Enum.map([:auth_token, :auth_tokens], &{&1, Application.get_env(:backplane, &1)})

    Enum.each(auth_config, fn {key, _value} -> Application.delete_env(:backplane, key) end)

    on_exit(fn ->
      Enum.each(auth_config, fn
        {key, nil} -> Application.delete_env(:backplane, key)
        {key, value} -> Application.put_env(:backplane, key, value)
      end)
    end)

    ModelResolver.clear_cache()
    {:ok, _} = Credentials.store("router-models-cred", "test-models-key", "llm")

    {:ok, _} =
      Credentials.store_device_token(
        "router-models-codex-cred",
        "openai_oauth",
        %{
          "type" => "codex_device_oauth",
          "access_token" => "test-codex-token",
          "expires_at" => System.system_time(:millisecond) + 3_600_000
        },
        %{"account_id" => "test-account"}
      )

    keys = [
      ModelAlias.setting_key(),
      ModelAlias.provider_setting_key()
    ]

    previous = Settings.get_many(keys)
    on_exit(fn -> Settings.set_many(previous) end)

    :ok =
      Settings.set_many(%{
        ModelAlias.setting_key() => %{},
        ModelAlias.provider_setting_key() => []
      })

    for name <- AutoModel.built_in_names() do
      :ok = Backplane.Settings.set("llm.auto_models.#{name}.targets", [])
    end

    :ok
  end

  describe "client model catalogs" do
    test "uses the Codex format with independent per-client names, priorities and switches" do
      create_target("hub", "vendor/model",
        preset_key: "openrouter",
        metadata: %{"context_length" => 4096, "raw_only" => "private-metadata"},
        surface_metadata: %{
          "display_name" => "Vision",
          "context_length" => 128_000,
          "architecture" => %{"input_modalities" => ["text", "image"]},
          "supported_reasoning_levels" => ["high"],
          "base_instructions" => "private-instructions"
        }
      )

      create_target("local", "small", display_name: "Local model")
      create_target("hidden", "unselected")
      {:ok, _} = ModelAlias.put("assistant", "hub/vendor/model")
      assert client_list("sigma") == []
      assert client_list("synapsis") == []

      for client <- ClientCatalog.clients() do
        assert {:ok, _} =
                 ClientCatalog.save(client, nil, %{
                   "slug" => "assistant",
                   "display_name" => to_string(client)
                 })
      end

      assert {:ok, _} =
               ClientCatalog.save(:sigma, nil, %{"slug" => "local/small", "priority" => 1})

      assert [%{"slug" => "local/small", "display_name" => "Local model"}, model] =
               client_list("sigma")

      assert model["slug"] == "assistant"
      assert model["context_window"] == 128_000
      assert model["input_modalities"] == ["text", "image"]

      assert model["supported_reasoning_levels"] == [
               %{"effort" => "high", "description" => "high"}
             ]

      assert model["display_name"] == "sigma"
      assert model["shell_type"] == "unified_exec"
      refute Map.has_key?(model, "raw")
      refute inspect(model) =~ "private-"
      assert [synapsis] = client_list("synapsis")
      assert synapsis == Map.put(model, "display_name", "synapsis")
      assert [codex] = client_list("codex")
      assert codex == Map.put(model, "display_name", "codex")
      assert {:ok, _, "vendor/model"} = ModelResolver.resolve(:openai, "assistant")
      assert {:error, :no_provider} = ModelResolver.resolve(:openai, "small")
      assert data_entry(listing(), "hidden/unselected")
      [entry] = CodexCatalog.list(:synapsis)
      assert {:ok, _} = CodexCatalog.toggle(entry)
      assert client_list("synapsis") == []
      assert length(client_list("sigma")) == 2
      assert client_list("codex") == [codex]
    end

    test "selects protocol-specific metadata and omits unsupported routes" do
      target = create_target("dual", "shared", metadata: %{"context_window" => 4096})
      add_surface(target, :anthropic, %{"context_window" => 8192})
      create_target("writing", "messages", api_surface: :anthropic)
      create_target("chat", "only", native_protocols: [:openai_chat_completions])
      :ok = ModelAlias.add_provider("dual")

      assert {:ok, 2} =
               ClientCatalog.import_new(:sigma, [
                 %{"slug" => "shared"},
                 %{"slug" => "writing/messages"}
               ])

      assert {:error, :invalid_route} =
               ClientCatalog.save(:synapsis, nil, %{"slug" => "writing/messages"})

      assert {:error, :invalid_route} = ClientCatalog.save(:sigma, nil, %{"slug" => "chat/only"})
      assert {:ok, _} = ClientCatalog.save(:synapsis, nil, %{"slug" => "shared"})
      assert [%{"slug" => "shared", "context_window" => 4096}] = client_list("sigma")
      assert [%{"slug" => "shared", "context_window" => 4096}] = client_list("synapsis")

      assert [%{"slug" => "shared", "context_window" => 8192}, %{"slug" => "writing/messages"}] =
               client_list("sigma?protocol=anthropic_messages")

      for path <- ["sigma?protocol=unknown", "synapsis?protocol=anthropic_messages"] do
        response = conn(:get, "/v1/model-catalog/" <> path) |> Backplane.LLM.ProxyPlug.call([])
        assert response.status == 400
        assert %{"error" => %{"param" => "protocol"}} = Formata.JSON.decode!(response.resp_body)
      end
    end

    test "rechecks selected aliases and never borrows a fallback's native protocol" do
      first = create_target("first", "chat", native_protocols: [:openai_chat_completions])
      create_target("second", "responses", metadata: %{"context_window" => 8000})
      {:ok, _} = AutoModel.configure_targets("fast", ["first/chat", "second/responses"])
      {:ok, _} = ModelAlias.put("coding", "fast")
      ModelResolver.clear_cache()
      assert Map.take(ClientCatalog.choices(:sigma), ["coding", "fast"]) == %{}
      {:ok, disabled} = ProviderModelSurface.update(first.surface, %{enabled: false})
      ModelResolver.clear_cache()

      assert {:ok, 2} =
               ClientCatalog.import_new(:sigma, [%{"slug" => "fast"}, %{"slug" => "coding"}])

      assert [%{"slug" => "coding", "context_window" => 8000}, %{"slug" => "fast"}] =
               client_list("sigma")

      {:ok, _} = ProviderModelSurface.update(disabled, %{enabled: true})
      ModelResolver.clear_cache()
      assert client_list("sigma") == []
      assert length(CodexCatalog.list(:sigma)) == 2
    end

    test "rejects stale edits, validates the entire batch, and never silently overwrites" do
      target = create_target("provider", "one")
      create_target("other", "two")
      one = %{"slug" => "provider/one"}
      two = %{"slug" => "other/two", "extension" => %{"custom" => [1, 2]}}
      assert {:ok, entry} = ClientCatalog.save(:sigma, nil, one)
      assert {:ok, _} = ClientCatalog.save(:sigma, entry, Map.put(one, "display_name", "Edited"))

      assert {:error, %Ecto.Changeset{errors: [updated_at: _]}} =
               ClientCatalog.save(:sigma, entry, Map.put(one, "display_name", "Stale"))

      assert {:error, %Ecto.Changeset{errors: [updated_at: _]}} = CodexCatalog.toggle(entry)
      assert {:error, %Ecto.Changeset{errors: [updated_at: _]}} = CodexCatalog.delete(entry)
      assert {:ok, %{new: [^two], skipped: [^one]}} = ClientCatalog.review(:sigma, [one, two])
      assert {:error, :conflict} = ClientCatalog.import_new(:sigma, [one, two])

      assert {:error, {:unavailable, "missing"}} =
               ClientCatalog.import_new(:sigma, [two, %{"slug" => "missing"}])

      assert {:error, {:duplicate, "other/two"}} = ClientCatalog.review(:sigma, [two, two])
      assert [%{"display_name" => "Edited"}] = client_list("sigma")
      assert {:ok, 1} = ClientCatalog.import_new(:sigma, [two])
      {:ok, _} = Provider.update(target.provider, %{enabled: false})

      assert [%{"slug" => "other/two", "extension" => %{"custom" => [1, 2]}}] =
               client_list("sigma")

      assert length(CodexCatalog.list(:sigma)) == 2
    end

    test "fills in missing effort descriptions and keeps extensions in all three catalogs" do
      create_target("local", "small",
        metadata: %{
          "supported_reasoning_levels" => ["medium"],
          "default_reasoning_level" => "medium"
        }
      )

      model = %{
        "slug" => "local/small",
        "shell_type" => "shell_command",
        "supported_reasoning_levels" => [
          %{"effort" => "low", "extra" => true},
          %{"effort" => "high", "description" => "Think carefully"}
        ]
      }

      for client <- ClientCatalog.clients() do
        assert {:ok, 1} = ClientCatalog.import_new(client, [model])
        assert [descriptor] = client_list(to_string(client))
        assert descriptor["shell_type"] == "shell_command"
        assert descriptor["default_reasoning_level"] == nil

        assert descriptor["supported_reasoning_levels"] == [
                 %{"effort" => "low", "description" => "low", "extra" => true},
                 %{"effort" => "high", "description" => "Think carefully"}
               ]
      end
    end

    test "invalid Codex model shapes are rejected without writes" do
      create_target("local", "small")

      for {key, value} <- [
            {"context_window", -1},
            {"context_window", 9_223_372_036_854_775_808},
            {"shell_type", "unknown"},
            {"visibility", 123},
            {"supported_in_api", "yes"},
            {"support_verbosity", nil},
            {"truncation_policy", %{"mode" => "bad", "limit" => 100}},
            {"experimental_supported_tools", [false]},
            {"priority", "bad"},
            {"input_modalities", %{}},
            {"input_modalities", []},
            {"supported_reasoning_levels", false},
            {"supported_reasoning_levels", ["high"]},
            {"extension", [%{"value" => <<0>>}]},
            {"default_reasoning_level", "invalid"},
            {"slug", "bad slug"},
            {"display_name", 123}
          ] do
        assert {:error, {:invalid_model, 1, _}} =
                 ClientCatalog.import_new(:sigma, [%{"slug" => "local/small", key => value}])
      end

      assert {:error, :invalid_catalog} = ClientCatalog.decode(~s({"data": []}))
      assert {:error, :invalid_catalog} = ClientCatalog.decode("not JSON")
      assert {:error, :invalid_catalog} = ClientCatalog.decode(<<255, 255>>)

      assert {:error, :too_large} =
               ClientCatalog.decode(String.duplicate("x", ClientCatalog.max_bytes() + 1))

      assert [] = CodexCatalog.list(:sigma)
    end
  end

  test "normalizes merged model metadata with enabled OpenAI surface taking precedence" do
    target =
      create_target("dual", "shared",
        preset_key: "openrouter",
        metadata: %{"context_length" => 4096, "model_only" => true},
        surface_metadata: %{
          "context_length" => 128_000,
          "architecture" => %{"input_modalities" => ["text", "image"]},
          "supported_parameters" => ["tools", "reasoning"]
        }
      )

    add_surface(target, :anthropic, %{"context_length" => 8192})
    body = listing()
    entry = data_entry(body, "dual/shared")

    assert entry["metadata"]["context_window"] == 128_000
    assert entry["metadata"]["supports_tool_calling"]
    assert entry["metadata"]["supports_reasoning"]
    assert entry["metadata"]["input_modalities"] == ["text", "image"]
    assert entry["metadata"]["raw"]["model_only"]
    assert entry["metadata"]["raw"]["context_length"] == 128_000

    assert entry["metadata"] ==
             ModelMetadata.normalize(
               "openrouter",
               Map.merge(target.model.metadata, target.surface.metadata)
             )

    assert Enum.count(body["data"], &(&1["id"] == "dual/shared")) == 1
  end

  test "provider model IDs containing slashes retain their exact routable slugs" do
    create_target("slash-provider", "vendor/family/model")
    body = listing()

    assert data_entry(body, "slash-provider/vendor/family/model")

    assert {:ok, provider, "vendor/family/model"} =
             ModelResolver.resolve(:openai, "slash-provider/vendor/family/model")

    assert provider.name == "slash-provider"
  end

  test "provider catalog growth does not add one query per model to the listing" do
    target = create_target("catalog", "model-0")
    assert :ok = ModelAlias.add_provider("catalog")
    {initial, initial_queries} = listing_with_query_count()
    assert length(initial["data"]) == 1

    for index <- 1..12 do
      {:ok, model} =
        ProviderModel.create(%{
          provider_id: target.provider.id,
          model: "model-#{index}",
          source: :manual
        })

      {:ok, _surface} =
        ProviderModelSurface.create(%{
          provider_model_id: model.id,
          provider_api_id: target.api.id
        })
    end

    {expanded, expanded_queries} = listing_with_query_count()
    assert length(expanded["data"]) == 13
    assert expanded_queries == initial_queries
  end

  test "provider aliases select OpenAI first, then configured provider order" do
    create_target("a-anthropic", "shared",
      api_surface: :anthropic,
      metadata: %{"context_window" => 111}
    )

    fallback = create_target("b-openai", "shared", metadata: %{"context_window" => 222})
    selected = create_target("c-openai", "shared", metadata: %{"context_window" => 333})

    for name <- ["a-anthropic", "c-openai", "b-openai"] do
      assert :ok = ModelAlias.add_provider(name)
    end

    body = listing()
    entry = data_entry(body, "shared")

    refute data_entry(body, "a-anthropic/shared")
    refute data_entry(body, "b-openai/shared")
    refute data_entry(body, "c-openai/shared")
    assert entry["owned_by"] == "a-anthropic"
    assert entry["metadata"]["context_window"] == 333

    create_target("custom", "custom-only", metadata: %{"context_window" => 444})
    assert {:ok, _alias} = ModelAlias.put("shared", "custom-only")
    custom_entry = listing() |> data_entry("shared")
    assert custom_entry["owned_by"] == "backplane"
    assert custom_entry["metadata"]["context_window"] == 444

    assert {:ok, _alias} = ModelAlias.delete("shared")
    assert {:ok, _} = ProviderModelSurface.update(selected.surface, %{enabled: false})
    assert data_entry(listing(), "shared")["metadata"]["context_window"] == 222

    assert {:ok, _} = ProviderModelSurface.update(fallback.surface, %{enabled: false})
    assert data_entry(listing(), "shared")["metadata"]["context_window"] == 111
  end

  test "model entries preserve provider prefixes and aliases resolve to Responses targets" do
    create_target("responses", "reasoner", metadata: %{"context_window" => 32768})

    {:ok, _alias} = ModelAlias.put("coding", "reasoner")
    body = listing()

    for id <- ["coding", "responses/reasoner"] do
      assert data_entry(body, id)
      assert {:ok, provider, "reasoner"} = ModelResolver.resolve(:openai, id)
      assert provider.name == "responses"
      assert data_entry(body, id)["metadata"]["context_window"] == 32768
    end
  end

  test "auto and custom aliases inherit the resolver's selected target, not a fallback" do
    selected = create_target("first", "selected", metadata: %{"context_window" => 4096})
    fallback = create_target("second", "fallback", metadata: %{"context_window" => 65536})
    create_target("alias-provider", "fast", metadata: %{"context_window" => 1234})
    assert :ok = ModelAlias.add_provider("alias-provider")
    route = AutoModelRoute.get_by_model_and_surface("fast", :openai)

    for {target, priority} <- [{selected, 0}, {fallback, 1}] do
      {:ok, _target} =
        AutoModelTarget.create(%{
          auto_model_route_id: route.id,
          provider_model_surface_id: target.surface.id,
          priority: priority
        })
    end

    {:ok, _alias} = ModelAlias.put("coding", "fast")
    body = listing()

    for id <- ["fast", "coding"] do
      assert {:ok, provider, "selected"} = ModelResolver.resolve(:openai, id)
      assert provider.id == selected.provider.id
      assert data_entry(body, id)["metadata"]["context_window"] == 4096
    end

    {:ok, _} = ProviderModelSurface.update(selected.surface, %{enabled: false})
    body = listing()

    for id <- ["fast", "coding"] do
      assert {:ok, provider, "fallback"} = ModelResolver.resolve(:openai, id)
      assert provider.id == fallback.provider.id
      assert data_entry(body, id)["metadata"]["context_window"] == 65536
    end
  end

  test "Anthropic and chat-only entries remain in the model list" do
    create_target("anthropic", "claude",
      api_surface: :anthropic,
      metadata: %{"context_window" => 8192}
    )

    create_target("chat", "chat-only", native_protocols: [:openai_chat_completions])
    {:ok, _alias} = ModelAlias.put("writing", "claude")
    {:ok, _alias} = ModelAlias.put("chatting", "chat-only")
    body = listing()

    assert data_entry(body, "anthropic/claude")["metadata"]["context_window"] == 8192
    assert data_entry(body, "writing")["metadata"]["context_window"] == 8192
    assert data_entry(body, "chat/chat-only")
    assert data_entry(body, "chatting")
  end

  test "a chat-only selected alias target does not inherit Responses from a fallback" do
    selected = create_target("chat", "chat-only", native_protocols: [:openai_chat_completions])
    fallback = create_target("responses", "responses-only")
    route = AutoModelRoute.get_by_model_and_surface("fast", :openai)

    for {target, priority} <- [{selected, 0}, {fallback, 1}] do
      {:ok, _target} =
        AutoModelTarget.create(%{
          auto_model_route_id: route.id,
          provider_model_surface_id: target.surface.id,
          priority: priority
        })
    end

    {:ok, _alias} = ModelAlias.put("coding", "fast")
    body = listing()
    assert data_entry(body, "fast")
    assert data_entry(body, "coding")

    for id <- ["fast", "coding"] do
      assert {:ok, provider, "chat-only"} = ModelResolver.resolve(:openai, id)
      assert provider.id == selected.provider.id
    end
  end

  test "unknown model metadata preserves raw fields without invented context" do
    create_target("custom", "vision-reasoner", metadata: %{"unrecognized_limit" => 999})
    body = listing()
    metadata = data_entry(body, "custom/vision-reasoner")["metadata"]

    assert metadata == %{"raw" => %{"unrecognized_limit" => 999}}
    refute Map.has_key?(metadata, "context_window")
  end

  test "disabled providers, models, surfaces and APIs exclude their models and aliases" do
    for disabled <- [:provider, :model, :surface, :api] do
      target = create_target("disabled-#{disabled}", "model-#{disabled}")
      {:ok, _alias} = ModelAlias.put("alias-#{disabled}", target.model.model)

      result =
        case disabled do
          :provider -> Provider.update(target.provider, %{enabled: false})
          :model -> ProviderModel.update(target.model, %{enabled: false})
          :surface -> ProviderModelSurface.update(target.surface, %{enabled: false})
          :api -> ProviderApi.update(target.api, %{enabled: false})
        end

      assert {:ok, _} = result
    end

    assert listing()["data"] == []
  end

  test "disabled OpenAI surface falls back to enabled Anthropic metadata for data only" do
    target = create_target("dual", "shared", metadata: %{"context_window" => 4096})
    add_surface(target, :anthropic, %{"context_window" => 8192})
    {:ok, _} = ProviderModelSurface.update(target.surface, %{enabled: false})
    {:ok, _alias} = ModelAlias.put("writing", "shared")
    body = listing()

    for id <- ["dual/shared", "writing"] do
      assert data_entry(body, id)["metadata"]["context_window"] == 8192
    end
  end

  test "openai-codex preset remains listed in generic model data" do
    target = create_target("codex", "gpt-codex", preset_key: "openai-codex")
    {:ok, _alias} = ModelAlias.put("coding", target.model.model)
    body = listing()

    assert data_entry(body, "codex/gpt-codex")
    assert data_entry(body, "coding")
  end

  test "provider-specific Codex models and Responses endpoints remain transparent" do
    server = start_supervised!({Gaoxy.HTTP, plug: {CodexUpstream, []}, port: 0})
    %{local: {:ok, {_ip, port}}} = Gaoxy.info(server, :http)
    backend_base_url = "http://127.0.0.1:#{port}"
    previous_backend = Application.get_env(:backplane, :openai_codex_backend_base_url)
    Application.put_env(:backplane, :openai_codex_backend_base_url, backend_base_url)

    on_exit(fn ->
      if is_nil(previous_backend) do
        Application.delete_env(:backplane, :openai_codex_backend_base_url)
      else
        Application.put_env(:backplane, :openai_codex_backend_base_url, previous_backend)
      end
    end)

    target = create_target("codex", "gpt-codex", preset_key: "openai-codex")
    {:ok, _api} = ProviderApi.update(target.api, %{base_url: backend_base_url})
    assert data_entry(listing(), "codex/gpt-codex")

    models_response =
      conn(:get, "/v1/providers/codex/models")
      |> Backplane.LLM.ProxyPlug.call([])

    assert models_response.status == 200
    assert models_response.resp_body == ~s({"models":[{"slug":"gpt-codex"}]})

    request_body = ~s({"model":"gpt-codex","input":"unchanged"})

    responses_response =
      conn(:post, "/v1/providers/codex/responses", request_body)
      |> Backplane.LLM.ProxyPlug.call([])

    assert responses_response.status == 201
    assert responses_response.resp_body == request_body
  end

  defp client_list(path) do
    response = conn(:get, "/v1/model-catalog/" <> path) |> Backplane.LLM.ProxyPlug.call([])
    assert response.status == 200
    assert %{"models" => models} = body = Formata.JSON.decode!(response.resp_body)
    assert Map.keys(body) == ["models"]
    models
  end

  defp listing do
    ModelResolver.clear_cache()
    response = Router.call(conn(:get, "/v1/models"), Router.init([]))
    assert response.status == 200
    body = Formata.JSON.decode!(response.resp_body)
    assert Map.keys(body) |> Enum.sort() == ["data", "object"]
    assert body["object"] == "list"
    body
  end

  defp listing_with_query_count do
    handler_id = {__MODULE__, make_ref()}
    caller = self()

    :ok =
      :telemetry.attach(
        handler_id,
        [:backplane, :repo, :query],
        fn _event, _measurements, _metadata, _config ->
          if self() == caller, do: send(caller, {handler_id, :query})
        end,
        nil
      )

    try do
      body = listing()
      {body, drain_query_count(handler_id, 0)}
    after
      :telemetry.detach(handler_id)
    end
  end

  defp drain_query_count(handler_id, count) do
    receive do
      {^handler_id, :query} -> drain_query_count(handler_id, count + 1)
    after
      0 -> count
    end
  end

  defp data_entry(body, id), do: Enum.find(body["data"], &(&1["id"] == id))

  defp create_target(name, model_id, opts \\ []) do
    credential =
      if opts[:preset_key] == "openai-codex",
        do: "router-models-codex-cred",
        else: "router-models-cred"

    {:ok, provider} =
      Provider.create(%{name: name, preset_key: opts[:preset_key], credential: credential})

    api_surface = Keyword.get(opts, :api_surface, :openai)

    {:ok, api} =
      ProviderApi.create(%{
        provider_id: provider.id,
        api_surface: api_surface,
        base_url: "https://api.example.com/v1",
        native_protocols:
          Keyword.get(
            opts,
            :native_protocols,
            if(api_surface == :openai, do: [:openai_responses], else: [:anthropic_messages])
          )
      })

    {:ok, model} =
      ProviderModel.create(%{
        provider_id: provider.id,
        model: model_id,
        display_name: opts[:display_name],
        source: :manual,
        metadata: Keyword.get(opts, :metadata, %{})
      })

    {:ok, surface} =
      ProviderModelSurface.create(%{
        provider_model_id: model.id,
        provider_api_id: api.id,
        metadata: Keyword.get(opts, :surface_metadata, %{})
      })

    %{provider: provider, api: api, model: model, surface: surface}
  end

  defp add_surface(target, api_surface, metadata) do
    {:ok, api} =
      ProviderApi.create(%{
        provider_id: target.provider.id,
        api_surface: api_surface,
        base_url: "https://api.example.com"
      })

    {:ok, surface} =
      ProviderModelSurface.create(%{
        provider_model_id: target.model.id,
        provider_api_id: api.id,
        metadata: metadata
      })

    surface
  end
end
