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
     assign(socket,
       editing: nil,
       form: service_form(%{"name" => "", "base_url" => "", "types" => []}),
       errors: %{}
     )}
  end

  def handle_event("validate_service", %{"service" => params}, socket) do
    {:noreply, assign(socket, form: service_form(params, socket.assigns.form), errors: %{})}
  end

  def handle_event(
        "save_service",
        %{"service" => params},
        %{assigns: %{form: %Phoenix.HTML.Form{}}} = socket
      ) do
    form = service_form(params, socket.assigns.form)

    attrs = %{
      "host_id" => socket.assigns.host.id,
      "name" => params["name"],
      "base_url" => base_url(form.params),
      "endpoints" => endpoints(form.params)
    }

    result =
      if attrs["base_url"] != "" do
        case socket.assigns.editing do
          nil -> HostServices.create(attrs)
          service -> HostServices.update(service, attrs)
        end
      else
        {:invalid_address,
         %{
           base_url: [
             dgettext("errors", "Enter an HTTP(S) address without credentials, query or fragment")
           ]
         }}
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
        {:noreply, assign(socket, form: form, errors: errors(changeset))}

      {:invalid_address, errors} ->
        {:noreply, assign(socket, form: form, errors: errors)}
    end
  end

  def handle_event("save_service", _params, socket), do: {:noreply, socket}

  def handle_event("edit_service", %{"id" => id}, socket) do
    case owned_service(socket, id) do
      nil ->
        {:noreply, put_flash(socket, :error, dgettext("errors", "API service not found"))}

      service ->
        params = service_params(service)

        {:noreply, assign(socket, editing: service, form: service_form(params), errors: %{})}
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
               dgettext(
                 "errors",
                 "Detach providers and MCP upstreams before deleting this service"
               )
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

  defp service_form(params, previous \\ nil) do
    previous_paths = if previous, do: previous.params["paths"], else: %{}

    paths =
      Map.new(HostService.protocols(), &{&1, default_path(&1)})
      |> Map.merge(previous_paths || %{})
      |> Map.merge(params["paths"] || %{})

    params
    |> Map.put("paths", paths)
    |> Map.put("types", Enum.filter(List.wrap(params["types"]), &(&1 in HostService.protocols())))
    |> to_form(as: :service)
  end

  defp service_params(service) do
    {_api, first_url} = Enum.sort(service.endpoints) |> hd()
    base_url = service.base_url || address(first_url)

    paths =
      Map.new(service.endpoints, fn {api, url} ->
        {api,
         if(url == base_url or String.starts_with?(url, base_url <> "/"),
           do: String.replace_prefix(url, base_url, ""),
           else: url
         )}
      end)

    %{
      "name" => service.name,
      "base_url" => base_url,
      "types" => Map.keys(service.endpoints),
      "paths" => paths
    }
  end

  defp address(url), do: Regex.run(~r/\Ahttps?:\/\/[^\/?#]+/i, url) |> hd()

  defp base_url(params), do: String.trim(params["base_url"] || "") |> String.trim_trailing("/")

  defp endpoints(params) do
    base_url = base_url(params)

    Map.new(params["types"], fn api ->
      path = String.trim(params["paths"][api] || "")

      url =
        cond do
          String.starts_with?(path, ["http://", "https://"]) -> path
          path == "" or String.starts_with?(path, "/") -> base_url <> path
          true -> path
        end

      {api, url}
    end)
  end

  defp default_path("openai_embeddings"), do: "/v1/embeddings"
  defp default_path("openai_chat_completions"), do: "/v1/chat/completions"
  defp default_path("openai_responses"), do: "/v1/responses"
  defp default_path("anthropic_messages"), do: "/v1/messages"
  defp default_path("mcp"), do: "/mcp"

  defp label("openai_embeddings"), do: dgettext("admin", "OpenAI Embeddings")
  defp label("openai_chat_completions"), do: dgettext("admin", "OpenAI Chat Completions")
  defp label("openai_responses"), do: dgettext("admin", "OpenAI Responses")
  defp label("anthropic_messages"), do: dgettext("admin", "Anthropic Messages")

  defp label("mcp"), do: dgettext("admin", "MCP")

  defp endpoint_label(api), do: dgettext("admin", "%{api} path", api: label(api))

  @impl true
  def render(assigns) do
    ~H"""
    <.host_agent_details :if={@host} host={@host} online={@online} active="services">
      <section aria-labelledby="host-api-services-heading" class="space-y-4">
        <div class="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
          <div>
            <h2 id="host-api-services-heading" class="text-xl font-semibold">{dgettext("admin", "API Services")}</h2>
            <p class="mt-2 text-sm text-on-surface-variant">
              {dgettext("admin", "Configure local services reachable from this host. Select them in Llama providers or MCP upstreams.")}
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
          <.form for={@form} id="host-api-service-form" phx-change="validate_service" phx-submit="save_service" class="space-y-4">
            <.dm_input id="host-api-service-name" name="service[name]" label={dgettext("common", "Name")}
              value={@form[:name].value} errors={Map.get(@errors, :name, [])} autofocus required />
            <.dm_input id="host-api-service-address" name="service[base_url]" label={dgettext("admin", "Address")}
              value={@form[:base_url].value} errors={Map.get(@errors, :base_url, [])}
              placeholder="http://127.0.0.1:8000" required />
            <fieldset class="min-w-0 space-y-2">
              <legend class="text-sm font-medium">{dgettext("admin", "Types")}</legend>
              <input type="hidden" name="service[types][]" value="" />
              <div class="grid gap-2 sm:grid-cols-2">
                <.dm_checkbox :for={api <- @protocols} id={"host-api-service-type-#{api}"}
                  name="service[types][]" value={api} hidden_input={false}
                  checked={api in @form[:types].value} label={label(api)} />
              </div>
            </fieldset>
            <div :for={api <- @protocols} :if={api in @form[:types].value}>
              <.dm_input id={"host-api-service-#{api}"} name={"service[paths][#{api}]"} label={endpoint_label(api)}
                value={@form.params["paths"][api]} placeholder={default_path(api)} />
            </div>
            <p :for={error <- Map.values(Map.drop(@errors, [:name, :base_url])) |> List.flatten()} role="alert" class="text-sm text-error">{error}</p>
            <p class="text-sm text-on-surface-variant">{dgettext("admin", "Select supported types and configure each path from this address. Full HTTP(S) endpoint URLs are also accepted.")}</p>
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
