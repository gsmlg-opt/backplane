defmodule Backplane.Admin.MemoryConfigLiveTest do
  use Backplane.Admin.LiveCase, async: false

  alias Backplane.Settings
  alias Backplane.Settings.Credentials

  defmodule EmbeddingProvider do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, owner) do
      {:ok, body, conn} = read_body(conn)
      params = Formata.JSON.decode!(body)
      send(owner, {:embedding_request, conn.request_path, params})
      conn = put_resp_content_type(conn, "application/json")

      case params["dimensions"] do
        2560 ->
          send_resp(conn, 400, ~s({"error":{"message":"sensitive provider details"}}))

        size ->
          # Some providers silently ignore unsupported dimensions.
          actual = if size == 256, do: size, else: 768
          data = [%{index: 0, embedding: List.duplicate(0.25, actual)}]
          send_resp(conn, 200, Formata.JSON.encode!(%{data: data}))
      end
    end
  end

  test "selection discovers native output and verifies each override before saving", %{conn: conn} do
    {:ok, listener} =
      Gaoxy.HTTP.start_link(plug: {EmbeddingProvider, self()}, ip: {127, 0, 0, 1}, port: 0)

    %{local: {:ok, {_ip, port}}} = Gaoxy.info(listener, :http)
    on_exit(fn -> if Process.alive?(listener), do: Gaoxy.stop(listener) end)
    {:ok, _} = Credentials.store("embedding-probe", "synthetic", "llm")

    {:ok, %{model: model}} =
      Backplane.Embedding.create_provider_with_model(%{
        "name" => "ollama",
        "credential" => "embedding-probe",
        "base_url" => "http://127.0.0.1:#{port}/v1",
        "enabled" => true,
        "model" => "embeddinggemma-2:latest",
        "model_enabled" => true,
        "metadata" => ~s({"dimensions":2560})
      })

    {:ok, view, _} = live(conn, "/memory/config?q=dimensions")
    refute_received {:embedding_request, _, _}
    refute has_element?(view, "#memory-embedding-dimensions-form")

    view
    |> form("#memory-config-form-memory-embed_model",
      setting: %{value: "ollama/embeddinggemma-2:latest"}
    )
    |> render_submit()

    render_async(view)

    assert_received {:embedding_request, "/v1/embeddings",
                     %{"model" => "embeddinggemma-2:latest"} = body}

    refute Map.has_key?(body, "dimensions")
    assert has_element?(view, "#memory-embedding-dimensions", "768 dimensions (native)")

    assert %{output_dimensions: nil, native_dimensions: 768} =
             Backplane.Embedding.get_model(model.id)

    save_dimensions(view, "256")
    assert_received {:embedding_request, _, %{"dimensions" => 256}}
    assert has_element?(view, "#memory-embedding-dimensions", "256 dimensions (override)")

    assert %{output_dimensions: 256, native_dimensions: 768} =
             Backplane.Embedding.get_model(model.id)

    for {value, error} <- [
          {"2560", "rejected 2560 dimensions (HTTP 400)"},
          {"384", "returned 768 dimensions instead of 384"}
        ] do
      html = save_dimensions(view, value)
      refute html =~ "sensitive provider details"
      assert has_element?(view, "#memory-embedding-dimensions-input-errors", error)

      assert has_element?(
               view,
               "#memory-embedding-dimensions-input[value='#{value}'][aria-invalid=true]"
             )

      assert has_element?(view, "#memory-embedding-dimensions", "256 dimensions (override)")
      assert Backplane.Embedding.get_model(model.id).output_dimensions == 256
    end

    assert_received {:embedding_request, _, %{"dimensions" => 2560}}
    assert_received {:embedding_request, _, %{"dimensions" => 384}}

    for invalid <- ["0", "-1", "1.5", "16001"] do
      save_dimensions(view, invalid)
      assert has_element?(view, "#memory-embedding-dimensions-input-errors", "whole number")
    end

    render_submit(view, "set-dimensions", %{"dimensions" => %{"key" => "stale", "value" => "256"}})

    assert has_element?(view, "#config-mutation-error", "embedding model changed")
    refute_received {:embedding_request, _, _}
    assert Backplane.Embedding.get_model(model.id).output_dimensions == 256

    save_dimensions(view, "")
    assert_received {:embedding_request, _, params}
    refute Map.has_key?(params, "dimensions")
    assert has_element?(view, "#memory-embedding-dimensions", "768 dimensions (native)")
    refute has_element?(view, "#memory-embedding-dimensions-input-errors")
    assert Backplane.Embedding.get_model(model.id).output_dimensions == nil
  end

  defp save_dimensions(view, value) do
    view
    |> form("#memory-embedding-dimensions-form", dimensions: %{value: value})
    |> render_submit()
  end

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
        native_protocols: [:openai_responses],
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
    assert has_element?(view, "#route-memory-llm_model", "no enabled Responses")
    assert has_element?(view, "option[value='missing-provider/model']", "unavailable")
    assert render(view) =~ "persisted across restart"

    render_submit(view, "set-setting", %{
      "setting" => %{"key" => "memory.llm_model", "value" => ""}
    })

    assert Settings.get("memory.llm_model") == nil
    assert render(view) =~ "No model selected"
  end

  test "switching the processing API refreshes compatible routes and preserves the configured model",
       %{conn: conn} do
    alias Backplane.LLM.{Provider, ProviderApi, ProviderModel, ProviderModelSurface}
    {:ok, _} = Credentials.store("memory-switch-key", "synthetic", "llm")
    {:ok, provider} = Provider.create(%{name: "mem-switch", credential: "memory-switch-key"})

    for {api, protocol, name} <- [
          {:openai, :openai_chat_completions, "legacy"},
          {:anthropic, :anthropic_messages, "claude"}
        ] do
      {:ok, surface} =
        ProviderApi.create(%{
          provider_id: provider.id,
          api_surface: api,
          native_protocols: [protocol],
          base_url: "https://example.invalid"
        })

      {:ok, model} =
        ProviderModel.create(%{provider_id: provider.id, model: name, source: :manual})

      {:ok, _} =
        ProviderModelSurface.create(%{provider_model_id: model.id, provider_api_id: surface.id})
    end

    :ets.insert(:backplane_settings, {"memory.llm_model", "mem-switch/claude"})
    {:ok, view, _} = live(conn, "/memory/config")
    select = "#memory-config-value-memory-llm_api"
    assert has_element?(view, "#memory-setting-memory-llm_api", "Default (Responses)")
    assert has_element?(view, "#{select} option[value=responses][selected]", "Responses")
    assert has_element?(view, "#{select} option[value=messages]", "Messages")
    refute has_element?(view, "#{select} option:nth-child(3)")
    refute has_element?(view, "option[value='mem-switch/legacy']")
    assert has_element?(view, "option[value='mem-switch/claude']", "unavailable")
    assert has_element?(view, "#route-memory-llm_model", "no enabled Responses")

    view
    |> form("#memory-config-form-memory-llm_api", setting: %{value: "messages"})
    |> render_submit()

    assert Settings.get("memory.llm_api") == "messages"
    assert Settings.get("memory.llm_model") == "mem-switch/claude"
    assert has_element?(view, "#route-memory-llm_model", "Route resolved: mem-switch / claude")
    refute has_element?(view, "option[value='mem-switch/claude']", "unavailable")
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
