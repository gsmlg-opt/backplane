defmodule Backplane.EmbeddingTest do
  use BackplaneLlama.DataCase, async: false

  alias Backplane.Embedding
  alias Backplane.LLM.{OpenAI.Service, Provider, ProviderApi}
  alias Backplane.Settings.Credentials

  setup do
    credential = "embedding-context-cred-#{System.unique_integer([:positive])}"
    {:ok, _credential} = Credentials.store(credential, "sk-embedding-test", "llm")

    {:ok, credential: credential}
  end

  test "creates, lists, and resolves enabled embedding models", %{credential: credential} do
    {:ok, _result} =
      Embedding.create_provider_with_model(%{
        "name" => "embedding-context",
        "credential" => credential,
        "enabled" => "true",
        "base_url" => "https://api.example.com/v1",
        "default_headers" => ~s({"x-provider": "embedding"}),
        "model" => "text-embedding-3-small",
        "display_name" => "Text Embedding 3 Small",
        "model_enabled" => "true",
        "metadata" => ~s({"dimensions": 1536})
      })

    [model] = Embedding.list_enabled_models()

    assert Embedding.model_id(model) == "embedding-context/text-embedding-3-small"
    assert model.provider.name == "embedding-context"

    assert {:ok, provider, "text-embedding-3-small"} =
             Embedding.resolve_model("embedding-context/text-embedding-3-small")

    assert provider.base_url == "https://api.example.com/v1"
  end

  test "does not list disabled embedding providers", %{credential: credential} do
    {:ok, _result} =
      Embedding.create_provider_with_model(%{
        "name" => "embedding-disabled-provider",
        "credential" => credential,
        "enabled" => "false",
        "base_url" => "https://api.example.com/v1",
        "default_headers" => "{}",
        "model" => "text-embedding-disabled",
        "display_name" => "",
        "model_enabled" => "true",
        "metadata" => "{}"
      })

    assert Embedding.list_enabled_models() == []

    assert {:error, :no_provider} =
             Embedding.resolve_model("embedding-disabled-provider/text-embedding-disabled")
  end

  test "only verified sizes survive, and late probes cannot overwrite an edit", %{
    credential: credential
  } do
    attrs = %{
      "name" => "model-sizes",
      "credential" => credential,
      "enabled" => true,
      "base_url" => "https://example.invalid/v1",
      "model" => "org/one",
      "model_enabled" => true,
      "metadata" => ~s({"dimensions":2560}),
      "output_dimensions" => 512
    }

    {:ok, %{model: original}} = Embedding.create_provider_with_model(attrs)
    assert original.output_dimensions == nil
    assert original.native_dimensions == nil
    assert {:error, :invalid_embedding_dimensions} = Embedding.set_dimensions(original, 512, 768)
    assert :ok = Embedding.set_dimensions(original, nil, 768)
    measured = Embedding.get_enabled_model("model-sizes/org/one")
    assert :ok = Embedding.set_dimensions(measured, 256, 256)
    assert {:error, :embedding_model_changed} = Embedding.set_dimensions(measured, nil, 768)
    assert %{native_dimensions: 768, output_dimensions: 256} = Embedding.get_model(original.id)

    {:ok, _} = Embedding.update_provider_with_model(original, %{attrs | "model" => "org/two"})

    assert %{native_dimensions: nil, output_dimensions: nil} =
             Embedding.get_enabled_model("model-sizes/org/two")

    assert {:error, :embedding_model_changed} = Embedding.set_dimensions(measured, 384, 384)
  end

  test "updates an embedding provider and model together", %{credential: credential} do
    {:ok, %{model: model}} =
      Embedding.create_provider_with_model(%{
        "name" => "embedding-edit",
        "credential" => credential,
        "enabled" => "true",
        "base_url" => "https://api.example.com/v1",
        "default_headers" => "{}",
        "model" => "text-embedding-3-small",
        "display_name" => "Text Embedding 3 Small",
        "model_enabled" => "true",
        "metadata" => "{}"
      })

    assert {:ok, %{provider: provider, model: updated_model}} =
             Embedding.update_provider_with_model(model, %{
               "name" => "embedding-edited",
               "credential" => credential,
               "enabled" => "true",
               "base_url" => "https://api.example.com/v2/",
               "default_headers" => ~s({"x-provider": "edited"}),
               "model" => "text-embedding-3-large",
               "display_name" => "Text Embedding 3 Large",
               "model_enabled" => "true",
               "metadata" => ~s({"dimensions": 3072})
             })

    assert provider.name == "embedding-edited"
    assert provider.base_url == "https://api.example.com/v2"
    assert provider.default_headers == %{"x-provider" => "edited"}
    assert updated_model.model == "text-embedding-3-large"
    assert updated_model.display_name == "Text Embedding 3 Large"
    assert updated_model.metadata == %{"dimensions" => 3072}

    assert {:error, :no_provider} =
             Embedding.resolve_model("embedding-edit/text-embedding-3-small")

    assert {:ok, _provider, "text-embedding-3-large"} =
             Embedding.resolve_model("embedding-edited/text-embedding-3-large")
  end

  test "soft delete disables and excludes embedding providers", %{credential: credential} do
    {:ok, %{provider: provider}} =
      Embedding.create_provider_with_model(%{
        "name" => "embedding-delete",
        "credential" => credential,
        "enabled" => "true",
        "base_url" => "https://api.example.com/v1",
        "default_headers" => "{}",
        "model" => "text-embedding-3-small",
        "display_name" => "",
        "model_enabled" => "true",
        "metadata" => "{}"
      })

    assert [_model] = Embedding.list_enabled_models()
    assert {:ok, deleted} = Embedding.soft_delete_provider(provider)
    assert deleted.enabled == false
    assert %DateTime{} = deleted.deleted_at
    assert Embedding.list_enabled_models() == []
  end

  test "builds OpenAI-compatible embedding auth headers", %{credential: credential} do
    {:ok, _result} =
      Embedding.create_provider_with_model(%{
        "name" => "embedding-auth",
        "credential" => credential,
        "enabled" => "true",
        "base_url" => "https://api.example.com/v1",
        "default_headers" => ~s({"x-org-id": "org-123"}),
        "model" => "text-embedding-3-small",
        "display_name" => "",
        "model_enabled" => "true",
        "metadata" => "{}"
      })

    assert {:ok, provider, _raw_model} =
             Embedding.resolve_model("embedding-auth/text-embedding-3-small")

    assert {:ok, headers} = Embedding.build_auth_headers(provider)
    assert {"authorization", "Bearer sk-embedding-test"} in headers
    assert {"x-org-id", "org-123"} in headers
  end

  test "migrated embedding aliases use the canonical provider connection and policy", %{
    credential: credential
  } do
    {:ok, %{provider: legacy}} =
      Embedding.create_provider_with_model(%{
        "name" => "retained-embedding-prefix",
        "credential" => credential,
        "enabled" => "true",
        "base_url" => "https://old.example.com/v1",
        "model" => "embedding-a",
        "model_enabled" => "true"
      })

    {:ok, canonical} =
      Backplane.LLM.Provider.create(%{name: "canonical-embedding", credential: credential})

    {:ok, api} =
      Backplane.LLM.ProviderApi.create(%{
        provider_id: canonical.id,
        api_surface: :openai,
        base_url: "https://new.example.com/v1"
      })

    {:ok, service} =
      Backplane.LLM.OpenAI.Service.create(%{
        provider_id: canonical.id,
        kind: :embeddings,
        models: ["embedding-a"]
      })

    legacy |> Ecto.Changeset.change(llm_provider_id: canonical.id) |> Repo.update!()

    assert {:ok, route} = Embedding.native_route("retained-embedding-prefix/embedding-a")
    assert route.provider.id == canonical.id
    assert route.api.id == api.id
    assert route.requested_model == "retained-embedding-prefix/embedding-a"
    assert route.raw_model == "embedding-a"

    {:ok, _unrelated} =
      Backplane.LLM.Provider.create(%{
        name: "retained-embedding-prefix",
        credential: credential
      })

    assert {:ok, %{provider: %{id: canonical_id}}} =
             Embedding.native_route("retained-embedding-prefix/embedding-a")

    assert canonical_id == canonical.id

    assert {:ok, effective_provider, "embedding-a"} =
             Embedding.resolve_model("retained-embedding-prefix/embedding-a")

    assert effective_provider.base_url == "https://new.example.com/v1"

    replacement_credential = "#{credential}-replacement"
    {:ok, _} = Credentials.store(replacement_credential, "replacement-key", "llm")
    {:ok, _} = Backplane.LLM.Provider.update(canonical, %{credential: replacement_credential})

    {:ok, _} =
      Backplane.LLM.ProviderApi.update(api, %{base_url: "https://updated.example.com/v1"})

    assert {:ok, updated_provider, "embedding-a"} =
             Embedding.resolve_model("retained-embedding-prefix/embedding-a")

    assert updated_provider.base_url == "https://updated.example.com/v1"
    assert {:ok, headers} = Embedding.build_auth_headers(updated_provider)
    assert {"authorization", "Bearer replacement-key"} in headers

    assert {:error, :model_unavailable} =
             Embedding.native_route("retained-embedding-prefix/not-allowed")

    {:ok, _} = Backplane.LLM.OpenAI.Service.update(service, %{enabled: false})

    assert {:error, :model_unavailable} =
             Embedding.native_route("retained-embedding-prefix/embedding-a")

    assert {:error, :no_provider} =
             Embedding.resolve_model("retained-embedding-prefix/embedding-a")
  end

  defp native_service(credential, name, options) do
    {:ok, provider} = Provider.create(%{name: name, credential: credential})

    {:ok, api} =
      ProviderApi.create(%{
        provider_id: provider.id,
        api_surface: :openai,
        base_url: "https://example.invalid/v1"
      })

    {:ok, service} =
      Service.create(Map.merge(options, %{kind: :embeddings, provider_id: provider.id}))

    {provider, api, service}
  end

  test "native catalog and resolution require an eligible service, API and provider", %{
    credential: credential
  } do
    {provider, api, service} =
      native_service(credential, "vectors", %{models: ["org/a", "org/b"]})

    assert %{models: ["vectors/org/a", "vectors/org/b"], passthrough: []} = Embedding.catalog()
    assert {:ok, %{llm_provider_id: id}, "org/a"} = Embedding.resolve_model("vectors/org/a")
    assert id == provider.id
    assert {:error, :no_provider} = Embedding.resolve_model("vectors/unknown")
    assert {:error, :no_provider} = Embedding.resolve_legacy_model("vectors/org/a")

    {:ok, disabled} = ProviderApi.update(api, %{enabled: false})
    assert Embedding.catalog().models == []
    assert is_nil(Embedding.routed_model("vectors/org/a"))
    {:ok, _} = ProviderApi.update(disabled, %{enabled: true})

    {:ok, _} = Service.update(service, %{models: ["org/c"]})
    assert Embedding.catalog().models == ["vectors/org/c"]
    assert {:error, :no_provider} = Embedding.resolve_model("vectors/org/a")

    {:ok, _} = Provider.soft_delete(provider)
    assert Embedding.catalog().models == []
    assert {:error, :no_provider} = Embedding.resolve_model("vectors/org/c")
  end

  test "linked aliases use the current native model list and share its measured sizes", %{
    credential: credential
  } do
    {:ok, %{provider: legacy}} =
      Embedding.create_provider_with_model(%{
        "name" => "alias",
        "credential" => credential,
        "enabled" => true,
        "model" => "obsolete",
        "model_enabled" => true,
        "base_url" => "https://example.invalid/v1"
      })

    {provider, _, service} = native_service(credential, "canonical", %{models: ["new"]})
    legacy |> Ecto.Changeset.change(llm_provider_id: provider.id) |> Repo.update!()

    assert Embedding.catalog().models == ["alias/new", "canonical/new"]
    refute Embedding.routed_model("alias/obsolete")
    alias_model = Embedding.routed_model("alias/new")
    assert alias_model == Embedding.routed_model("canonical/new")
    assert :ok = Embedding.set_dimensions(alias_model, nil, 768)
    assert {:error, :embedding_model_changed} = Embedding.set_dimensions(alias_model, 256, 256)
    assert %{native_dimensions: 768} = measured = Embedding.routed_model("canonical/new")
    assert :ok = Embedding.set_dimensions(measured, 256, 256)
    assert %{native_dimensions: 768, output_dimensions: 256} = Embedding.routed_model("alias/new")
    assert {:error, :embedding_model_changed} = Embedding.set_dimensions(measured, nil, 768)

    {:ok, _} = Service.delete(service)
    refute Embedding.routed_model("alias/new")
    assert Embedding.catalog().models == []
    assert {:error, :embedding_model_changed} = Embedding.set_dimensions(measured, 256, 256)
  end

  test "migration copies dimensions only for models served by the linked service", %{
    credential: credential
  } do
    alias Backplane.Repo.Migrations.StoreEmbeddingServiceDimensions

    Code.require_file(
      Application.app_dir(
        :backplane_system,
        "priv/repo/migrations/20261229000004_store_embedding_service_dimensions.exs"
      )
    )

    {provider, _, service} =
      native_service(credential, "native", %{models: ["allowed", "disabled"]})

    {:ok, %{provider: legacy, model: model}} =
      Embedding.create_provider_with_model(%{
        "name" => "legacy",
        "credential" => credential,
        "enabled" => true,
        "base_url" => "https://example.invalid/v1",
        "model" => "allowed",
        "model_enabled" => true
      })

    legacy |> Ecto.Changeset.change(llm_provider_id: provider.id) |> Repo.update!()

    model
    |> Ecto.Changeset.change(native_dimensions: 768, output_dimensions: 256)
    |> Repo.update!()

    prefix = "service_sizes_#{System.unique_integer([:positive])}"
    Repo.query!(~s|CREATE SCHEMA "#{prefix}"|)

    for table <- ~w(llm_providers llm_openai_services embedding_providers embedding_models) do
      Repo.query!(~s|CREATE TABLE "#{prefix}"."#{table}" (LIKE "#{table}" INCLUDING ALL)|)
      Repo.query!(~s|INSERT INTO "#{prefix}"."#{table}" SELECT * FROM "#{table}"|)
    end

    Repo.query!("""
    INSERT INTO "#{prefix}".embedding_models (id, provider_id, model, enabled, metadata, native_dimensions, inserted_at, updated_at)
    SELECT gen_random_uuid(), provider_id, extra.name, extra.enabled, '{}', 1024, now(), now()
    FROM "#{prefix}".embedding_models CROSS JOIN (VALUES ('retired', true), ('disabled', false)) AS extra(name, enabled)
    """)

    migrate = fn operation ->
      Ecto.Migration.Runner.run(
        Repo,
        Repo.config(),
        20_261_229_000_004,
        StoreEmbeddingServiceDimensions,
        :forward,
        operation,
        operation,
        prefix: prefix,
        log: false
      )
    end

    for _ <- 1..2 do
      migrate.(:up)
      expected = [[service.id, provider.id, "allowed", 768, 256]]

      assert Repo.query!(
               "SELECT service_id::text, provider_id::text, model, native_dimensions, output_dimensions FROM #{prefix}.embedding_service_models"
             ).rows == expected

      Repo.query!("DELETE FROM #{prefix}.llm_openai_services")
      assert Repo.query!("SELECT count(*) FROM #{prefix}.embedding_service_models").rows == [[0]]
      migrate.(:down)
      Repo.query!("INSERT INTO #{prefix}.llm_openai_services SELECT * FROM llm_openai_services")
    end

    assert Embedding.get_model(model.id).output_dimensions == 256
  end

  test "passthrough advertises its default and preserves explicit nested model names", %{
    credential: credential
  } do
    {_, _, service} =
      native_service(credential, "custom", %{
        model_policy: :passthrough,
        default_model: "org/default"
      })

    assert %{models: ["custom/org/default"], passthrough: ["custom"]} = Embedding.catalog()
    assert {:ok, _, "org/other"} = Embedding.resolve_model("custom/org/other")
    assert {:ok, %{name: "custom"}, "simple"} = Embedding.resolve_model("simple")
    assert {:ok, %{name: "custom"}, "org/other"} = Embedding.resolve_model("org/other")
    old = Embedding.routed_model("custom/org/other")
    {:ok, _} = Service.update(service, %{model_policy: :allowlist, models: ["org/default"]})
    assert {:error, :embedding_model_changed} = Embedding.set_dimensions(old, nil, 256)
    assert {:error, :no_provider} = Embedding.resolve_model("custom/org/other")
    assert Embedding.catalog().passthrough == []
  end
end
