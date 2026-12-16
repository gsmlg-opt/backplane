defmodule Backplane.Admin.OpenAIProxyLiveTest do
  use Backplane.Admin.LiveCase, async: false

  alias Backplane.Admin.Audit
  alias Backplane.LLM.{Provider, ProviderApi}
  alias Backplane.LLM.OpenAI.Service
  alias Backplane.Settings.Credentials

  setup do
    credential = "openai-config-#{System.unique_integer([:positive])}"
    {:ok, _} = Credentials.store(credential, "upstream-secret-never-render", "llm")
    {:ok, provider} = Provider.create(%{name: "native-openai", credential: credential})

    {:ok, _} =
      ProviderApi.create(%{
        provider_id: provider.id,
        api_surface: :openai,
        base_url: "https://api.openai.com/v1"
      })

    %{provider: provider, credential: credential}
  end

  for {kind, title} <- [
        decisions: "OpenAI Decisions",
        images: "OpenAI Images",
        speech: "OpenAI Text to Speech",
        transcription: "OpenAI Transcription",
        realtime: "OpenAI Realtime",
        live: "OpenAI Live"
      ] do
    test "#{kind} has its own configuration menu", %{conn: conn} do
      {:ok, view, html} = live(conn, "/llama/openai/#{unquote(kind)}")
      assert has_element?(view, "h1", unquote(title))
      assert has_element?(view, "#add-openai-service", "Add")
      refute has_element?(view, "#openai-service-form")
      refute has_element?(view, "#openai-service-modal")
      view |> element("#add-openai-service") |> render_click()
      assert has_element?(view, "dialog#openai-service-modal", "Add route")
      assert has_element?(view, "#openai-service-modal #openai-service-form")
      refute has_element?(view, "#openai-service-form [name='service[enabled]']")
      render_click(view, "cancel")
      refute has_element?(view, "#openai-service-modal")
      assert html =~ "LLM Proxy"
      refute html =~ ">API Proxy<"
      refute html =~ "upstream-secret-never-render"
    end
  end

  test "creates, edits, toggles and deletes a capability without changing another", %{
    conn: conn,
    provider: provider,
    credential: credential
  } do
    {:ok, speech} =
      Service.create(%{
        kind: :speech,
        provider_id: provider.id,
        models: ["speech-model"],
        enabled: false
      })

    {:ok, view, _} = live(conn, "/llama/openai/decisions")
    view |> element("#add-openai-service") |> render_click()

    html =
      view |> form("#openai-service-form", %{service: params(provider.id)}) |> render_submit()

    assert html =~ "API proxy configuration saved"
    refute has_element?(view, "#openai-service-modal")
    assert [service] = Service.list(:decisions)
    assert service.models == ["decision-model", "decision-model-2"]
    assert service.default_model == "decision-model"
    assert service.enabled
    assert has_element?(view, "#openai-services-table", "native-openai/decision-model")
    assert has_element?(view, "#openai-services-table th:nth-child(2)", "Credential")
    assert has_element?(view, "#openai-services-table td:nth-child(2)", credential)
    refute has_element?(view, "#openai-services-table td:nth-child(1)", credential)
    assert has_element?(view, "#openai-services-table th:nth-child(3)", "Model policy")
    assert has_element?(view, "#openai-services-table td:nth-child(3)", "Allowlist")
    assert has_element?(view, "#openai-services-table th:nth-child(5)", "Default model")
    assert has_element?(view, "#openai-services-table td:nth-child(5)", "decision-model")
    refute has_element?(view, "#openai-services-table td:nth-child(4)", "Default:")
    assert html =~ credential
    refute html =~ "upstream-secret-never-render"
    refute Service.get(speech.id).enabled

    assert has_element?(
             view,
             "#toggle-service-#{service.id}[aria-label='Disable native-openai route'] svg"
           )

    view |> element("#toggle-service-#{service.id}") |> render_click()
    refute Service.get(service.id).enabled

    assert has_element?(
             view,
             "#toggle-service-#{service.id}[aria-label='Enable native-openai route'] svg"
           )

    assert has_element?(view, "#edit-service-#{service.id} svg")
    assert has_element?(view, "#delete-service-#{service.id} svg")

    view |> element("#edit-service-#{service.id}") |> render_click()
    assert has_element?(view, "dialog#openai-service-modal", "Edit route")
    refute has_element?(view, "#openai-service-form [name='service[enabled]']")

    view
    |> form("#openai-service-form", %{
      service:
        Map.merge(params(provider.id), %{
          "models_text" => "new-model",
          "default_model" => "new-model"
        })
    })
    |> render_submit()

    refute has_element?(view, "#openai-service-modal")
    assert Service.get(service.id).models == ["new-model"]
    refute Service.get(service.id).enabled
    assert Service.get(speech.id).models == ["speech-model"]
    view |> element("#delete-service-#{service.id}") |> render_click()
    assert Service.list(:decisions) == []

    events = Audit.list()

    assert Enum.sort(Enum.map(events, & &1.action)) ==
             Enum.sort(
               ~w(openai_service.create openai_service.toggle openai_service.update openai_service.delete)
             )

    refute inspect(events) =~ credential
    refute inspect(events) =~ "upstream-secret-never-render"
  end

  test "rejects invalid defaults and keeps submitted values", %{conn: conn, provider: provider} do
    {:ok, view, _} = live(conn, "/llama/openai/images")
    view |> element("#add-openai-service") |> render_click()

    view
    |> form("#openai-service-form", %{
      service: Map.put(params(provider.id), "default_model", "not-allowed")
    })
    |> render_submit()

    assert has_element?(view, "dialog#openai-service-modal")
    assert has_element?(view, "#openai-service-errors", "default_model")
    assert has_element?(view, "input[name='service[default_model]'][value='not-allowed']")
    assert Service.list(:images) == []
    assert Audit.list() == []

    render_click(view, "cancel")
    refute has_element?(view, "#openai-service-modal")
    view |> element("#add-openai-service") |> render_click()
    refute has_element?(view, "#openai-service-errors")
    assert has_element?(view, "input[name='service[default_model]'][value='']")
  end

  test "cancelling an edit leaves the route unchanged and Add opens a fresh form", %{
    conn: conn,
    provider: provider
  } do
    {:ok, service} =
      Service.create(%{kind: :images, provider_id: provider.id, models: ["image-model"]})

    {:ok, view, _} = live(conn, "/llama/openai/images")
    view |> element("#edit-service-#{service.id}") |> render_click()
    assert has_element?(view, "textarea[name='service[models_text]']", "image-model")
    render_click(view, "cancel")
    refute has_element?(view, "#openai-service-modal")
    assert Service.get(service.id).models == ["image-model"]

    view |> element("#add-openai-service") |> render_click()
    assert has_element?(view, "#openai-service-modal", "Add route")
    refute has_element?(view, "textarea[name='service[models_text]']", "image-model")
    assert Audit.list() == []
  end

  test "forged IDs cannot mutate another capability", %{conn: conn, provider: provider} do
    {:ok, service} =
      Service.create(%{kind: :images, provider_id: provider.id, models: ["image-model"]})

    {:ok, view, _} = live(conn, "/llama/openai/decisions")
    render_click(view, "edit", %{"id" => service.id})
    render_click(view, "toggle", %{"id" => service.id})
    render_click(view, "delete", %{"id" => service.id})
    render_click(view, "edit", %{"id" => "invalid-id"})
    assert Service.get(service.id).models == ["image-model"]
    assert Service.get(service.id).enabled
    assert Audit.list() == []
  end

  test "new routes default to enabled and form submissions cannot change enabled state", %{
    conn: conn,
    provider: provider
  } do
    for kind <- [:decisions, :images, :speech, :transcription, :realtime, :live] do
      {:ok, view, _} = live(conn, "/llama/openai/#{kind}")
      view |> element("#add-openai-service") |> render_click()

      render_submit(view, "save", %{"service" => Map.put(params(provider.id), "enabled", "false")})

      assert [service] = Service.list(kind)
      assert service.enabled
      view |> element("#toggle-service-#{service.id}") |> render_click()
      refute Service.get(service.id).enabled
      view |> element("#edit-service-#{service.id}") |> render_click()
      render_submit(view, "save", %{"service" => Map.put(params(provider.id), "enabled", "true")})
      refute Service.get(service.id).enabled
      view |> element("#toggle-service-#{service.id}") |> render_click()
      assert Service.get(service.id).enabled
    end
  end

  test "passthrough needs no catalog and image operations are independent", %{
    conn: conn,
    provider: provider
  } do
    {:ok, view, _} = live(conn, "/llama/openai/images")
    view |> element("#add-openai-service") |> render_click()

    view
    |> form("#openai-service-form", %{
      service: %{
        provider_id: provider.id,
        model_policy: "passthrough",
        models_text: "",
        default_model: "",
        image_generation_enabled: "false",
        image_edit_enabled: "true"
      }
    })
    |> render_submit()

    assert [service] = Service.list(:images)
    assert service.models == []
    assert service.model_policy == :passthrough
    refute service.image_generation_enabled
    assert service.image_edit_enabled
    assert has_element?(view, "#openai-services-table th:nth-child(8)", "Generation")

    assert has_element?(
             view,
             "#openai-services-table td:nth-child(8) [data-grid-value='false']",
             "Disabled"
           )

    assert has_element?(view, "#openai-services-table th:nth-child(9)", "Image editing")

    assert has_element?(
             view,
             "#openai-services-table td:nth-child(9) [data-grid-value='true']",
             "Enabled"
           )

    refute has_element?(view, "#openai-services-table td:nth-child(7)", "Generation")
    assert [] = Backplane.LLM.ProviderModel.list_for_provider(provider.id)

    assert {:error, :model_unavailable} =
             Service.resolve(:images, "native-openai/arbitrary-image", :image_generation)

    assert {:ok, _} = Service.resolve(:images, "native-openai/arbitrary-image", :image_edit)

    {:ok, _} = Service.update(service, %{models: ["inactive-allowlist-entry"]})
    render_click(view, "refresh_grid")

    assert has_element?(
             view,
             "#openai-services-table td[data-label='Model policy']",
             "Client-supplied model"
           )

    refute has_element?(
             view,
             "#openai-services-table td[data-label='Models']",
             "inactive-allowlist-entry"
           )
  end

  test "Images can configure Codex OAuth without probing and shows the last MCP result", %{
    conn: conn
  } do
    owner = self()

    {:ok, listener} =
      Gaoxy.HTTP.start_link(plug: {__MODULE__.Probe, owner}, ip: {127, 0, 0, 1}, port: 0)

    %{local: {:ok, {_ip, port}}} = Gaoxy.info(listener, :http)
    on_exit(fn -> if Process.alive?(listener), do: Gaoxy.stop(listener) end)

    {:ok, _} =
      Credentials.store_device_token("images-ui-test", "openai_oauth", %{
        "type" => "codex_device_oauth",
        "access_token" => "private-image-test-token",
        "refresh_token" => "test-refresh",
        "expires_at" => System.system_time(:millisecond) + 3_600_000
      })

    {:ok, provider} =
      Provider.create(%{
        name: "codex-images-test",
        preset_key: "openai-codex",
        credential: "images-ui-test"
      })

    {:ok, _} =
      ProviderApi.create(%{
        provider_id: provider.id,
        api_surface: :openai,
        base_url: "http://127.0.0.1:#{port}/backend-api/codex"
      })

    {:ok, view, _} = live(conn, "/llama/openai/images")
    view |> element("#add-openai-service") |> render_click()
    assert has_element?(view, "option[value='#{provider.id}']", provider.name)
    view |> form("#openai-service-form", %{service: params(provider.id)}) |> render_submit()
    assert has_element?(view, "#openai-services-table", "Codex Images")
    assert has_element?(view, "#openai-services-table", "Upstream image access unverified")
    [service] = Service.list(:images)

    Backplane.Repo.insert!(%Backplane.LLM.Images.Operation{
      owner: "test-owner",
      idempotency_key: "private-idem",
      authorization: %{},
      fingerprint: "test-digest",
      payload: "private test payload",
      action: "generate",
      route: %{"backend" => "codex", "model" => "decision-model", "service_id" => service.id},
      relations: %{},
      input_ids: [],
      output_id: Ecto.UUID.generate(),
      status: "failed",
      submission_state: "response_received",
      error_code: "upstream_unauthorized",
      expires_at: DateTime.add(DateTime.utc_now(), 90, :day)
    })

    {:ok, reloaded, html} = live(conn, "/llama/openai/images")
    assert has_element?(reloaded, "#openai-services-table", "Last MCP operation")
    assert has_element?(reloaded, "#openai-services-table td:nth-child(10)", "codex")
    assert has_element?(reloaded, "#openai-services-table td:nth-child(11)", "decision-model")
    assert has_element?(reloaded, "#openai-services-table td:nth-child(12)", "generate")
    assert has_element?(reloaded, "#openai-services-table td:nth-child(13)", "failed")
    assert has_element?(reloaded, "#openai-services-table td:nth-child(14) time[datetime]")

    assert has_element?(
             reloaded,
             "#openai-services-table td:nth-child(15)",
             "upstream_unauthorized"
           )

    refute has_element?(
             reloaded,
             "#openai-services-table td:nth-child(7)",
             "upstream_unauthorized"
           )

    assert html =~ "upstream_unauthorized"
    refute html =~ "private-idem"
    refute html =~ "private test payload"
    refute html =~ "private-image-test-token"

    {:ok, speech, _} = live(conn, "/llama/openai/speech")
    speech |> element("#add-openai-service") |> render_click()
    refute has_element?(speech, "option[value='#{provider.id}']")
    refute_received :probe
  end

  defmodule Probe do
    def init(owner), do: owner

    def call(conn, owner) do
      send(owner, :probe)
      Plug.Conn.send_resp(conn, 418, "unexpected probe")
    end
  end

  test "Realtime modal separates session budgets from HTTP bodies and preserves state", %{
    conn: conn,
    provider: provider
  } do
    {:ok, view, _} = live(conn, "/llama/openai/realtime")
    view |> element("#add-openai-service") |> render_click()

    assert has_element?(
             view,
             "input[name='service[realtime_max_input_bytes]'][value='536870912']"
           )

    assert has_element?(
             view,
             "input[name='service[realtime_max_output_bytes]'][value='536870912']"
           )

    assert has_element?(view, "label", "Cumulative WebSocket input (bytes)")
    assert has_element?(view, "label", "Maximum HTTP request body (bytes)")
    assert render(view) =~ "Queue limits bound memory independently"

    view
    |> form("#openai-service-form", %{
      service:
        Map.merge(params(provider.id), %{
          "realtime_max_input_bytes" => "0",
          "realtime_max_output_bytes" => "600000000"
        })
    })
    |> render_submit()

    assert has_element?(view, "dialog#openai-service-modal")
    assert has_element?(view, "#openai-service-errors", "realtime_max_input_bytes")

    assert has_element?(
             view,
             "input[name='service[realtime_max_output_bytes]'][value='600000000']"
           )

    view
    |> form("#openai-service-form", %{
      service:
        Map.merge(params(provider.id), %{
          "realtime_max_input_bytes" => "50000000",
          "realtime_max_output_bytes" => "100000000"
        })
    })
    |> render_submit()

    assert [service] = Service.list(:realtime)
    assert service.enabled
    assert service.realtime_max_input_bytes == 50_000_000
    assert service.realtime_max_output_bytes == 100_000_000
    view |> element("#toggle-service-#{service.id}") |> render_click()
    view |> element("#edit-service-#{service.id}") |> render_click()
    assert has_element?(view, "input[name='service[realtime_max_input_bytes]'][value='50000000']")

    view
    |> form("#openai-service-form", %{
      service:
        Map.merge(params(provider.id), %{
          "realtime_max_input_bytes" => "536870912",
          "realtime_max_output_bytes" => "536870912"
        })
    })
    |> render_submit()

    updated = Service.get(service.id)
    refute updated.enabled
    assert updated.realtime_max_input_bytes == 536_870_912
    assert updated.max_request_bytes == 50_000_000
    refute has_element?(view, "dialog#openai-service-modal")
  end

  test "previous API Proxy addresses redirect into Llama", %{conn: conn} do
    assert conn |> get("/api-proxy/audio") |> redirected_to() == "/llama/audio"
    assert conn |> get("/api-proxy/embeddings") |> redirected_to() == "/llama/embedding"

    for kind <- ~w(decisions images speech transcription realtime) do
      assert conn |> get("/api-proxy/openai/#{kind}") |> redirected_to() ==
               "/llama/openai/#{kind}"
    end

    assert conn |> get("/api-proxy/openai/unknown") |> response(404) == "not found"
  end

  defp params(provider_id) do
    %{
      "provider_id" => provider_id,
      "model_policy" => "allowlist",
      "models_text" => "decision-model\ndecision-model-2",
      "default_model" => "decision-model",
      "request_timeout_ms" => "120000",
      "max_request_bytes" => "50000000",
      "max_response_bytes" => "100000000"
    }
  end
end
