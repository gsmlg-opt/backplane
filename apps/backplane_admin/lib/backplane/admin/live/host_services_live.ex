defmodule Backplane.Admin.HostServicesLive do
  use Backplane.Admin, :live_view

  import Backplane.Admin.Components.HostAgentDetails

  alias Backplane.LLM.{HostService, HostServices}
  alias Backplane.Skills.{AgentManage, Hosts}

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: AgentManage.subscribe()

    {:ok,
     assign(socket,
       current_path: "/system/host-agents",
       host: nil,
       services: [],
       form: nil,
       editing: nil,
       errors: %{},
       online: false,
       protocols: HostService.protocols()
     )}
  end

  @impl true
  def handle_info(:agents_changed, %{assigns: %{host: %{id: id}}} = socket),
    do: {:noreply, assign(socket, :online, online?(id))}

  def handle_info(:agents_changed, socket), do: {:noreply, socket}

  @impl true
  def handle_params(%{"id" => id}, _uri, socket) do
    case Hosts.get_host(id) do
      nil ->
        {:noreply,
         socket
         |> put_flash(:error, dgettext("errors", "Host agent not found"))
         |> push_navigate(to: ~p"/system/host-agents")}

      host ->
        {:noreply, socket |> assign(host: host) |> close_form() |> reload()}
    end
  end

  @impl true
  def handle_event("refresh_grid", _params, socket),
    do: {:noreply, reload(socket)}

  def handle_event("add_service", _params, socket) do
    {:noreply,
     assign(socket, editing: nil, form: to_form(%{"name" => ""}, as: :service), errors: %{})}
  end

  def handle_event(
        "save_service",
        %{"service" => params},
        %{assigns: %{form: %Phoenix.HTML.Form{}}} = socket
      ) do
    attrs = %{
      "host_id" => socket.assigns.host.id,
      "name" => params["name"],
      "endpoints" =>
        Map.new(socket.assigns.protocols, &{&1, String.trim(params[&1] || "")})
        |> Map.reject(fn {_api, url} -> url == "" end)
    }

    result =
      case socket.assigns.editing do
        nil -> HostServices.create(attrs)
        service -> HostServices.update(service, attrs)
      end

    case result do
      {:ok, service} ->
        Backplane.Admin.Audit.record("host_api_service.save", "host_api_service", service.id)

        {:noreply,
         socket
         |> close_form()
         |> put_flash(:info, dgettext("admin", "API service saved"))
         |> reload()}

      {:error, changeset} ->
        {:noreply, assign(socket, form: to_form(params, as: :service), errors: errors(changeset))}
    end
  end

  def handle_event("save_service", _params, socket), do: {:noreply, socket}

  def handle_event("edit_service", %{"id" => id}, socket) do
    case owned_service(socket, id) do
      nil ->
        {:noreply, put_flash(socket, :error, dgettext("errors", "API service not found"))}

      service ->
        params = Map.put(service.endpoints, "name", service.name)

        {:noreply,
         assign(socket, editing: service, form: to_form(params, as: :service), errors: %{})}
    end
  end

  def handle_event("cancel", _params, socket), do: {:noreply, close_form(socket)}

  def handle_event("set_enabled", %{"id" => id, "enabled" => value}, socket)
      when value in ["true", "false"] do
    case owned_service(socket, id) do
      nil ->
        {:noreply, put_flash(socket, :error, dgettext("errors", "API service not found"))}

      service ->
        case HostServices.update(service, %{enabled: value == "true"}) do
          {:ok, saved} ->
            Backplane.Admin.Audit.record("host_api_service.save", "host_api_service", saved.id)

            {:noreply,
             socket |> put_flash(:info, dgettext("admin", "API service saved")) |> reload()}

          {:error, _changeset} ->
            {:noreply,
             socket
             |> put_flash(:error, dgettext("errors", "Could not change API service status"))
             |> reload()}
        end
    end
  end

  def handle_event("delete_service", %{"id" => id}, socket) do
    case owned_service(socket, id) do
      nil ->
        {:noreply, put_flash(socket, :error, dgettext("errors", "API service not found"))}

      service ->
        case HostServices.delete(service) do
          {:ok, deleted} ->
            Backplane.Admin.Audit.record(
              "host_api_service.delete",
              "host_api_service",
              deleted.id
            )

            {:noreply,
             socket |> put_flash(:info, dgettext("admin", "API service deleted")) |> reload()}

          {:error, _changeset} ->
            {:noreply,
             put_flash(
               socket,
               :error,
               dgettext("errors", "Detach providers before deleting this service")
             )}
        end
    end
  end

  defp owned_service(socket, id) do
    case HostServices.get(id) do
      %{host_id: host_id} = service when host_id == socket.assigns.host.id -> service
      _ -> nil
    end
  end

  defp reload(socket) do
    id = socket.assigns.host.id
    assign(socket, services: HostServices.list_for_host(id), online: online?(id))
  end

  defp online?(id), do: match?({:ok, %{status: :online}}, AgentManage.get_agent(id))

  defp close_form(socket), do: assign(socket, editing: nil, form: nil, errors: %{})

  defp errors(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {message, _opts} -> message end)
  end

  defp label("openai_embeddings"), do: dgettext("admin", "OpenAI Embeddings")
  defp label("openai_chat_completions"), do: dgettext("admin", "OpenAI Chat Completions")
  defp label("openai_responses"), do: dgettext("admin", "OpenAI Responses")
  defp label("anthropic_messages"), do: dgettext("admin", "Anthropic Messages")

  defp endpoint_label(api), do: dgettext("admin", "%{api} endpoint URL", api: label(api))

  @impl true
  def render(assigns) do
    ~H"""
    <.host_agent_details :if={@host} host={@host} online={@online} active="services">
      <section aria-labelledby="host-api-services-heading" class="space-y-4">
        <div class="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
          <div>
            <h2 id="host-api-services-heading" class="text-xl font-semibold">{dgettext("admin", "API Services")}</h2>
            <p class="mt-2 text-sm text-on-surface-variant">
              {dgettext("admin", "Configure exact endpoints reachable from this host. Select the service in an LLM or Embedding provider.")}
            </p>
          </div>
          <.dm_btn id="add-host-api-service" type="button" variant="primary" class="shrink-0 self-start"
            aria-haspopup="dialog" phx-click={JS.push("add_service") |> JS.push_focus()}>
            {dgettext("admin", "Add API Service")}
          </.dm_btn>
        </div>

        <p :if={@services == []} id="host-api-services-empty" class="rounded-[var(--radius-sm)] border border-outline-variant p-4 text-sm text-on-surface-variant">
          {dgettext("admin", "No API services configured. Use Add API Service to configure one.")}
        </p>
        <div :if={@services != []} class="overflow-x-auto" role="region" aria-labelledby="host-api-services-heading" tabindex="0">
          <.admin_data_grid id="host-api-services-table" data={@services} class="w-full" compact hover>
            <:col :let={service} label={dgettext("common", "Name")} class="min-w-28 wrap-anywhere">
              <span id={"host-api-service-#{service.id}"} class="font-medium">{service.name}</span>
            </:col>
            <:col :let={service} label={dgettext("common", "Status")} filter_options={enum_options(:enabled)}>
              <.dm_badge data-grid-value={to_string(service.enabled)} variant={if service.enabled, do: "success", else: "neutral"} size="sm">
                {if service.enabled, do: dgettext("common", "Enabled"), else: dgettext("common", "Disabled")}
              </.dm_badge>
            </:col>
            <:col :let={service} label={dgettext("admin", "Endpoints")} class="min-w-44">
              <dl class="space-y-1 text-xs">
                <div :for={{api, url} <- Enum.sort(service.endpoints)}>
                  <dt class="font-medium">{label(api)}</dt>
                  <dd class="font-mono wrap-anywhere">{url}</dd>
                </div>
              </dl>
            </:col>
            <:col :let={service} label={dgettext("common", "Actions")}>
              <div class="flex items-center gap-1">
                <.dm_tooltip :let={attrs} content={dgettext("common", "Edit")} position="bottom">
                  <.dm_btn {attrs} id={"edit-host-api-service-#{service.id}"} type="button" size="xs" shape="circle" variant="outline"
                    aria-label={dgettext("admin", "Edit %{name}", name: service.name)} aria-haspopup="dialog"
                    phx-click={JS.push("edit_service", value: %{id: service.id}) |> JS.push_focus()}>
                    <.dm_mdi name="pencil" class="size-4" aria-hidden="true" />
                  </.dm_btn>
                </.dm_tooltip>
                <.dm_tooltip :let={attrs} content={if service.enabled, do: dgettext("common", "Disable"), else: dgettext("common", "Enable")} position="bottom">
                  <.dm_btn {attrs} id={"toggle-host-api-service-#{service.id}"} type="button" size="xs" shape="circle" variant="outline"
                    aria-label={if service.enabled, do: dgettext("admin", "Disable %{name}", name: service.name), else: dgettext("admin", "Enable %{name}", name: service.name)}
                    phx-click="set_enabled" phx-value-id={service.id} phx-value-enabled={to_string(!service.enabled)}>
                    <.dm_mdi name={if service.enabled, do: "pause", else: "play"} class="size-4" aria-hidden="true" />
                  </.dm_btn>
                </.dm_tooltip>
                <.dm_tooltip :let={attrs} content={dgettext("common", "Delete")} position="bottom">
                  <.dm_btn {attrs} id={"delete-host-api-service-#{service.id}"} type="button" size="xs" shape="circle" variant="error"
                    aria-label={dgettext("admin", "Delete %{name}", name: service.name)}
                    phx-click="delete_service" phx-value-id={service.id} data-confirm={dgettext("admin", "Delete this API service?")}>
                    <.dm_mdi name="delete" class="size-4" aria-hidden="true" />
                  </.dm_btn>
                </.dm_tooltip>
              </div>
            </:col>
          </.admin_data_grid>
        </div>
      </section>

      <.dm_modal :if={@form} id="host-api-service-modal" size="lg" phx-hook="OpenAIServiceModal"
        phx-remove={JS.dispatch("click", to: "#host-api-service-modal .dialog-close") |> JS.pop_focus()}
        close_label={dgettext("common", "Close")}>
        <:title>{if @editing, do: dgettext("admin", "Edit API Service"), else: dgettext("admin", "Add API Service")}</:title>
        <:body class="min-h-0 overscroll-contain">
          <.form for={@form} id="host-api-service-form" phx-submit="save_service" class="space-y-4">
            <.dm_input id="host-api-service-name" name="service[name]" label={dgettext("common", "Name")}
              value={@form[:name].value} errors={Map.get(@errors, :name, [])} autofocus required />
            <div :for={api <- @protocols}>
              <.dm_input id={"host-api-service-#{api}"} name={"service[#{api}]"} label={endpoint_label(api)}
                value={@form[api].value} placeholder="http://127.0.0.1:8000/v1/..." />
            </div>
            <p :for={error <- Map.values(Map.drop(@errors, [:name])) |> List.flatten()} role="alert" class="text-sm text-error">{error}</p>
            <p class="text-sm text-on-surface-variant">{dgettext("admin", "Leave unsupported APIs empty. URLs are used exactly as configured.")}</p>
          </.form>
        </:body>
        <:footer>
          <.dm_btn type="button" variant="ghost" phx-click="cancel">{dgettext("common", "Cancel")}</.dm_btn>
          <.dm_btn id="save-host-api-service" type="submit" form="host-api-service-form" variant="primary"
            phx-disable-with={dgettext("common", "Saving...")}>{dgettext("common", "Save")}</.dm_btn>
        </:footer>
      </.dm_modal>
    </.host_agent_details>
    """
  end
end
