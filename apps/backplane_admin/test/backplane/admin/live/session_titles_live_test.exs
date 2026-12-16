defmodule Backplane.Admin.SessionTitlesLiveTest do
  use Backplane.Admin.LiveCase, async: false

  alias Backplane.LLM.{
    ModelAlias,
    ModelResolver,
    Provider,
    ProviderApi,
    ProviderModel,
    ProviderModelSurface
  }

  alias Backplane.LLM.Titles.Config
  alias Backplane.Settings
  alias Backplane.Settings.Credentials

  setup do
    previous = Settings.get("llm.titles.config")
    aliases = Settings.get(ModelAlias.setting_key())
    :ok = Settings.set("llm.titles.config", nil)
    {:ok, _} = Credentials.store("title-ui-test", "test-key", "llm")
    {:ok, p} = Provider.create(%{name: "title-ui", credential: "title-ui-test"})

    {:ok, api} =
      ProviderApi.create(%{
        provider_id: p.id,
        api_surface: :openai,
        native_protocols: [:openai_responses],
        base_url: "http://127.0.0.1:1/v1"
      })

    {:ok, m} = ProviderModel.create(%{provider_id: p.id, model: "gpt-6-luna"})
    {:ok, _} = ProviderModelSurface.create(%{provider_model_id: m.id, provider_api_id: api.id})
    {:ok, _} = ModelAlias.create(%{alias: "gpt-6-luna", target: "title-ui/gpt-6-luna"})
    ModelResolver.clear_cache()

    on_exit(fn ->
      Settings.set("llm.titles.config", previous)
      Settings.set(ModelAlias.setting_key(), aliases)
      ModelResolver.clear_cache()
    end)

    %{api: api}
  end

  test "Add defaults to luna, validates the native target, cancels cleanly and preserves disabled on edit",
       %{conn: conn, api: api} do
    {:ok, view, html} = live(conn, "/llama/titles")
    assert html =~ "Session Titles"
    assert has_element?(view, "#title-policy-empty .settings-row #add-title-policy")
    assert has_element?(view, "a[href='/llama/titles']")
    open(view, "#add-title-policy")
    assert has_element?(view, "input[name='policy[model]'][value='gpt-6-luna']")
    refute has_element?(view, "[name='policy[enabled]']")
    assert has_element?(view, "datalist option[value='title-ui/gpt-6-luna']")
    save(view, %{protocol: "openai_chat_completions"})
    assert has_element?(view, "[role=alert]", "Target unavailable")
    render_click(view, "cancel")
    assert {:error, :unconfigured} = Config.get()
    open(view, "#add-title-policy")
    save(view, %{})
    assert {:ok, %{enabled: true, model: "gpt-6-luna"} = initial} = Config.get()
    refute has_element?(view, "#title-policy-modal")
    assert has_element?(view, "#title-policy.settings-list")
    refute has_element?(view, "#title-policy table")
    assert has_element?(view, "#title-generation-settings .settings-row", "gpt-6-luna")
    assert has_element?(view, "#title-limits-settings .settings-row", "Maximum output tokens")

    assert has_element?(
             view,
             "#toggle-title-policy[role='switch'][checked][aria-label='Disable title policy']"
           )

    view |> element("#toggle-title-policy") |> render_click()
    refute has_element?(view, "#toggle-title-policy[checked]")
    open(view, "#edit-title-policy")
    save(view, %{max_length: "35"})
    assert {:ok, %{enabled: false, max_length: 35} = edited} = Config.get()
    assert edited.policy_version != initial.policy_version
    assert {:error, :stale} = Config.save(initial, %{model: "gpt-6-luna"})
    view |> element("#toggle-title-policy") |> render_click()
    {:ok, _} = ProviderApi.update(api, %{enabled: false})
    {:ok, _, html} = live(build_conn(), "/llama/titles")
    assert html =~ "Target unavailable"
  end

  test "the default selects the unique native route for gpt-6-luna when the bare ID is unavailable" do
    {:ok, _} = ModelAlias.delete("gpt-6-luna")
    ModelResolver.clear_cache()
    assert %Config{model: "title-ui/gpt-6-luna", protocol: :openai_responses} = Config.new()
    assert {:ok, %Config{model: "title-ui/gpt-6-luna"}} = Config.save(nil, %{})
  end

  defp open(view, id), do: view |> element(id) |> render_click()

  defp save(view, values),
    do: view |> form("#title-policy-form", policy: values) |> render_submit()
end
