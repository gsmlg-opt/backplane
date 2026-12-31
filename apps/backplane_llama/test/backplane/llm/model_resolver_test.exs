defmodule Backplane.LLM.ModelResolverTest do
  use BackplaneLlama.DataCase, async: false

  alias Backplane.LLM.{
    CodexCatalogEntry,
    ModelAlias,
    ModelResolver,
    Provider,
    ProviderApi,
    ProviderModel,
    ProviderModelSurface
  }

  alias Backplane.Repo
  alias Backplane.Settings.Credentials

  setup do
    Credentials.store("resolver-anthropic-cred", "sk-ant-test-key", "llm")
    Credentials.store("resolver-openai-cred", "sk-openai-test-key", "llm")
    ModelResolver.clear_cache()
    :ok = Backplane.Settings.set(ModelAlias.setting_key(), %{})
    :ok = Backplane.Settings.set(ModelAlias.provider_setting_key(), [])
    :ok
  end

  describe "resolve/2 - prefixed" do
    test "resolves provider_name/model to provider and raw model" do
      provider = create_provider_model("anthropic-provider", :anthropic, "claude-sonnet")

      assert {:ok, resolved_provider, raw_model} =
               ModelResolver.resolve(:anthropic, "anthropic-provider/claude-sonnet")

      assert resolved_provider.id == provider.id
      assert raw_model == "claude-sonnet"
    end

    test "resolves model casing and forwards the canonical model name" do
      provider = create_provider_model("minimax", :openai, "MiniMax-M3.1-Flash")

      assert {:ok, resolved, "MiniMax-M3.1-Flash"} =
               ModelResolver.resolve(:openai, "MINIMAX/minimax-m3.1-flash")

      assert resolved.id == provider.id

      assert {:error, :api_type_mismatch, ^provider} =
               ModelResolver.resolve(:anthropic, "minimax/minimax-m3.1-flash")
    end

    test "requires an exact ID when stored models differ only by case" do
      provider = create_provider_model("minimax", :openai, "MiniMax-M3.1-Flash")
      {:ok, _} = ProviderModel.create(%{provider_id: provider.id, model: "minimax-m3.1-flash"})
      add_provider_surface(provider, :anthropic, "minimax-m3.1-flash")

      assert {:error, :no_provider} =
               ModelResolver.resolve(:openai, "minimax/MINIMAX-M3.1-FLASH")

      assert {:ok, _, "MiniMax-M3.1-Flash"} =
               ModelResolver.resolve(:openai, "minimax/MiniMax-M3.1-Flash")

      assert {:error, :api_type_mismatch, ^provider} =
               ModelResolver.resolve(:openai, "minimax/minimax-m3.1-flash")
    end

    test "returns :no_provider for unknown provider name" do
      assert {:error, :no_provider} =
               ModelResolver.resolve(:anthropic, "nonexistent-provider/claude-sonnet")
    end

    test "returns :no_provider for known provider but unknown model" do
      create_provider_model("anthropic-provider", :anthropic, "claude-sonnet")

      assert {:error, :no_provider} =
               ModelResolver.resolve(:anthropic, "anthropic-provider/unknown-model")
    end

    test "returns :api_type_mismatch when API surface differs" do
      provider = create_provider_model("anthropic-provider", :anthropic, "claude-sonnet")

      assert {:error, :api_type_mismatch, ^provider} =
               ModelResolver.resolve(:openai, "anthropic-provider/claude-sonnet")
    end

    test "resolves each requested native surface when the model is exposed through multiple APIs" do
      provider = create_provider_model("multi-surface-provider", :openai, "gpt-4o")
      add_provider_surface(provider, :anthropic, "gpt-4o")

      assert {:ok, openai_provider, "gpt-4o"} =
               ModelResolver.resolve(:openai, "multi-surface-provider/gpt-4o")

      assert openai_provider.id == provider.id

      assert {:ok, anthropic_provider, "gpt-4o"} =
               ModelResolver.resolve(:anthropic, "multi-surface-provider/gpt-4o")

      assert anthropic_provider.id == provider.id
    end

    test "skips disabled providers" do
      provider = create_provider_model("anthropic-provider", :anthropic, "claude-sonnet")
      {:ok, _} = Provider.update(provider, %{enabled: false})

      assert {:error, :no_provider} =
               ModelResolver.resolve(:anthropic, "anthropic-provider/claude-sonnet")
    end

    test "skips soft-deleted providers" do
      provider = create_provider_model("anthropic-provider", :anthropic, "claude-sonnet")
      {:ok, _} = Provider.soft_delete(provider)

      assert {:error, :no_provider} =
               ModelResolver.resolve(:anthropic, "anthropic-provider/claude-sonnet")
    end
  end

  describe "resolve/2 - alias" do
    test "qualified targets select only the named provider for same-name aliases" do
      create_provider_model("aaa-other", :openai, "gpt-5.6-terra")
      provider = create_provider_model("sub2api", :openai, "gpt-5.6-terra")
      {:ok, _} = ModelAlias.put("gpt-5.6-terra", "sub2api/gpt-5.6-terra")
      assert {:ok, resolved, "gpt-5.6-terra"} = ModelResolver.resolve(:openai, "gpt-5.6-terra")
      assert resolved.id == provider.id
      assert {:error, :no_provider} = ModelResolver.resolve(:anthropic, "gpt-5.6-terra")
    end

    test "resolves custom alias to provider model target" do
      provider = create_provider_model("openai-provider", :openai, "gpt-4o-mini")
      {:ok, _} = ModelAlias.put("coding", "gpt-4o-mini")

      assert {:ok, resolved_provider, raw_model} = ModelResolver.resolve(:openai, "coding")
      assert resolved_provider.id == provider.id
      assert raw_model == "gpt-4o-mini"
    end

    test "resolves every model in a configured provider without its namespace" do
      provider = create_provider_model("provider-aliases", :openai, "MiniMax-M3.1-Flash")
      assert :ok = ModelAlias.add_provider("provider-aliases")

      assert {:ok, resolved_provider, "MiniMax-M3.1-Flash"} =
               ModelResolver.resolve(:openai, "minimax-m3.1-flash")

      assert resolved_provider.id == provider.id
    end

    test "skips provider aliases when the configured provider is disabled" do
      provider = create_provider_model("disabled-provider-aliases", :openai, "gpt-disabled")
      assert :ok = ModelAlias.add_provider(provider.name)
      {:ok, _} = Provider.update(provider, %{enabled: false})

      assert {:error, :no_provider} = ModelResolver.resolve(:openai, "gpt-disabled")
    end

    test "returns :no_provider for unknown alias" do
      assert {:error, :no_provider} = ModelResolver.resolve(:openai, "nonexistent-alias")
    end

    test "returns :no_provider when alias target has no matching API surface" do
      create_provider_model("openai-provider", :openai, "gpt-4o-mini")
      {:ok, _} = ModelAlias.put("coding", "gpt-4o-mini")

      assert {:error, :no_provider} = ModelResolver.resolve(:anthropic, "coding")
    end

    test "skips aliases for disabled providers" do
      provider = create_provider_model("openai-provider", :openai, "gpt-4o-mini")
      {:ok, _} = ModelAlias.put("coding", "gpt-4o-mini")
      {:ok, _} = Provider.update(provider, %{enabled: false})

      assert {:error, :no_provider} = ModelResolver.resolve(:openai, "coding")
    end

    test "ignores published Codex catalog snapshots and follows ModelAlias provider routing" do
      codex = create_codex_provider_model("openai-codex", "gpt-6.3-astra")
      openai = create_provider_model("openai", :openai, "gpt-6.3-astra")

      Repo.insert!(%CodexCatalogEntry{
        catalog: :codex,
        public_model_id: "gpt-6.3-astra",
        source_model: "#{codex.name}/gpt-6.3-astra",
        display_name: "GPT-6.3-Astra",
        priority: 1,
        metadata: %{"codex_raw" => %{"slug" => "gpt-6.3-astra"}},
        enabled: true
      })

      ModelResolver.clear_cache()

      assert {:error, :no_provider} = ModelResolver.resolve(:openai, "gpt-6.3-astra")

      assert {:ok, resolved_codex, "gpt-6.3-astra"} =
               ModelResolver.resolve(:openai, "openai-codex/gpt-6.3-astra")

      assert resolved_codex.id == codex.id

      assert :ok = ModelAlias.add_provider("openai-codex")
      ModelResolver.clear_cache()

      assert {:ok, resolved_first, "gpt-6.3-astra"} =
               ModelResolver.resolve(:openai, "gpt-6.3-astra")

      assert resolved_first.id == codex.id

      assert :ok = ModelAlias.remove_provider("openai-codex")
      assert :ok = ModelAlias.add_provider("openai")
      ModelResolver.clear_cache()

      assert {:ok, resolved_second, "gpt-6.3-astra"} =
               ModelResolver.resolve(:openai, "gpt-6.3-astra")

      assert resolved_second.id == openai.id
    end
  end

  describe "resolve/2 - no fallback" do
    test "unprefixed non-alias returns :no_provider" do
      create_provider_model("anthropic-provider", :anthropic, "claude-sonnet")

      assert {:error, :no_provider} = ModelResolver.resolve(:anthropic, "claude-sonnet")
    end
  end

  describe "cache" do
    test "invalidates on provider change via PubSub" do
      provider = create_provider_model("anthropic-provider", :anthropic, "claude-sonnet")

      assert {:ok, _provider, _model} =
               ModelResolver.resolve(:anthropic, "anthropic-provider/claude-sonnet")

      {:ok, _} = Provider.update(provider, %{enabled: false})
      Process.sleep(50)

      assert {:error, :no_provider} =
               ModelResolver.resolve(:anthropic, "anthropic-provider/claude-sonnet")
    end
  end

  defp create_provider_model(name, api_surface, model_id) do
    credential =
      case api_surface do
        :anthropic -> "resolver-anthropic-cred"
        :openai -> "resolver-openai-cred"
      end

    {:ok, provider} =
      Provider.create(%{
        name: name,
        credential: credential
      })

    {:ok, api} =
      ProviderApi.create(%{
        provider_id: provider.id,
        api_surface: api_surface,
        base_url: "https://api.example.com/v1"
      })

    {:ok, model} =
      ProviderModel.create(%{
        provider_id: provider.id,
        model: model_id,
        source: :manual
      })

    {:ok, _surface} =
      ProviderModelSurface.create(%{
        provider_model_id: model.id,
        provider_api_id: api.id,
        enabled: true
      })

    provider
  end

  defp create_codex_provider_model(name, model_id) do
    credential = "resolver-codex-cred-#{System.unique_integer([:positive])}"

    {:ok, _} =
      Credentials.store_device_token(
        credential,
        "openai_oauth",
        %{
          "type" => "codex_device_oauth",
          "access_token" => "codex-access-token",
          "refresh_token" => "codex-refresh-token",
          "expires_at" => System.system_time(:millisecond) + 3_600_000
        },
        %{"account_id" => "codex-account"}
      )

    {:ok, provider} =
      Provider.create(%{
        name: name,
        credential: credential,
        preset_key: "openai-codex"
      })

    {:ok, api} =
      ProviderApi.create(%{
        provider_id: provider.id,
        api_surface: :openai,
        base_url: "https://chatgpt.com/backend-api/codex",
        native_protocols: [:openai_responses]
      })

    {:ok, model} =
      ProviderModel.create(%{
        provider_id: provider.id,
        model: model_id,
        source: :discovered
      })

    {:ok, _surface} =
      ProviderModelSurface.create(%{
        provider_model_id: model.id,
        provider_api_id: api.id,
        enabled: true
      })

    provider
  end

  defp add_provider_surface(provider, api_surface, model_id) do
    {:ok, api} =
      ProviderApi.create(%{
        provider_id: provider.id,
        api_surface: api_surface,
        base_url: "https://api.example.com/v1"
      })

    model =
      ProviderModel
      |> Ecto.Query.where([model], model.provider_id == ^provider.id and model.model == ^model_id)
      |> Backplane.Repo.one!()

    {:ok, _surface} =
      ProviderModelSurface.create(%{
        provider_model_id: model.id,
        provider_api_id: api.id,
        enabled: true
      })
  end
end
