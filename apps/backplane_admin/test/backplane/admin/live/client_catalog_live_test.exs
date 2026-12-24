defmodule Backplane.Admin.ClientCatalogLiveTest do
  use Backplane.Admin.LiveCase, async: false

  alias Backplane.Admin.Audit

  alias Backplane.LLM.{
    ClientCatalog,
    CodexCatalog,
    ModelResolver,
    Provider,
    ProviderApi,
    ProviderModel,
    ProviderModelSurface
  }

  alias Backplane.Settings.Credentials

  @sigma "/llama/model-catalog/sigma"
  @synapsis "/llama/model-catalog/synapsis"

  setup do
    ModelResolver.clear_cache()
    on_exit(&ModelResolver.clear_cache/0)

    {:ok, _} = Credentials.store("catalog-ui", "fixture-key", "llm")
    {:ok, provider} = Provider.create(%{name: "catalog-ui", credential: "catalog-ui"})

    for {surface, protocol} <- [openai: :openai_responses, anthropic: :anthropic_messages],
        into: %{} do
      {:ok, api} =
        ProviderApi.create(%{
          provider_id: provider.id,
          api_surface: surface,
          native_protocols: [protocol],
          base_url: "https://example.test/v1"
        })

      {surface, api}
    end
  end

  test "one menu links three catalogs with independent creation and discovery", %{conn: conn} do
    {:ok, view, html} = live(conn, @sigma)
    assert has_element?(view, "h1", "Model Catalog")
    assert has_element?(view, "#catalog-tab-sigma[aria-current=page]")
    assert has_element?(view, "#catalog-url", "/v1/model-catalog/sigma")
    assert has_element?(view, "#catalog-empty a[href='/llama/llm']", "Configure LLM models")
    assert_server_page_grid!(view, "#model-catalog-table-grid", "q", ["status", "protocol"])
    assert has_element?(view, "#model-catalog-table-grid[data-show-empty='true']")
    assert has_element?(view, "[data-grid-toolbar] #catalog-add:not([disabled])")
    assert has_element?(view, "[data-grid-toolbar] #catalog-import:not([disabled])")
    assert has_element?(view, "[data-grid-toolbar] #catalog-export[disabled]")
    assert has_element?(view, "#catalog-copy-selected[disabled]")
    refute html =~ "Codex Catalog"
    refute html =~ "data-icon-missing"
    refute has_element?(view, "#catalog-providers")
    refute has_element?(view, "#catalog-provider")
    refute has_element?(view, "#catalog-provider-dialog")
    render_click(view, "open-providers")
    refute has_element?(view, "#catalog-provider-dialog")

    for path <- [@sigma, @synapsis, "/llama/model-catalog"] do
      assert has_element?(view, "#model-catalog-tabs a[href='#{path}']")
    end
  end

  test "the form preloads the chosen route and keeps invalid inputs until corrected or cancelled",
       %{conn: conn, openai: api} do
    add_model(api, "open")
    {:ok, view, _} = live(conn, @sigma)
    click(view, "#catalog-add")
    assert has_element?(view, "#catalog-routes option[value='catalog-ui/open']")
    refute has_element?(view, "#catalog-model-form [name='model[enabled]']")
    change_model(view, %{"slug" => "catalog-ui/open"})
    assert has_element?(view, "#model_display_name[value='Model open']")
    assert has_element?(view, "#model_context_window[value='32000']")
    refute render(view) =~ "private-instructions"
    refute render(view) =~ "fixture-key"

    attrs = %{
      "display_name" => "Custom",
      "description" => "For writing",
      "context_window" => "10000",
      "priority" => "4",
      "supported_reasoning_levels" => "low, high",
      "default_reasoning_level" => "missing"
    }

    submit_model(view, attrs)
    assert has_element?(view, "#catalog-editor [role='alert']", "default effort")
    assert has_element?(view, "#model_display_name[value='Custom']")
    assert CodexCatalog.list(:sigma) == []
    click(view, "#catalog-editor-cancel")
    click(view, "#catalog-add")
    refute render(view) =~ "Custom"
    refute has_element?(view, "#catalog-editor [role='alert']")
    change_model(view, %{"slug" => "catalog-ui/open"})
    submit_model(view, Map.put(attrs, "default_reasoning_level", "high"))
    refute has_element?(view, "#catalog-editor")
    assert [entry] = CodexCatalog.list(:sigma)
    assert entry.enabled
    assert Audit.count(%{action: "model_catalog.add", target_id: entry.id}) == 1

    assert [
             %{
               "slug" => "catalog-ui/open",
               "display_name" => "Custom",
               "context_window" => 10_000,
               "priority" => 4,
               "description" => "For writing",
               "default_reasoning_level" => "high",
               "supported_reasoning_levels" => [%{"effort" => "low"}, %{"effort" => "high"}]
             }
           ] = published(:sigma)

    assert published(:synapsis) == []
    assert published(:codex) == []

    click(view, "#catalog-toggle-#{entry.id}")
    click(view, "#catalog-confirm-action")
    assert published(:sigma) == []
    click(view, "#catalog-edit-#{entry.id}")
    assert has_element?(view, "#model_slug[readonly]")
    submit_model(view, %{"display_name" => "Revised"})
    assert [%{enabled: false, display_name: "Revised"}] = CodexCatalog.list(:sigma)
    click(view, "#catalog-toggle-#{entry.id}")
    click(view, "#catalog-confirm-action")
    assert [%{"display_name" => "Revised"}] = published(:sigma)
    refute has_element?(view, "#catalog-delete-#{entry.id}[data-confirm]")
    click(view, "#catalog-delete-#{entry.id}")
    click(view, "#catalog-confirm-action")
    assert CodexCatalog.list(:sigma) == []
  end

  test "editing a descriptor preserves nested provider data and round trips all sections", %{
    conn: conn,
    openai: api
  } do
    add_model(api, "one")

    entry =
      save(:sigma, "one", %{
        "supported_reasoning_levels" => [
          %{"effort" => "high", "description" => "Original", "provider_hint" => 3}
        ],
        "truncation_policy" => %{"mode" => "bytes", "limit" => 512, "extra" => true},
        "supports_search_tool" => true,
        "max_context_window" => 64_000,
        "custom" => %{"original" => true}
      })

    {:ok, view, _} = live(conn, @sigma)
    click(view, "#catalog-edit-#{entry.id}")
    assert has_element?(view, "#model_supported_in_api[checked]")
    assert has_element?(view, "#model_supports_search_tool[checked]")
    refute has_element?(view, "#model_node_repl_disabled[checked]")
    refute render(view) =~ "private-instructions"

    submit_model(view, %{
      "visibility" => "hide",
      "max_context_window" => "",
      "auto_compact_token_limit" => "24000",
      "effective_context_window_percent" => "85",
      "truncation_mode" => "tokens",
      "truncation_limit" => "2048",
      "default_reasoning_level" => "high",
      "effort_descriptions" => %{Base.url_encode64("high", padding: false) => "Careful"},
      "support_verbosity" => true,
      "default_verbosity" => "high",
      "shell_type" => "disabled",
      "supports_search_tool" => false,
      "node_repl_disabled" => true,
      "experimental_supported_tools" => ~s(["tool_a"]),
      "base_instructions" => "  Keep spacing\n",
      "model_messages" => ~s({"instructions_template":"Hello"}),
      "include_apps_usage_instructions" => true,
      "service_tiers" => ~s([{"id":"fast"}]),
      "additional_speed_tiers" => ~s(["fast"]),
      "available_access_programs" => ~s({"trial":true}),
      "extensions" => ~s({"custom":{"revised":true}})
    })

    refute has_element?(view, "#catalog-editor")

    assert [
             %{
               "visibility" => "hide",
               "supported_in_api" => true,
               "max_context_window" => nil,
               "auto_compact_token_limit" => 24_000,
               "effective_context_window_percent" => 85,
               "truncation_policy" => %{"mode" => "tokens", "limit" => 2048, "extra" => true},
               "default_reasoning_level" => "high",
               "supported_reasoning_levels" => [
                 %{"effort" => "high", "description" => "Careful", "provider_hint" => 3}
               ],
               "support_verbosity" => true,
               "default_verbosity" => "high",
               "shell_type" => "disabled",
               "supports_search_tool" => false,
               "node_repl_disabled" => true,
               "experimental_supported_tools" => ["tool_a"],
               "base_instructions" => "  Keep spacing\n",
               "model_messages" => %{"instructions_template" => "Hello"},
               "include_apps_usage_instructions" => true,
               "service_tiers" => [%{"id" => "fast"}],
               "additional_speed_tiers" => ["fast"],
               "available_access_programs" => %{"trial" => true},
               "custom" => %{"revised" => true}
             } = model
           ] = published(:sigma)

    click(view, "#catalog-edit-#{entry.id}")
    submit_model(view, %{})
    assert [^model] = export_models(view)
  end

  test "invalid JSON and reserved extension fields keep edits in the modal until corrected", %{
    conn: conn,
    openai: api
  } do
    add_model(api, "one")
    entry = save(:sigma, "one")
    {:ok, view, _} = live(conn, @sigma)
    click(view, "#catalog-edit-#{entry.id}")
    submit_model(view, %{"display_name" => "Revised", "model_messages" => "{invalid"})
    assert has_element?(view, "#catalog-editor-error", "model_messages")
    assert has_element?(view, "#model_model_messages", "{invalid")
    assert has_element?(view, "#model_display_name[value='Revised']")
    submit_model(view, %{"model_messages" => "{}", "service_tiers" => ~s(["fast"])})
    assert has_element?(view, "#catalog-editor-error", "service_tiers")
    submit_model(view, %{"service_tiers" => "[]", "extensions" => ~s({"slug":"other"})})
    assert has_element?(view, "#catalog-editor-error", "additional model fields")
    assert [%{"display_name" => "Model one"}] = published(:sigma)
    submit_model(view, %{"extensions" => ~s({"extra":123})})
    refute has_element?(view, "#catalog-editor")
    assert [%{"display_name" => "Revised", "extra" => 123}] = published(:sigma)
  end

  test "single copy permits editing the destination without touching the original", %{
    conn: conn,
    openai: api
  } do
    add_model(api, "one")
    add_model(api, "two")
    entry = save(:sigma, "one")
    {:ok, view, _} = live(conn, @sigma)
    click(view, "#catalog-copy-#{entry.id}")
    assert has_element?(view, "#catalog-copy-destination")

    form(view, "#catalog-model-form", %{
      "destination" => "synapsis",
      "model" => %{"display_name" => "New name"}
    })
    |> render_submit()

    assert [%{"display_name" => "New name"}] = published(:synapsis)
    assert [%{"display_name" => "Model one"}] = published(:sigma)
    click(view, "#catalog-copy-#{entry.id}")
    form(view, "#catalog-model-form", %{"destination" => "sigma"}) |> render_submit()
    assert has_element?(view, "#catalog-editor [role='alert']", "already contains")

    form(view, "#catalog-model-form", %{
      "destination" => "sigma",
      "model" => %{"slug" => "catalog-ui/two"}
    })
    |> render_submit()

    assert Enum.map(published(:sigma), & &1["slug"]) == ["catalog-ui/one", "catalog-ui/two"]
    assert published(:codex) == []
  end

  test "row confirmations are cancellable, single use and bound to the current action", %{
    conn: conn,
    openai: api
  } do
    add_model(api, "confirm")

    for {catalog, path} <- [sigma: @sigma, synapsis: @synapsis] do
      entry = save(catalog, "confirm")
      {:ok, view, _} = live(conn, path)
      click(view, "#catalog-toggle-#{entry.id}")

      assert has_element?(
               view,
               "#catalog-confirm-dialog[phx-hook='OpenAIServiceModal']",
               "Disable"
             )

      assert has_element?(view, "#catalog-confirm-dialog[phx-remove]")

      assert has_element?(
               view,
               "#catalog-confirm-cancel[autofocus][command='close'][commandfor='catalog-confirm-dialog']"
             )

      assert [%{enabled: true}] = CodexCatalog.list(catalog)
      cancelled = confirmation_token(view)
      render_click(view, "cancel")
      refute has_element?(view, "#catalog-confirm-dialog")
      render_click(view, "confirm-action", %{"token" => cancelled})
      assert [%{enabled: true}] = CodexCatalog.list(catalog)
      assert Audit.count(%{action: "model_catalog.toggle", target_id: entry.id}) == 0

      click(view, "#catalog-toggle-#{entry.id}")
      token = confirmation_token(view)
      refute token == cancelled
      render_click(view, "confirm-action", %{"token" => cancelled})
      render_click(view, "confirm-action", %{})
      assert [%{enabled: true}] = CodexCatalog.list(catalog)
      click(view, "#catalog-confirm-action")
      refute has_element?(view, "#catalog-confirm-dialog")
      render_click(view, "confirm-action", %{"token" => token})
      assert [%{enabled: false}] = CodexCatalog.list(catalog)
      assert Audit.count(%{action: "model_catalog.toggle", target_id: entry.id}) == 1

      click(view, "#catalog-toggle-#{entry.id}")
      assert has_element?(view, "#catalog-confirm-dialog", "Enable")
      render_click(view, "cancel")
      assert [%{enabled: false}] = CodexCatalog.list(catalog)
      click(view, "#catalog-toggle-#{entry.id}")
      click(view, "#catalog-confirm-action")
      assert [%{enabled: true}] = CodexCatalog.list(catalog)

      click(view, "#catalog-delete-#{entry.id}")
      assert has_element?(view, "#catalog-confirm-dialog", "catalog-ui/confirm")
      assert has_element?(view, "#catalog-confirm-dialog", "underlying route are unchanged")
      cancelled = confirmation_token(view)
      render_click(view, "cancel")
      click(view, "#catalog-toggle-#{entry.id}")
      render_click(view, "confirm-action", %{"token" => cancelled})
      assert [%{enabled: true}] = CodexCatalog.list(catalog)
      render_click(view, "cancel")
      click(view, "#catalog-delete-#{entry.id}")
      token = confirmation_token(view)
      click(view, "#catalog-confirm-action")
      render_click(view, "confirm-action", %{"token" => token})
      assert CodexCatalog.list(catalog) == []
      assert Audit.count(%{action: "model_catalog.delete", target_id: entry.id}) == 1
      assert has_element?(view, "[data-grid-toolbar] #catalog-add")
    end
  end

  test "stale or removed rows cannot be changed by an old confirmation", %{
    conn: conn,
    openai: api
  } do
    add_model(api, "stale")

    for action <- ["toggle", "delete"] do
      entry = save(:sigma, "stale")
      {:ok, view, _} = live(conn, @sigma)
      click(view, "#catalog-#{action}-#{entry.id}")

      {:ok, newer} =
        ClientCatalog.save(:sigma, entry, %{
          "slug" => "catalog-ui/stale",
          "display_name" => "Newer"
        })

      click(view, "#catalog-pagination-refresh")
      click(view, "#catalog-confirm-action")
      assert [%{enabled: true, display_name: "Newer"}] = CodexCatalog.list(:sigma)
      assert Audit.count(%{action: "model_catalog.#{action}", target_id: entry.id}) == 0
      assert render(view) =~ "changed"
      click(view, "#catalog-#{action}-#{entry.id}")
      {:ok, _} = CodexCatalog.delete(newer)
      click(view, "#catalog-confirm-action")
      assert CodexCatalog.list(:sigma) == []
      assert Audit.count(%{action: "model_catalog.#{action}", target_id: entry.id}) == 0
    end
  end

  test "previews only published models, exports saved models, and copies a selection with conflict review",
       %{conn: conn, openai: api, anthropic: anthropic} do
    add_model(api, "one")
    add_model(api, "two")
    add_model(anthropic, "messages")
    first = save(:sigma, "one")
    second = save(:sigma, "two")
    save(:sigma, "messages")
    save(:synapsis, "one", %{"display_name" => "Kept"})
    {:ok, _} = CodexCatalog.toggle(second)
    {:ok, view, _} = live(conn, @sigma)
    assert_server_page_grid!(view, "#model-catalog-table-grid", "q", ["status", "protocol"])
    preview = click(view, "#catalog-preview") |> Floki.parse_document!()

    for protocol <- ClientCatalog.protocols(:sigma) do
      json = preview |> Floki.find("#catalog-preview-#{protocol}") |> Floki.text()
      assert Formata.JSON.decode!(json) == elem(CodexCatalog.response(:sigma, protocol), 0)
      click(view, "#copy-json-#{protocol}")
      assert_push_event(view, "copy-to-clipboard", %{text: ^json})
    end

    assert length(export_models(view)) == 3
    click(view, "#catalog-model-#{first.id}")
    assert has_element?(view, "#catalog-select-page[aria-checked='mixed']")
    assert [%{"slug" => "catalog-ui/one"}] = export_models(view)
    click(view, "#catalog-model-#{second.id}")
    click(view, "#catalog-copy-selected")
    assert has_element?(view, "#catalog-destination[autofocus]")
    view |> form("#catalog-destination-form", %{"destination" => "synapsis"}) |> render_change()
    assert has_element?(view, "#catalog-import-review", "1 new · 1 already saved")
    assert length(published(:synapsis)) == 1
    click(view, "#catalog-apply")
    assert has_element?(view, "#catalog-pagination-selected", "0 selected")
    assert [%{"display_name" => "Kept"}, %{"slug" => "catalog-ui/two"}] = published(:synapsis)
    assert [%{"slug" => "catalog-ui/one"}] = published(:sigma)
    assert published(:codex) == []
  end

  test "JSON review rejects bad batches, preserves extensions through editing and supports file round trips",
       %{conn: conn, openai: api} do
    add_model(api, "one")
    {:ok, view, _} = live(conn, @sigma)
    click(view, "#catalog-import")
    assert has_element?(view, "#catalog-json[autofocus]")

    for bad <- ["broken", ~s({"models":[{"slug":"catalog-ui/one"},{"slug":"missing"}]})] do
      view |> form("#catalog-import-form", %{"json" => bad}) |> render_submit()
      assert has_element?(view, "#catalog-import-dialog [role='alert']")
      assert CodexCatalog.list(:sigma) == []
    end

    level = %{"effort" => "high", "description" => "Detailed reasoning"}

    model = %{
      "slug" => "catalog-ui/one",
      "supported_reasoning_levels" => [level],
      "extension" => %{"nested" => [1, 2]}
    }

    json = Formata.JSON.encode!(%{"models" => [model]})
    view |> form("#catalog-import-form", %{"json" => json}) |> render_submit()
    assert has_element?(view, "#catalog-import-review", "1 new")
    assert published(:sigma) == []
    click(view, "#catalog-back")
    assert has_element?(view, "#catalog-json", "Detailed reasoning")
    view |> form("#catalog-import-form") |> render_submit()
    assert has_element?(view, "#catalog-import-review", "1 new")
    click(view, "#catalog-apply")
    [entry] = CodexCatalog.list(:sigma)
    click(view, "#catalog-edit-#{entry.id}")
    submit_model(view, %{"display_name" => "Edited", "supported_reasoning_levels" => "high, max"})

    assert [
             %{
               "extension" => %{"nested" => [1, 2]},
               "supported_reasoning_levels" => [^level, %{"effort" => "max"}]
             }
           ] = export_models(view)

    {:ok, other, _} = live(build_conn(), @synapsis)
    click(other, "#catalog-import")
    content = Formata.JSON.encode!(%{"models" => export_models(view)})

    upload =
      file_input(other, "#catalog-import-form", :catalog_file, [
        %{name: "models.json", content: content, type: "application/json"}
      ])

    render_upload(upload, "models.json")
    other |> form("#catalog-import-form") |> render_submit()
    assert has_element?(other, "#catalog-import-review", "1 new")
    click(other, "#catalog-apply")
    assert published(:synapsis) == published(:sigma)
    assert Audit.count(%{action: "model_catalog.import", target_id: "synapsis"}) == 1
  end

  test "filtering, page size and refresh preserve valid selections across pages",
       %{conn: conn, openai: api, anthropic: anthropic} do
    models =
      for n <- 1..21 do
        id = "open-#{100 + n}"
        add_model(api, id)
        %{"slug" => "catalog-ui/#{id}"}
      end

    add_model(anthropic, "writing")
    {:ok, 22} = ClientCatalog.import_new(:sigma, models ++ [%{"slug" => "catalog-ui/writing"}])
    {:ok, view, _} = live(conn, @sigma)
    click(view, "#catalog-select-page")
    assert has_element?(view, "#catalog-pagination-selected", "20 selected")
    render_click(view, "page", %{"current" => "2"})
    assert has_element?(view, "#catalog-pagination-range", "21–22/22")
    click(view, "input[aria-label='Select catalog-ui/writing']")
    render_click(view, "filter", %{"q" => "open-121", "protocol" => ["openai_responses"]})
    assert has_element?(view, "#catalog-pagination-range", "1–1/1")
    click(view, "#catalog-select-page")
    render_click(view, "page", %{"page_size" => "10"})
    click(view, "#catalog-pagination-refresh")
    assert has_element?(view, "#catalog-pagination-selected", "22 selected")
    render_click(view, "filter", %{"q" => "open", "protocol" => ["anthropic_messages"]})
    assert render(view) =~ "No models match"
    assert has_element?(view, "[data-grid-toolbar] #catalog-add")
    assert has_element?(view, "[data-grid-toolbar] #catalog-import")
    assert has_element?(view, "[data-grid-toolbar] #catalog-export")
    render_click(view, "select", %{"id" => "not-on-page"})
    assert length(export_models(view)) == 22
  end

  test "stale edits and unavailable routes do not silently change saved models", %{
    conn: conn,
    openai: api
  } do
    model = add_model(api, "one")
    entry = save(:synapsis, "one")
    {:ok, view, _} = live(conn, @synapsis)
    click(view, "#catalog-edit-#{entry.id}")

    {:ok, _} =
      ClientCatalog.save(:synapsis, entry, %{
        "slug" => "catalog-ui/one",
        "display_name" => "Newer"
      })

    submit_model(view, %{"display_name" => "Stale"})
    assert has_element?(view, "#catalog-editor [role='alert']", "changed")
    assert [%{"display_name" => "Newer"}] = published(:synapsis)
    click(view, "#catalog-editor-cancel")
    {:ok, _} = ProviderModel.update(model, %{enabled: false})
    click(view, "#catalog-pagination-refresh")
    assert has_element?(view, "#model-catalog-table", "Unavailable")
    assert published(:synapsis) == []
    click(view, "#catalog-delete-#{entry.id}")
    click(view, "#catalog-confirm-action")
    assert has_element?(view, "#catalog-empty")
  end

  defp confirmation_token(view) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.attribute("#catalog-confirm-action", "phx-value-token")
    |> hd()
  end

  defp change_model(view, attrs),
    do: view |> form("#catalog-model-form", %{"model" => attrs}) |> render_change()

  defp submit_model(view, attrs),
    do: view |> form("#catalog-model-form", %{"model" => attrs}) |> render_submit()

  defp click(view, selector), do: view |> element(selector) |> render_click()

  defp export_models(view) do
    click(view, "#catalog-export")

    assert_push_event(view, "download", %{
      filename: "sigma-models.json",
      content: content,
      content_type: "application/json"
    })

    Formata.JSON.decode!(content)["models"]
  end

  defp save(client, id, attrs \\ %{}) do
    {:ok, entry} = ClientCatalog.save(client, nil, Map.put(attrs, "slug", "catalog-ui/#{id}"))
    entry
  end

  defp published(client), do: elem(CodexCatalog.response(client), 0)["models"]

  defp add_model(api, id) do
    {:ok, model} =
      ProviderModel.create(%{
        provider_id: api.provider_id,
        model: id,
        display_name: "Model #{id}"
      })

    {:ok, _} =
      ProviderModelSurface.create(%{
        provider_model_id: model.id,
        provider_api_id: api.id,
        metadata: %{"context_window" => 32_000, "base_instructions" => "private-instructions"}
      })

    model
  end
end
