defmodule Backplane.Admin.MemoryConfigLive do
  use Backplane.Admin, :live_view

  import Backplane.Admin.MemoryComponents, only: [memory_page_header: 1]

  alias Backplane.Memory.Config

  @embedding_model_key "memory.embed_model"

  @impl true
  def mount(params, session, socket) do
    if connected?(socket) do
      Backplane.Settings.subscribe()
      Backplane.PubSubBroadcaster.subscribe(Backplane.PubSubBroadcaster.llm_providers_topic())
    end

    params = if is_map(params), do: params, else: %{}
    query = params |> Map.get("q", "") |> String.trim()

    {:ok,
     assign(socket,
       current_path: "/memory/config",
       query: query,
       entries: entries(query),
       authorized?: Map.get(session, "memory_config_authorized", false) == true,
       mutation_error: nil,
       mutation_success: nil
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    query = params |> Map.get("q", "") |> String.trim()
    {:noreply, assign(socket, query: query, entries: entries(query))}
  end

  @impl true
  def handle_event("filter", %{"filters" => %{"q" => query}}, socket) do
    query = String.trim(query || "")
    path = if query == "", do: ~p"/memory/config", else: ~p"/memory/config?#{%{"q" => query}}"

    {:noreply,
     socket
     |> assign(query: query, entries: entries(query))
     |> push_patch(to: path, replace: true)}
  end

  def handle_event(
        "set-setting",
        %{"setting" => %{"key" => key, "value" => value}},
        %{assigns: %{authorized?: true}} = socket
      ) do
    request_id = Ecto.UUID.generate()

    case Config.update_setting(key, value, %{
           actor: "trusted-admin:memory-config",
           request_id: request_id,
           correlation_id: request_id
         }) do
      {:ok, _value} ->
        Backplane.Admin.Audit.record("memory_setting.update", "memory_setting")

        {:noreply,
         assign(socket,
           entries: entries(socket.assigns.query),
           mutation_error: nil,
           mutation_success: dgettext("admin", "Setting saved and audited.")
         )}

      {:error, reason} ->
        {:noreply,
         assign(socket,
           mutation_error: setting_error(reason),
           mutation_success: nil
         )}
    end
  end

  def handle_event("set-setting", _params, socket) do
    {:noreply,
     assign(socket,
       mutation_error: dgettext("errors", "This route is not authorized to change Memory settings."),
       mutation_success: nil
     )}
  end

  @impl true
  def handle_info({:setting_changed, "memory." <> _rest, _value}, socket) do
    {:noreply, assign(socket, entries: entries(socket.assigns.query))}
  end

  def handle_info({:setting_changed, _key, _value}, socket), do: {:noreply, socket}

  def handle_info({:llm_providers_changed, _payload}, socket),
    do: {:noreply, assign(socket, entries: entries(socket.assigns.query))}

  @impl true
  def render(assigns) do
    ~H"""
    <div id="memory-config">
      <.memory_page_header title={dgettext("admin", "Config")} subtitle={dgettext("admin", "Capture, processing, and retrieval settings with their effective runtime state")} />
      <.form id="memory-config-filter" for={%{}} as={:filters} phx-change="filter" phx-submit="filter" class="max-w-xl"><.dm_input id="memory-config-query" name="filters[q]" label={dgettext("admin", "Filter settings")} value={@query} phx-debounce="300" /></.form>
      <.dm_alert :if={!@authorized?} id="config-unauthorized" variant="warning" title={dgettext("admin", "Read-only configuration")} class="mt-4">{dgettext("admin", "This LiveView was not mounted through the trusted Memory operator route.")}</.dm_alert>
      <.dm_alert :if={@mutation_error} id="config-mutation-error" variant="error" title={dgettext("errors", "Setting not saved")} class="mt-4">{@mutation_error}</.dm_alert>
      <.dm_alert :if={@mutation_success} id="config-mutation-success" variant="success" title={dgettext("admin", "Setting saved")} class="mt-4">{@mutation_success}</.dm_alert>
      <.dm_card :if={@entries == []} id="config-empty" variant="bordered" padding="lg" class="mt-4"><h2 class="text-lg font-semibold">{dgettext("admin", "No configuration matches")}</h2></.dm_card>
      <.dm_alert id="memory-config-policy" variant="info" title={dgettext("admin", "Persistent central policy")} class="mt-4">
        {dgettext(
          "admin",
          "Changes are stored centrally. Provider resolution below confirms routing, not a successful provider request. Host capture paths and local limits are configured in the standalone YAML. A host applies central sync policy during negotiation; check its last report on the host page and treat disconnected reports as stale."
        )}
      </.dm_alert>
      <p class="mt-5 mb-3 text-sm text-on-surface-variant">{dngettext("admin", "1 setting", "%{count} settings", length(@entries))}</p>
      <.dm_settings_list :if={@entries != []} id="memory-config-table">
        <.dm_settings_section :for={entry <- @entries} id={"memory-setting-#{form_id(entry.key)}"} title={entry.label} description={entry.key}>
          <.dm_settings_tile title={dgettext("admin", "Configured value")} description={display(entry.configured)} stacked={entry.type == :model}>
            <:trailing>
              <.form id={"memory-config-form-#{form_id(entry.key)}"} for={%{}} phx-submit="set-setting" class="flex w-full min-w-0 flex-wrap items-center justify-end gap-3">
                <input type="hidden" name="setting[key]" value={entry.key} />
                <div class={["min-w-0", entry.type != :boolean && "flex-1 basis-48"]}>
                  <.dm_switch :if={entry.type == :boolean}
                    id={"memory-config-value-#{form_id(entry.key)}"} name="setting[value]"
                    label={entry.label} label_class="sr-only" checked={entry.configured == true} disabled={!@authorized?} />
                  <.dm_select :if={entry.type == :model}
                    id={"memory-config-value-#{form_id(entry.key)}"} name="setting[value]"
                    label={entry.label} label_class="sr-only" options={entry.options} value={form_value(entry.configured)} disabled={!@authorized?} />
                  <.dm_input :if={entry.type in [:integer, :float]}
                    id={"memory-config-value-#{form_id(entry.key)}"} name="setting[value]" label={entry.label} label_class="sr-only"
                    type="number" step={if entry.type == :float, do: "any", else: "1"}
                    min={entry.minimum} max={entry.maximum} value={entry.configured} disabled={!@authorized?} />
                </div>
                <.dm_btn type="submit" native_submit variant="primary" size="sm" disabled={!@authorized?}
                  aria-label={dgettext("admin", "Save %{setting}", setting: entry.label)}
                  phx-disable-with={dgettext("common", "Saving...")}>{dgettext("common", "Save")}</.dm_btn>
              </.form>
            </:trailing>
          </.dm_settings_tile>
          <.dm_settings_tile title={dgettext("admin", "Effective state")} description={entry.reason}>
            <:trailing><code class="text-sm wrap-anywhere">{display(entry.effective)}</code></:trailing>
          </.dm_settings_tile>
          <.dm_settings_tile :if={entry.type == :model} title={dgettext("admin", "Provider route")} stacked>
            <:trailing><p id={"route-" <> form_id(entry.key)} class="text-sm wrap-anywhere">{entry.route_status}</p></:trailing>
          </.dm_settings_tile>
          <.dm_settings_tile title={dgettext("admin", "When changes apply")} description={entry.apply_mode} />
        </.dm_settings_section>
      </.dm_settings_list>
    </div>
    """
  end

  defp entries(query) do
    normalized = String.downcase(query || "")

    models = model_options()

    Config.editable_settings()
    |> Enum.map(fn entry ->
      options =
        case entry.type do
          :boolean ->
            [{"true", "true"}, {"false", "false"}]

          :model ->
            choices = if entry.key == @embedding_model_key, do: embedding_options(), else: models
            with_current(choices, entry.configured)

          _ ->
            []
        end

      entry |> Map.put(:options, options) |> Map.put(:route_status, route_status(entry))
    end)
    |> Enum.filter(fn entry ->
      normalized == "" or String.contains?(String.downcase(entry.label), normalized) or
        String.contains?(entry.key, normalized)
    end)
  end

  defp model_options do
    routes =
      Backplane.LLM.ProviderModelSurface.list_enabled(:openai)
      |> Enum.map(fn surface ->
        model = surface.provider_model
        value = model.provider.name <> "/" <> model.model
        {value, value}
      end)

    aliases =
      Enum.map(
        Backplane.LLM.ModelAlias.list(),
        &{&1.alias, dgettext("admin", "%{name} (alias)", name: &1.alias)}
      )
    [{"", dgettext("admin", "No model")} | Enum.sort(Enum.uniq(routes ++ aliases))]
  end

  defp embedding_options do
    models =
      Backplane.Embedding.list_enabled_models()
      |> Enum.map(fn model ->
        value = Backplane.Embedding.model_id(model)
        {value, value}
      end)

    [{"", dgettext("admin", "No model")} | models]
  end

  defp with_current(options, current) when is_binary(current) and current != "" do
    if Enum.any?(options, &(elem(&1, 0) == current)),
      do: options,
      else: options ++ [{current, dgettext("admin", "%{name} (unavailable)", name: current)}]
  end

  defp with_current(options, _), do: options

  defp route_status(%{key: key, effective: model})
       when key == @embedding_model_key and is_binary(model) do
    case Backplane.Embedding.resolve_model(model) do
      {:ok, provider, raw_model} ->
        dgettext(
          "admin",
          "Route resolved: %{provider} / %{model}; request health unverified",
          provider: provider.name,
          model: raw_model
        )

      _ ->
        dgettext("admin", "Blocked: selected model has no enabled embedding provider route")
    end
  end

  defp route_status(%{type: :model, effective: model}) when is_binary(model) do
    case Backplane.LLM.ModelResolver.resolve(:openai, model) do
      {:ok, provider, raw_model} ->
        dgettext(
          "admin",
          "Route resolved: %{provider} / %{model}; request health unverified",
          provider: provider.name,
          model: raw_model
        )

      _ ->
        dgettext("admin", "Blocked: selected model has no enabled OpenAI-compatible provider route")
    end
  end

  defp route_status(_), do: nil
  defp form_value(nil), do: ""
  defp form_value(value), do: to_string(value)

  defp display(value) when is_binary(value), do: value
  defp display(value), do: inspect(value)
  defp form_id(key), do: String.replace(key, ".", "-")

  defp setting_error(:invalid_value), do: dgettext("errors", "The value is outside the typed setting bounds.")
  defp setting_error(:unknown_setting), do: dgettext("errors", "The submitted setting is not editable here.")
  defp setting_error(_reason), do: dgettext("errors", "The setting could not be saved.")
end
