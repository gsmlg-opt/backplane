defmodule Backplane.Admin.EmbeddingLiveTest do
  use Backplane.Admin.LiveCase, async: false

  import Phoenix.LiveViewTest

  alias Backplane.Embedding
  alias Backplane.OutboundProxies
  alias Backplane.LLM.{Provider, ProviderApi}
  alias Backplane.LLM.OpenAI.Service
  alias Backplane.Settings.Credentials

  setup do
    credential = "embedding-cred-#{System.unique_integer([:positive])}"
    {:ok, _} = Credentials.store(credential, "sk-private-embedding", "llm")
    %{credential: credential}
  end

  test "Embeddings configures an API separately from provider connections", %{
    conn: conn,
    credential: credential
  } do
    {:ok, provider} = Provider.create(%{name: "platform-embedding", credential: credential})

    {:ok, api} =
      ProviderApi.create(%{
        provider_id: provider.id,
        api_surface: :openai,
        base_url: "https://api.example.com/v1",
        native_protocols: []
      })

    {:ok, view, html} = live(conn, "/llama/embedding")
    assert html =~ "POST /v1/embeddings"
    assert has_element?(view, "#add-openai-service")
    assert has_element?(view, "#openai-services-empty")
    refute has_element?(view, "#embedding-provider-form")
    view |> element("#add-openai-service") |> render_click()
    assert has_element?(view, "#openai-service-form")
    refute has_element?(view, "#openai-service-form [name='service[credential]']")

    view
    |> form("#openai-service-form", %{
      service: %{
        provider_id: provider.id,
        model_policy: "passthrough",
        models_text: "",
        default_model: ""
      }
    })
    |> render_submit()

    assert [service] = Service.list(:embeddings)
    assert service.enabled
    assert service.model_policy == :passthrough
    assert service.models == []
    assert has_element?(view, "#openai-services-table", "Client-supplied model")
    assert has_element?(view, "#openai-services-table", "Configured")
    assert ProviderApi.get(api.id).native_protocols == []
    assert Provider.get(provider.id).credential == credential
    refute render(view) =~ "sk-private-embedding"
    view |> element("#toggle-service-#{service.id}") |> render_click()
    refute Service.get(service.id).enabled
    view |> element("#edit-service-#{service.id}") |> render_click()

    view
    |> form("#openai-service-form", %{
      service: %{
        model_policy: "allowlist",
        models_text: "text-embedding-3-small",
        default_model: "text-embedding-3-small"
      }
    })
    |> render_submit()

    assert %{enabled: false, models: ["text-embedding-3-small"]} = Service.get(service.id)
  end

  test "disabled APIs remain visible with their configured restriction", %{
    conn: conn,
    credential: credential
  } do
    {:ok, provider} = Provider.create(%{name: "restricted-embedding", credential: credential})

    {:ok, _} =
      ProviderApi.create(%{
        provider_id: provider.id,
        api_surface: :openai,
        base_url: "https://api.example.com/v1"
      })

    {:ok, _} =
      Service.create(%{
        provider_id: provider.id,
        kind: :embeddings,
        models: ["allowed-model"],
        enabled: false
      })

    {:ok, view, _html} = live(conn, "/llama/embedding")
    table = "#openai-services-table"
    assert has_element?(view, "#{table} td[data-label='Status']", "Disabled")

    assert has_element?(
             view,
             "#{table} td[data-label='Models']",
             "restricted-embedding/allowed-model"
           )

    assert has_element?(
             view,
             "#{table} td[data-label='Model policy'] [data-grid-value=allowlist]",
             "Allowlist"
           )

    refute has_element?(view, "#{table} tbody", "Client-supplied model")
  end

  test "standalone embedding connection forms save and clear a named outbound proxy", %{
    conn: conn,
    credential: credential
  } do
    {:ok, proxy} =
      OutboundProxies.save(%OutboundProxies{}, %{
        name: "Vector egress",
        url: "http://proxy.test:3128"
      })

    {:ok, view, _html} = live(conn, "/llama/embedding/connections")
    view |> element("#open-embedding-provider-modal") |> render_click()

    fields = %{
      name: "vector-remote",
      credential: credential,
      base_url: "https://vector.test",
      model: "vec",
      outbound_proxy_id: proxy.id
    }

    view |> form("#embedding-provider-form", provider: fields) |> render_submit()

    assert [provider] = Embedding.list_providers()
    assert provider.outbound_proxy_id == proxy.id
    [model] = provider.models
    assert has_element?(view, "#embedding-models-table th:nth-child(2)", "Display name")
    assert has_element?(view, "#embedding-models-table td:nth-child(1)", "vector-remote/vec")
    assert has_element?(view, "#embedding-models-table th:nth-child(5)", "Provider status")

    assert has_element?(
             view,
             "#embedding-models-table td:nth-child(5) [data-grid-value='true']",
             "Enabled"
           )

    assert has_element?(view, "#embedding-models-table th:nth-child(6)", "Model status")

    assert has_element?(
             view,
             "#embedding-models-table td:nth-child(6) [data-grid-value='true']",
             "Enabled"
           )

    view |> element("#edit-embedding-model-#{model.id}") |> render_click()

    assert has_element?(
             view,
             "select[name='provider[outbound_proxy_id]'] option[value='#{proxy.id}'][selected]"
           )

    view
    |> form("#embedding-provider-form", provider: %{outbound_proxy_id: ""})
    |> render_submit()

    assert [%{outbound_proxy_id: nil}] = Embedding.list_providers()
    assert {:ok, _deleted} = OutboundProxies.delete(proxy)
  end

  test "retains existing embedding connections as a read-only compatibility inventory", %{
    conn: conn,
    credential: credential
  } do
    {:ok, _} =
      Embedding.create_provider_with_model(%{
        "name" => "legacy-embedding",
        "credential" => credential,
        "enabled" => "true",
        "base_url" => "https://api.example.com/v1",
        "model" => "legacy-model",
        "model_enabled" => "true",
        "default_headers" => "{}",
        "metadata" => "{}"
      })

    {:ok, view, html} = live(conn, "/llama/embedding")
    assert has_element?(view, "#legacy-embedding-models-table")
    assert html =~ "legacy-embedding/legacy-model"
    refute has_element?(view, "button[phx-click='edit_provider']")
    refute has_element?(view, "button[phx-click='delete_provider']")
  end
end
