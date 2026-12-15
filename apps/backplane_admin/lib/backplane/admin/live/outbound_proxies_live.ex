defmodule Backplane.Admin.OutboundProxiesLive do
  use Backplane.Admin, :live_view

  alias Backplane.Admin.{Audit, Layouts}
  alias Backplane.OutboundProxies

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(Layouts.system_config_page(:proxies))
     |> assign(proxies: OutboundProxies.list())}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    case socket.assigns.live_action do
      :index ->
        {:noreply, assign(socket, editing: nil, form: nil)}

      :new ->
        {:noreply, edit(socket, %OutboundProxies{})}

      :edit ->
        case OutboundProxies.get(params["id"]) do
          nil -> {:noreply, missing(socket)}
          proxy -> {:noreply, edit(socket, proxy)}
        end
    end
  end

  @impl true
  def handle_event(
        "save",
        %{"proxy" => params},
        %{assigns: %{editing: %OutboundProxies{} = editing}} = socket
      ) do
    case OutboundProxies.save(editing, params) do
      {:ok, proxy} ->
        action = if editing.id, do: "outbound_proxy.update", else: "outbound_proxy.create"
        Audit.record(action, "outbound_proxy", proxy.id)

        {:noreply,
         socket
         |> assign(proxies: OutboundProxies.list())
         |> put_flash(:info, dgettext("admin", "Proxy saved."))
         |> push_patch(to: ~p"/system/config/proxies")}

      {:error, changeset} ->
        {:noreply, assign(socket, form: to_form(changeset, as: :proxy))}
    end
  end

  def handle_event("cancel", _params, socket),
    do: {:noreply, push_patch(socket, to: ~p"/system/config/proxies")}

  def handle_event("delete", %{"id" => id}, socket) do
    with %OutboundProxies{} = proxy <- OutboundProxies.get(id),
         {:ok, _proxy} <- OutboundProxies.delete(proxy) do
      Audit.record("outbound_proxy.delete", "outbound_proxy", id)

      {:noreply,
       socket
       |> assign(proxies: OutboundProxies.list())
       |> put_flash(:info, dgettext("admin", "Proxy deleted."))}
    else
      nil ->
        {:noreply, missing(socket)}

      {:error, _changeset} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           dgettext(
             "errors",
             "This proxy is in use. Clear its assignments before deleting it."
           )
         )}
    end
  end

  defp edit(socket, proxy) do
    assign(socket, editing: proxy, form: to_form(OutboundProxies.changeset(proxy), as: :proxy))
  end

  defp missing(socket) do
    socket
    |> assign(proxies: OutboundProxies.list())
    |> put_flash(:error, dgettext("errors", "Proxy not found."))
    |> push_patch(to: ~p"/system/config/proxies")
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.system_config current_path={@current_path} title={@page_title}>
      <p class="text-sm text-on-surface-variant">
        {dgettext("admin", "Manage HTTP forward proxies for outbound connections.")}
      </p>
      <div class="min-w-0 overflow-x-auto">
        <.admin_data_grid id="outbound-proxies" data={@proxies} pagination={false} show_empty>
          <:toolbar>
            <.dm_tooltip :let={attrs} content={dgettext("admin", "Add proxy")} position="bottom">
              <.dm_btn {attrs} id="add-proxy" patch={~p"/system/config/proxies/new"} variant="primary"
                size="xs" shape="square" aria-label={dgettext("admin", "Add proxy")} phx-click={JS.push_focus()}>
                <.dm_mdi name="plus" class="size-4" aria-hidden="true" />
              </.dm_btn>
            </.dm_tooltip>
          </:toolbar>
          <:col :let={proxy} label={dgettext("common", "Name")}>{proxy.name}</:col>
          <:col :let={proxy} label={dgettext("admin", "Proxy URL")}>
            <span class="break-all font-mono">{proxy.url}</span>
          </:col>
          <:col :let={proxy} label={dgettext("common", "Actions")}>
            <div class="flex gap-1">
              <.dm_tooltip :let={attrs} content={dgettext("common", "Edit")} position="bottom">
                <.dm_btn {attrs} patch={~p"/system/config/proxies/#{proxy.id}/edit"} size="xs" shape="circle"
                  variant="ghost" aria-label={dgettext("admin", "Edit %{name}", name: proxy.name)}
                  phx-click={JS.push_focus()}>
                  <.dm_mdi name="pencil" class="size-4" aria-hidden="true" />
                </.dm_btn>
              </.dm_tooltip>
              <.dm_tooltip :let={attrs} content={dgettext("common", "Delete")} position="bottom">
                <.dm_btn {attrs} type="button" size="xs" shape="circle" variant="error"
                  aria-label={dgettext("admin", "Delete %{name}", name: proxy.name)}
                  phx-click="delete" phx-value-id={proxy.id}
                  data-confirm={dgettext("admin", "Delete proxy %{name}?", name: proxy.name)}>
                  <.dm_mdi name="delete" class="size-4" aria-hidden="true" />
                </.dm_btn>
              </.dm_tooltip>
            </div>
          </:col>
        </.admin_data_grid>
      </div>

      <.dm_modal :if={@form} id="outbound-proxy-modal" size="md"
        phx-hook="OpenAIServiceModal"
        phx-remove={JS.dispatch("click", to: "#outbound-proxy-modal .dialog-close") |> JS.pop_focus()}>
        <:title>
          {if @editing.id, do: dgettext("admin", "Edit proxy"), else: dgettext("admin", "Add proxy")}
        </:title>
        <:body>
          <.form for={@form} id="outbound-proxy-form" phx-submit="save" class="space-y-4">
            <.dm_input field={@form[:name]} label={dgettext("common", "Name")} required autofocus />
            <.dm_input field={@form[:url]} label={dgettext("admin", "Proxy URL")}
              type="url" placeholder="http://proxy.example.com:3128" required
              helper={dgettext("admin", "Enter an HTTP proxy address without embedded credentials. It can tunnel HTTPS connections.")} />
          </.form>
        </:body>
        <:footer>
          <.dm_btn patch={~p"/system/config/proxies"} variant="ghost">{dgettext("common", "Cancel")}</.dm_btn>
          <.dm_btn native_submit form="outbound-proxy-form" variant="primary" phx-disable-with={dgettext("common", "Saving...")}>
            {dgettext("common", "Save")}
          </.dm_btn>
        </:footer>
      </.dm_modal>
    </Layouts.system_config>
    """
  end
end
