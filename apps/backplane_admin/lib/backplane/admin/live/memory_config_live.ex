defmodule Backplane.Admin.MemoryConfigLive do
  use Backplane.Admin, :live_view

  import Backplane.Admin.MemoryComponents, only: [memory_page_header: 1]

  alias Backplane.Memory.{Config, ModelRoutes}
  alias Backplane.Memory.Embedding.{Client, Profile}

  @embedding_model_key "memory.embed_model"

  @impl true
  def mount(params, session, socket) do
    if connected?(socket) do
      Backplane.Settings.subscribe()
      Backplane.PubSubBroadcaster.subscribe(Backplane.PubSubBroadcaster.credentials_topic())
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
       checking_dimensions: nil,
       tool_check: nil,
       dimension_error: nil,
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
    case Config.update_setting(key, value, audit_context()) do
      {:ok, _value} ->
        {:noreply, socket |> setting_saved() |> check_selected_model(key)}

      {:error, reason} ->
        {:noreply,
         assign(socket,
           mutation_error: setting_error(reason),
           mutation_success: nil
         )}
    end
  end

  def handle_event(
        "set-dimensions",
        %{"dimensions" => %{"key" => key, "value" => value}},
        %{assigns: %{authorized?: true}} = socket
      ) do
    case Config.update_embedding_dimensions(key, value, audit_context()) do
      :ok ->
        {:noreply, setting_saved(socket)}

      {:error, reason} ->
        message = dimension_error(reason)

        {:noreply,
         assign(socket,
           mutation_success: nil,
           mutation_error: message,
           dimension_error: %{key: key, value: value, message: message}
         )}
    end
  end

  def handle_event("check-tools", _params, %{assigns: %{authorized?: true}} = socket) do
    api = Config.llm_api()
    model = Config.llm_model()

    cond do
      socket.assigns.tool_check == :running ->
        {:noreply, socket}

      match?({:ok, _, _}, ModelRoutes.processing_route(api, model)) ->
        {:noreply,
         socket
         |> assign(tool_check: :running)
         |> start_async({:check_tools, api, model}, fn ->
           Backplane.Memory.LLM.ChatClient.check_tools(model)
         end)}

      true ->
        {:noreply, assign(socket, tool_check: :unavailable)}
    end
  end

  def handle_event(event, _params, socket)
      when event in ["set-setting", "set-dimensions", "check-tools"] do
    {:noreply,
     assign(socket,
       mutation_error:
         dgettext("errors", "This route is not authorized to change Memory settings."),
       mutation_success: nil
     )}
  end

  defp audit_context do
    id = Ecto.UUID.generate()
    %{actor: "trusted-admin:memory-config", request_id: id, correlation_id: id}
  end

  defp setting_saved(socket) do
    Backplane.Admin.Audit.record("memory_setting.update", "memory_setting")

    assign(socket,
      entries: entries(socket.assigns.query),
      dimension_error: nil,
      mutation_error: nil,
      mutation_success: dgettext("admin", "Setting saved and audited.")
    )
  end

  # Saving a selection works even when the provider is offline. Only an explicit
  # selection triggers a sample request, never rendering the configuration page.
  defp check_selected_model(socket, @embedding_model_key) do
    case Enum.find_value(socket.assigns.entries, & &1.profile) do
      nil ->
        assign(socket, checking_dimensions: nil)

      profile ->
        socket
        |> assign(checking_dimensions: profile.key)
        |> start_async({:check_dimensions, profile.key}, fn -> Profile.check(profile) end)
    end
  end

  defp check_selected_model(socket, _), do: socket

  @impl true
  def handle_async(
        {:check_dimensions, key},
        result,
        %{assigns: %{checking_dimensions: key}} = socket
      ) do
    socket = assign(socket, entries: entries(socket.assigns.query), checking_dimensions: nil)

    case result do
      {:ok, status} when status in [:ok, {:error, :embedding_model_changed}] ->
        {:noreply, socket}

      _ ->
        message =
          dgettext(
            "errors",
            "Model saved. The provider could not confirm the output size. Check the route and try again."
          )

        {:noreply, assign(socket, dimension_error: %{key: key, message: message})}
    end
  end

  def handle_async({:check_dimensions, _old_key}, _result, socket), do: {:noreply, socket}

  def handle_async({:check_tools, api, model}, result, socket) do
    status =
      case result do
        {:ok, :ok} -> :passed
        {:ok, {:error, :missing_tool_call}} -> :missing
        _ -> :failed
      end

    current = {Config.llm_api(), Config.llm_model()}
    {:noreply, assign(socket, tool_check: if(current == {api, model}, do: status))}
  end

  @impl true
  def handle_info({:setting_changed, key, _value}, socket)
      when key in ["memory.llm_api", "memory.llm_model"] do
    {:noreply, assign(socket, entries: entries(socket.assigns.query), tool_check: nil)}
  end

  def handle_info({:setting_changed, "memory." <> _rest, _value}, socket) do
    {:noreply, assign(socket, entries: entries(socket.assigns.query))}
  end

  def handle_info({:setting_changed, _key, _value}, socket), do: {:noreply, socket}

  def handle_info({:credential_changed, _name}, socket),
    do: {:noreply, assign(socket, entries: entries(socket.assigns.query))}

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
          "Routing checks use local configuration. Use the manual checks to contact a provider. Host capture settings show central defaults. Check the latest Host Agent report for applied values and local overrides. Older agents keep their local settings."
        )}
      </.dm_alert>
      <p class="mt-5 mb-3 text-sm text-on-surface-variant">{dngettext("admin", "1 setting", "%{count} settings", length(@entries))}</p>
      <.dm_settings_list :if={@entries != []} id="memory-config-table">
        <.dm_settings_section :for={entry <- @entries} id={"memory-setting-#{form_id(entry.key)}"} title={entry.label} description={entry.key}>
          <.dm_settings_tile title={dgettext("admin", "Configured value")} description={configured_value(entry)} stacked={entry.type in [:model, :llm_api]}>
            <:trailing>
              <.form id={"memory-config-form-#{form_id(entry.key)}"} for={%{}} phx-submit="set-setting" class="flex w-full min-w-0 flex-wrap items-center justify-end gap-3">
                <input type="hidden" name="setting[key]" value={entry.key} />
                <div class={["min-w-0", entry.type != :boolean && "flex-1 basis-48"]}>
                  <.dm_switch :if={entry.type == :boolean}
                    id={"memory-config-value-#{form_id(entry.key)}"} name="setting[value]"
                    label={entry.label} label_class="sr-only" checked={entry.configured == true} disabled={!@authorized?} />
                  <.dm_select :if={entry.type in [:model, :llm_api]}
                    id={"memory-config-value-#{form_id(entry.key)}"} name="setting[value]"
                    label={entry.label} label_class="sr-only" options={entry.options} value={form_value(entry.effective)} disabled={!@authorized?} />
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
          <.dm_settings_tile title={if String.starts_with?(entry.key, "memory.host_"), do: dgettext("admin", "Gateway policy"), else: dgettext("admin", "Effective state")} description={entry.reason}>
            <:trailing><code class="text-sm wrap-anywhere">{display(entry.effective)}</code></:trailing>
          </.dm_settings_tile>
          <.dm_settings_tile :if={entry.type == :model} title={dgettext("admin", "Provider route")} stacked>
            <:trailing><p id={"route-" <> form_id(entry.key)} class="text-sm wrap-anywhere">{entry.route_status}</p></:trailing>
          </.dm_settings_tile>
          <.dm_settings_tile :if={entry.key == "memory.llm_model" and is_binary(entry.effective)}
            title={dgettext("admin", "Tool calling")} stacked
            description={dgettext("admin", "Send one synthetic request through the selected API. Provider charges may apply. No session data is sent and no tools run.")}>
            <:trailing>
              <div class="flex w-full min-w-0 flex-wrap items-center gap-3">
                <.dm_btn id="memory-check-tools" type="button" size="sm" variant="outline" phx-click="check-tools"
                  disabled={!@authorized? || @tool_check == :running}>
                  {dgettext("admin", "Check tool calling")}
                </.dm_btn>
                <span id="memory-tool-result" role="status" class={["text-sm", @tool_check in [:failed, :missing, :unavailable] && "text-error"]}>
                  {tool_result(@tool_check)}
                </span>
              </div>
            </:trailing>
          </.dm_settings_tile>
          <.dm_settings_tile :if={entry.key == "memory.embed_model"} title={dgettext("admin", "Embedding services")} stacked>
            <:trailing>
              <div class="flex w-full min-w-0 flex-col items-start gap-3">
                <.link navigate={~p"/llama/embedding"} class="link link-primary">{dgettext("admin", "Manage embedding routes")}</.link>
                <.form :if={entry.passthrough != []} id="memory-embedding-custom-form" for={%{}} phx-submit="set-setting"
                  class="flex w-full min-w-0 flex-wrap items-end gap-3">
                  <input type="hidden" name="setting[key]" value={entry.key} />
                  <div class="min-w-0 flex-1 basis-48">
                    <.dm_input id="memory-embedding-custom-model" name="setting[value]" required
                      label={dgettext("admin", "Client-supplied model (provider/model)")}
                      helper={dgettext("admin", "Available providers: %{providers}", providers: Enum.join(entry.passthrough, ", "))}
                      placeholder={hd(entry.passthrough) <> "/model"} disabled={!@authorized?} />
                  </div>
                  <.dm_btn type="submit" native_submit size="sm" variant="primary" disabled={!@authorized?}>
                    {dgettext("admin", "Select model")}
                  </.dm_btn>
                </.form>
              </div>
            </:trailing>
          </.dm_settings_tile>
          <.embedding_dimensions :if={entry.profile} profile={entry.profile} error={@dimension_error}
            checking={@checking_dimensions == entry.profile.key} authorized={@authorized?} />
          <.dm_settings_tile title={dgettext("admin", "When changes apply")} description={entry.apply_mode} />
        </.dm_settings_section>
      </.dm_settings_list>
    </div>
    """
  end

  defp entries(query) do
    normalized = String.downcase(query || "")

    api = Config.llm_api()
    processing = ModelRoutes.processing_models(api)
    models = model_options(processing)
    catalog = Backplane.Embedding.catalog()

    Config.editable_settings()
    |> Enum.map(fn entry ->
      profile = embedding_profile(entry)

      options =
        case entry.type do
          :boolean ->
            [{"true", "true"}, {"false", "false"}]

          :llm_api ->
            [{"responses", "Responses"}, {"messages", "Messages"}]

          :model ->
            choices =
              if entry.key == @embedding_model_key,
                do: embedding_options(catalog, profile),
                else: models

            with_current(choices, entry.effective)

          _ ->
            []
        end

      entry =
        Map.merge(entry, %{options: options, profile: profile, passthrough: catalog.passthrough})

      Map.put(entry, :route_status, route_status(entry, api, processing))
    end)
    |> Enum.filter(fn entry ->
      normalized == "" or String.contains?(String.downcase(entry.label), normalized) or
        String.contains?(entry.key, normalized) or
        (entry.key == @embedding_model_key and String.contains?("dimensions", normalized))
    end)
  end

  defp embedding_profile(%{key: @embedding_model_key, effective: name}) when is_binary(name) do
    case Profile.resolve(name) do
      %{model: nil} -> nil
      profile -> profile
    end
  end

  defp embedding_profile(_), do: nil

  defp embedding_dimensions(assigns) do
    invalid = assigns.error && assigns.error.key == assigns.profile.key

    value =
      if invalid,
        do: Map.get(assigns.error, :value, assigns.profile.override),
        else: assigns.profile.override

    assigns =
      assign(assigns, value: value, errors: if(invalid, do: [assigns.error.message], else: []))

    ~H"""
    <.dm_settings_tile title={dgettext("admin", "Effective dimensions")} stacked>
      <:trailing>
        <div class="w-full min-w-0 space-y-2">
          <p id="memory-embedding-dimensions" class="text-sm" aria-live="polite">
            {dimension_status(@profile, @checking)}
          </p>
          <.form id="memory-embedding-dimensions-form" for={%{}} phx-submit="set-dimensions"
            class="flex w-full min-w-0 flex-wrap items-center gap-3">
            <input type="hidden" name="dimensions[key]" value={@profile.key} />
            <div class="min-w-0 flex-1 basis-48">
              <.dm_input id="memory-embedding-dimensions-input" name="dimensions[value]"
                label={dgettext("admin", "Output dimensions for %{model}", model: @profile.name)} label_class="wrap-anywhere"
                type="number" min="1" max={Client.max_dimensions()} step="1" value={@value}
                placeholder={dgettext("admin", "Native size")}
                errors={@errors} helper={dgettext("admin", "Leave blank for native size.")}
                disabled={!@authorized || @checking} />
            </div>
            <.dm_btn type="submit" native_submit variant="primary" size="sm"
              disabled={!@authorized || @checking} phx-disable-with={dgettext("admin", "Checking...")}>
              {dgettext("admin", "Verify and save")}
            </.dm_btn>
          </.form>
          <p id="memory-embedding-dimensions-hint" class="text-sm text-on-surface-variant">
            {dgettext("admin", "Backplane checks a sample with the provider before saving. Changing the model or size rebuilds embeddings in the background. Full-text search stays available.")}
          </p>
        </div>
      </:trailing>
    </.dm_settings_tile>
    """
  end

  defp dimension_status(_, true), do: dgettext("admin", "Checking output size...")

  defp dimension_status(%{override: size}, _) when is_integer(size),
    do: dgettext("admin", "%{size} dimensions (override)", size: size)

  defp dimension_status(%{dimensions: size}, _) when is_integer(size),
    do: dgettext("admin", "%{size} dimensions (native)", size: size)

  defp dimension_status(_, _),
    do: dgettext("admin", "Native size pending the first successful request")

  defp dimension_error(:invalid_embedding_dimensions),
    do:
      dgettext("errors", "Enter a whole number from 1 to %{max} or leave blank for native size.",
        max: Client.max_dimensions()
      )

  defp dimension_error({:embedding_dimensions_mismatch, requested, actual}),
    do:
      dgettext(
        "errors",
        "The provider returned %{actual} dimensions instead of %{requested}. Choose a supported size or leave blank.",
        actual: actual,
        requested: requested
      )

  defp dimension_error({:unsupported_dimensions, size, status}),
    do:
      dgettext(
        "errors",
        "The provider rejected %{size} dimensions (HTTP %{status}). Choose a supported size or leave blank.",
        size: size,
        status: status
      )

  defp dimension_error(:embedding_model_changed),
    do: dgettext("errors", "The embedding model changed. Check the selection and try again.")

  defp dimension_error(_),
    do:
      dgettext(
        "errors",
        "Could not verify the output size. Check the embedding provider and try again."
      )

  defp model_options(models) do
    routes = Enum.map(models.routes, &{&1, &1})
    aliases = Enum.map(models.aliases, &{&1, dgettext("admin", "%{name} (alias)", name: &1)})
    [{"", dgettext("admin", "No model")} | Enum.sort(Enum.uniq(routes ++ aliases))]
  end

  defp embedding_options(catalog, profile) do
    # Passthrough models may have no enumerated IDs. A resolvable current
    # selection remains available even if it is not the service default.
    models = if profile, do: [profile.name | catalog.models], else: catalog.models
    options = models |> Enum.uniq() |> Enum.sort() |> Enum.map(&{&1, &1})
    [{"", dgettext("admin", "No model")} | options]
  end

  defp with_current(options, current) when is_binary(current) and current != "" do
    if Enum.any?(options, &(elem(&1, 0) == current)),
      do: options,
      else: options ++ [{current, dgettext("admin", "%{name} (unavailable)", name: current)}]
  end

  defp with_current(options, _), do: options

  defp route_status(%{key: key, effective: model, profile: profile}, _api, _models)
       when key == @embedding_model_key and is_binary(model) do
    case Backplane.Embedding.resolve_model(model) do
      {:ok, provider, raw_model} when is_integer(profile.dimensions) ->
        dgettext("admin", "Route resolved: %{provider} / %{model}",
          provider: provider.name,
          model: raw_model
        )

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

  defp route_status(%{type: :model, effective: model}, api, models) when is_binary(model) do
    with {:ok, provider, raw_model} <- ModelRoutes.processing_route(api, model, models) do
      dgettext(
        "admin",
        "Route resolved: %{provider} / %{model}; request health unverified",
        provider: provider,
        model: raw_model
      )
    else
      _ ->
        dgettext("admin", "Blocked: selected model has no enabled %{api} provider route",
          api: String.capitalize(api)
        )
    end
  end

  defp route_status(_, _, _), do: nil
  defp form_value(nil), do: ""
  defp form_value(value), do: to_string(value)

  defp configured_value(%{type: :llm_api, configured: nil}),
    do: dgettext("admin", "Default (Responses)")

  defp configured_value(entry), do: display(entry.configured)

  defp display(value) when is_binary(value), do: value
  defp display(value), do: inspect(value)
  defp form_id(key), do: String.replace(key, ".", "-")

  defp tool_result(nil), do: ""
  defp tool_result(:running), do: dgettext("admin", "Checking tool calling…")
  defp tool_result(:passed), do: dgettext("admin", "The model returned the expected tool call.")

  defp tool_result(:missing),
    do: dgettext("errors", "The model completed without the expected tool call.")

  defp tool_result(:unavailable),
    do: dgettext("errors", "Select an available processing route first.")

  defp tool_result(:failed),
    do: dgettext("errors", "The model request failed. Check the LLM logs.")

  defp setting_error(:invalid_value),
    do: dgettext("errors", "The value is outside the typed setting bounds.")

  defp setting_error(:unknown_setting),
    do: dgettext("errors", "The submitted setting is not editable here.")

  defp setting_error(_reason), do: dgettext("errors", "The setting could not be saved.")
end
