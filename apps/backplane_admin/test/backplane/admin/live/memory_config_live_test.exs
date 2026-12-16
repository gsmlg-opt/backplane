defmodule Backplane.Admin.MemoryConfigLiveTest do
  use Backplane.Admin.LiveCase, async: false

  alias Backplane.Settings
  alias Backplane.Settings.Credentials

  test "embedding selection and readiness use the embedding registry", %{conn: conn} do
    {:ok, _} = Credentials.store("memory-config-embed-credential", "synthetic-upstream", "llm")

    {:ok, %{provider: embedding_provider, model: model}} =
      Backplane.Embedding.create_provider_with_model(%{
        "name" => "memory-config-embed",
        "credential" => "memory-config-embed-credential",
        "base_url" => "https://example.invalid/v1",
        "enabled" => true,
        "model" => "embedding-only",
        "model_enabled" => true,
        "metadata" => ~s({"dimensions":2560})
      })

    {:ok, provider} =
      Backplane.LLM.Provider.create(%{
        name: "memory-config-llm-only",
        credential: "memory-config-embed-credential"
      })

    {:ok, api} =
      Backplane.LLM.ProviderApi.create(%{
        provider_id: provider.id,
        api_surface: :openai,
        base_url: "https://example.invalid/v1"
      })

    {:ok, llm_model} =
      Backplane.LLM.ProviderModel.create(%{
        provider_id: provider.id,
        model: "llm-only",
        source: :manual
      })

    {:ok, _} =
      Backplane.LLM.ProviderModelSurface.create(%{
        provider_model_id: llm_model.id,
        provider_api_id: api.id
      })

    embedding_id = Backplane.Embedding.model_id(%{model | provider: embedding_provider})
    embedding_keys = ~w(memory.embed_model)
    llm_id = "memory-config-llm-only/llm-only"

    for key <- embedding_keys, do: :ets.insert(:backplane_settings, {key, embedding_id})
    :ets.insert(:backplane_settings, {"memory.recall_relevance_vector_model", "retired-model"})

    {:ok, view, _} = live(conn, "/memory/config?q=Embedding+model")
    refute has_element?(view, "option[value='memory-config-llm-only/llm-only']")
    refute has_element?(view, "#memory-config-value-memory-recall_relevance_vector_model")
    refute has_element?(view, "option[value='retired-model']")

    for key <- embedding_keys do
      id = String.replace(key, ".", "-")
      selector = "#memory-config-value-#{id}"
      assert has_element?(view, "#{selector} option[value='#{embedding_id}']", embedding_id)
      refute has_element?(view, "#{selector} option[value='#{embedding_id}']", "unavailable")
      refute has_element?(view, "#{selector} option[value='#{llm_id}']")
      assert has_element?(view, "#route-#{id}", "Route resolved: memory-config-embed")
      assert has_element?(view, "#route-#{id}", "request health unverified")
    end

    for key <- embedding_keys do
      id = String.replace(key, ".", "-")

      render_submit(view, "set-setting", %{"setting" => %{"key" => key, "value" => llm_id}})

      assert Settings.get(key) == llm_id
      assert has_element?(view, "#route-#{id}", "no enabled embedding provider route")

      assert has_element?(
               view,
               "#memory-config-value-#{id} option[value='#{llm_id}']",
               "unavailable"
             )
    end

    render_change(view, "filter", %{"filters" => %{"q" => "model"}})

    for key <- ~w(memory.llm_model) do
      id = String.replace(key, ".", "-")
      selector = "#memory-config-value-#{id}"
      assert has_element?(view, "#{selector} option[value='#{llm_id}']", llm_id)
      refute has_element?(view, "#{selector} option[value='#{llm_id}']", "unavailable")
      refute has_element?(view, "#{selector} option[value='#{embedding_id}']")

      render_submit(view, "set-setting", %{"setting" => %{"key" => key, "value" => llm_id}})

      assert Settings.get(key) == llm_id
      assert has_element?(view, "#route-#{id}", "Route resolved: memory-config-llm-only")
      assert has_element?(view, "#route-#{id}", "request health unverified")
    end
  end

  setup do
    snapshot = :ets.tab2list(:backplane_settings)

    on_exit(fn ->
      :ets.delete_all_objects(:backplane_settings)
      :ets.insert(:backplane_settings, snapshot)
    end)

    :ok
  end

  test "configuration exposes only the retained memory controls", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/memory/config")

    for key <-
          ~w(services.memory.enabled memory.session_stale_after_seconds memory.event_gap_grace_seconds) do
      assert has_element?(view, "#memory-config-value-#{String.replace(key, ".", "-")}")
    end

    for key <-
          ~w(host_sync.enabled pipeline.enabled recall.enabled session_summary.enabled fact_extraction.enabled) do
      refute has_element?(view, "#memory-config-value-memory-#{String.replace(key, ".", "-")}")
    end
  end

  test "model readiness is explicit and unavailable selected models remain visible", %{conn: conn} do
    :ets.insert(:backplane_settings, {"memory.llm_model", "missing-provider/model"})
    {:ok, view, _} = live(conn, "/memory/config?q=Processing+model")
    assert has_element?(view, "#route-memory-llm_model", "no enabled OpenAI-compatible")
    assert has_element?(view, "option[value='missing-provider/model']", "unavailable")
    assert render(view) =~ "persisted across restart"

    render_submit(view, "set-setting", %{
      "setting" => %{"key" => "memory.llm_model", "value" => ""}
    })

    assert Settings.get("memory.llm_model") == nil
    assert render(view) =~ "No model selected"
  end

  test "internal model calls have no gateway credential selector", %{conn: conn} do
    {:ok, view, html} = live(conn, "/memory/config")
    refute html =~ "Gateway resource credential"
    refute has_element?(view, "#memory-config-form-memory-proxy-credential")
    refute html =~ "memory.proxy_credential"
  end

  test "service toggle explains live discovery", %{conn: conn} do
    {:ok, view, _} = live(conn, "/memory/config?q=Memory+service")
    assert render(view) =~ "Live; updates tool and prompt discovery"
    assert has_element?(view, "#memory-config-table.settings-list .settings-section")

    assert has_element?(
             view,
             "#memory-config-form-services-memory-enabled[phx-submit='set-setting']"
           )

    refute has_element?(view, "#memory-config-form-services-memory-enabled[phx-change]")
    assert has_element?(view, "#memory-config-value-services-memory-enabled[role=switch]")

    view
    |> form("#memory-config-form-services-memory-enabled", %{"setting" => %{"value" => "false"}})
    |> render_submit()

    assert Settings.get("services.memory.enabled") == false
    refute has_element?(view, "#memory-config-value-services-memory-enabled[checked]")

    assert has_element?(
             view,
             "#memory-setting-services-memory-enabled .settings-row-title",
             "Effective state"
           )
  end

  test "lists the distillation scheduling settings", %{conn: conn} do
    {:ok, view, _} = live(conn, "/memory/config")

    for key <- ~w(memory.distill_delay_seconds memory.distill_max_concurrency) do
      assert has_element?(view, "#memory-config-value-#{String.replace(key, ".", "-")}")
    end
  end
end
