defmodule Backplane.Admin.OutboundProxiesLive do
  use Backplane.Admin, :live_view

  alias Backplane.Admin.Audit
  alias Backplane.OutboundProxies

  @impl true
  def mount(_params, _session, socket) do
    {:ok, assign(socket, current_path: "/system/proxies", proxies: OutboundProxies.list())}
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
         |> push_patch(to: ~p"/system/proxies")}

      {:error, changeset} ->
        {:noreply, assign(socket, form: to_form(changeset, as: :proxy))}
    end
  end

  def handle_event("cancel", _params, socket),
    do: {:noreply, push_patch(socket, to: ~p"/system/proxies")}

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
             "This proxy is in use. Remove it from its upstreams before deleting it."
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
    |> push_patch(to: ~p"/system/proxies")
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="space-y-6">
      <div class="flex flex-wrap items-start justify-between gap-4">
        <div>
          <h1 class="text-3xl font-bold">{dgettext("admin", "Outbound Proxies")}</h1>
          <p class="mt-1 text-sm text-on-surface-variant">
            {dgettext("admin", "Manage HTTP forward proxies for LLM, MCP, Skills, and Plugins upstreams.")}
          </p>
        </div>
        <.dm_btn patch={~p"/system/proxies/new"} variant="primary">{dgettext("common", "Add")}</.dm_btn>
      </div>

      <p :if={@proxies == []} class="text-sm text-on-surface-variant">
        {dgettext("admin", "No outbound proxies configured.")}
      </p>
      <div :if={@proxies != []} class="overflow-x-auto">
        <.admin_data_grid id="outbound-proxies" data={@proxies} pagination={false}>
          <:col :let={proxy} label={dgettext("common", "Name")}>{proxy.name}</:col>
          <:col :let={proxy} label={dgettext("admin", "Proxy URL")}>
            <span class="break-all font-mono">{proxy.url}</span>
          </:col>
          <:col :let={proxy} label={dgettext("common", "Actions")}>
            <div class="flex gap-1">
              <.dm_btn patch={~p"/system/proxies/#{proxy.id}/edit"} size="xs" shape="circle"
                variant="ghost" title={dgettext("common", "Edit")} aria-label={dgettext("admin", "Edit %{name}", name: proxy.name)}>
                <.dm_mdi name="pencil" class="h-4 w-4" />
              </.dm_btn>
              <.dm_btn type="button" size="xs" shape="circle" variant="error"
                title={dgettext("common", "Delete")} aria-label={dgettext("admin", "Delete %{name}", name: proxy.name)}
                phx-click="delete" phx-value-id={proxy.id}
                data-confirm={dgettext("admin", "Delete proxy %{name}?", name: proxy.name)}>
                <.dm_mdi name="delete" class="h-4 w-4" />
              </.dm_btn>
            </div>
          </:col>
        </.admin_data_grid>
      </div>

      <.dm_modal :if={@form} id="outbound-proxy-modal" size="md"
        phx-hook="OpenAIServiceModal" phx-remove={JS.pop_focus()}>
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
          <.dm_btn patch={~p"/system/proxies"} variant="ghost">{dgettext("common", "Cancel")}</.dm_btn>
          <.dm_btn type="submit" form="outbound-proxy-form" variant="primary">{dgettext("common", "Save")}</.dm_btn>
        </:footer>
      </.dm_modal>
    </div>
    """
  end
end
