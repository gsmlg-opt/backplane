defmodule Backplane.Admin.SessionTitlesLive do
  use Backplane.Admin, :live_view

  alias Backplane.Admin.Audit
  alias Backplane.LLM.Titles.Config

  @protocols [
    {"openai_responses", "OpenAI Responses HTTP"},
    {"openai_chat_completions", "OpenAI Chat Completions"},
    {"anthropic_messages", "Anthropic Messages"}
  ]

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket |> assign(current_path: "/llama/titles", form: nil, protocols: @protocols) |> load()}
  end

  @impl true
  def handle_event("refresh_grid", _params, socket), do: {:noreply, load(socket)}

  def handle_event("open", _, socket) do
    socket = load(socket)
    current = socket.assigns.config || Config.new()

    {:noreply,
     assign(socket,
       form: to_form(string_values(current), as: :policy),
       editing: socket.assigns.config,
       error: nil,
       choices: Config.model_choices(current.protocol)
     )}
  end

  def handle_event("validate", %{"policy" => params}, socket) do
    socket =
      if socket.assigns.form[:protocol].value != params["protocol"] do
        assign(socket, choices: choices(params["protocol"]))
      else
        socket
      end

    {:noreply, assign(socket, form: to_form(params, as: :policy))}
  end

  def handle_event("cancel", _, socket), do: {:noreply, socket |> assign(form: nil) |> load()}

  def handle_event("save", %{"policy" => params}, socket) do
    case Config.save(socket.assigns.editing, params) do
      {:ok, config} ->
        Audit.record("session_titles.save", "session_title_policy", config.policy_version)

        {:noreply,
         socket
         |> assign(form: nil)
         |> load()
         |> put_flash(:info, dgettext("admin", "Title policy saved"))}

      {:error, reason} ->
        {:noreply, assign(socket, error: explain(reason), form: to_form(params, as: :policy))}
    end
  end

  def handle_event("toggle", _, socket) do
    current = socket.assigns.config

    case Config.set_enabled(current, !current.enabled) do
      {:ok, next} ->
        Audit.record("session_titles.toggle", "session_title_policy", next.policy_version)
        {:noreply, load(socket)}

      {:error, reason} ->
        {:noreply, socket |> load() |> put_flash(:error, explain(reason))}
    end
  end

  defp load(socket) do
    case Config.get() do
      {:ok, config} ->
        status =
          if config.enabled, do: target_status(config), else: dgettext("common", "Disabled")

        assign(socket, config: config, status: status)

      {:error, :unconfigured} ->
        assign(socket,
          config: nil,
          status: dgettext("admin", "No title policy configured. Choose Add to configure one.")
        )

      {:error, reason} ->
        assign(socket, config: nil, status: explain(reason))
    end
  end

  defp target_status(config) do
    case Config.target(config) do
      {:ok, _} -> dgettext("admin", "Enabled")
      {:error, reason} -> explain(reason)
    end
  end

  defp choices(protocol) do
    case List.keyfind(@protocols, protocol, 0) do
      nil -> []
      {known, _} -> Config.model_choices(String.to_existing_atom(known))
    end
  end

  defp string_values(config),
    do: Map.new(Config.form_values(config), fn {k, v} -> {to_string(k), to_string(v)} end)

  defp explain(%Ecto.Changeset{} = cs) do
    Enum.map_join(cs.errors, ". ", fn {key, {msg, _}} -> "#{key} #{msg}" end)
  end

  defp explain(:unsupported_credential),
    do: dgettext("admin", "Target unavailable. Select a provider with an API-key credential.")

  defp explain(:unsupported_transport),
    do:
      dgettext(
        "admin",
        "Target unavailable. Select a direct provider with this native HTTP protocol."
      )

  defp explain(:target_unavailable),
    do:
      dgettext(
        "admin",
        "Target unavailable. Check the public model or alias and its enabled LLM surface."
      )

  defp explain(:stale),
    do: dgettext("admin", "The policy changed in another window. Close and reopen the form.")

  defp explain(_), do: dgettext("errors", "Title policy unavailable")

  @impl true
  def render(assigns) do
    ~H"""
    <div class="w-full min-w-0 space-y-6">
      <div class="flex flex-wrap items-start justify-between gap-4">
        <div>
          <h1 class="text-3xl font-bold">{dgettext("navigation", "Session Titles")}</h1>
          <p class="mt-2 text-sm text-on-surface-variant">{dgettext("admin", "Choose the model and prompt used to name new agent sessions.")}</p>
        </div>
      </div>
      <.dm_settings_list :if={!@config} id="title-policy-empty">
        <.dm_settings_section title={dgettext("admin", "Title generation")}>
          <.dm_settings_tile id="title-status" title={dgettext("admin", "Title policy")} description={@status}>
            <.dm_btn id="add-title-policy" type="button" variant="primary" phx-click={JS.push("open") |> JS.push_focus()}>
              {dgettext("common", "Add")}
            </.dm_btn>
          </.dm_settings_tile>
        </.dm_settings_section>
      </.dm_settings_list>
      <.dm_settings_list :if={@config} id="title-policy">
        <.dm_settings_section id="title-generation-settings" title={dgettext("admin", "Title generation")}>
          <.dm_settings_switch_tile id="toggle-title-policy" title={dgettext("admin", "Generate session titles")}
            description={dgettext("admin", "Changes are saved immediately.")} checked={@config.enabled}
            aria-label={if @config.enabled, do: dgettext("admin", "Disable title policy"), else: dgettext("admin", "Enable title policy")}
            phx-click="toggle" />
          <.dm_settings_tile title={dgettext("admin", "Model")}>
            <code class="break-all">{@config.model}</code>
          </.dm_settings_tile>
          <.dm_settings_tile title={dgettext("admin", "Protocol")}>
            {Enum.find_value(@protocols, fn {key, label} -> key == to_string(@config.protocol) && label end)}
          </.dm_settings_tile>
          <.dm_settings_tile title={dgettext("common", "Status")}>
            <span class="wrap-anywhere">{@status}</span>
          </.dm_settings_tile>
          <.dm_settings_tile title={dgettext("admin", "Title policy")}>
            <.dm_tooltip :let={attrs} content={dgettext("common", "Edit")}>
              <.dm_btn {attrs} id="edit-title-policy" type="button" size="sm" variant="outline" aria-label={dgettext("admin", "Edit title policy")} phx-click={JS.push("open") |> JS.push_focus()}>
                <.dm_icon name="ui:edit" class="h-4 w-4"/>
                {dgettext("common", "Edit")}
              </.dm_btn>
            </.dm_tooltip>
          </.dm_settings_tile>
        </.dm_settings_section>
        <.dm_settings_section id="title-instructions-settings" title={dgettext("admin", "Instructions")}>
          <.dm_settings_tile title={dgettext("admin", "Title instructions")} stacked>
            <p class="whitespace-pre-wrap break-words">{@config.prompt}</p>
          </.dm_settings_tile>
        </.dm_settings_section>
        <.dm_settings_section id="title-limits-settings" title={dgettext("admin", "Limits")}>
          <.dm_settings_tile title={dgettext("admin", "Maximum title length")}>{@config.max_length}</.dm_settings_tile>
          <.dm_settings_tile title={dgettext("admin", "Maximum output tokens")}>{@config.max_output_tokens}</.dm_settings_tile>
          <.dm_settings_tile title={dgettext("admin", "Deadline (ms)")}>{@config.timeout_ms}</.dm_settings_tile>
          <.dm_settings_tile title={dgettext("admin", "Concurrent requests")}>{@config.max_concurrency}</.dm_settings_tile>
        </.dm_settings_section>
      </.dm_settings_list>
      <.dm_modal :if={@form} id="title-policy-modal" size="lg" phx-hook="OpenAIServiceModal" phx-remove={JS.pop_focus() |> JS.focus(to: "#add-title-policy, #edit-title-policy")}>
        <:title>{if @editing, do: dgettext("admin", "Edit title policy"), else: dgettext("admin", "Add title policy")}</:title>
        <:body>
          <.form for={@form} id="title-policy-form" class="space-y-4" phx-change="validate" phx-submit="save">
            <p :if={@error} role="alert" class="text-sm text-error">{@error}</p>
            <.dm_input field={@form[:model]} label={dgettext("admin", "Public model or alias")} list="title-models" autofocus required/>
            <datalist id="title-models"><option :for={id <- @choices} value={id}/></datalist>
            <.dm_select field={@form[:protocol]} options={@protocols} label={dgettext("admin", "Native HTTP protocol")}/>
            <p class="text-sm text-on-surface-variant">{dgettext("admin", "Choose a direct LLM provider with an API key. Host Agent, Google, Codex and streaming-only targets are unavailable.")}</p>
            <.dm_textarea field={@form[:prompt]} label={dgettext("admin", "Title instructions")} required rows={4}/>
            <div class="grid gap-4 sm:grid-cols-2">
              <.dm_input field={@form[:max_length]} label={dgettext("admin", "Maximum title length")} type="number" min="1" max="80" required/>
              <.dm_input field={@form[:max_output_tokens]} label={dgettext("admin", "Maximum output tokens")} type="number" min="1" max="1024" required/>
              <.dm_input field={@form[:timeout_ms]} label={dgettext("admin", "Deadline (ms)")} type="number" min="1000" max="15000" required/>
              <.dm_input field={@form[:max_concurrency]} label={dgettext("admin", "Concurrent requests")} type="number" min="1" max="32" required/>
            </div>
            <div class="flex gap-2">
              <.dm_btn type="submit" variant="primary" phx-disable-with={dgettext("common", "Saving…")}>{dgettext("common", "Save")}</.dm_btn>
              <.dm_btn type="button" variant="outline" command="close" commandfor="title-policy-modal">{dgettext("common", "Cancel")}</.dm_btn>
            </div>
          </.form>
        </:body>
      </.dm_modal>
    </div>
    """
  end
end
