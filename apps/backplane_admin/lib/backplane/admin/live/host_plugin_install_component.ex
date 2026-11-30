defmodule Backplane.Admin.HostPluginInstallComponent do
  @moduledoc false
  use Backplane.Admin, :live_component

  alias Backplane.Skills.AgentPlugins

  @impl true
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:runtime, fn -> "" end)
     |> assign_new(:directory, fn -> "" end)
     |> assign_new(:browser, fn -> nil end)
     |> assign_new(:browsing, fn -> nil end)
     |> assign_new(:error, fn -> nil end)}
  end

  @impl true
  def handle_event("change", %{"install" => params}, socket) do
    {:noreply, update_form(socket, params)}
  end

  def handle_event("browse", params, %{assigns: %{host_id: host_id}} = socket) do
    request = make_ref()
    path = params["directory"]

    {:noreply,
     socket
     |> assign(browsing: request, error: nil)
     |> start_async({:browse, request}, fn -> AgentPlugins.browse_directories(host_id, path) end)}
  end

  def handle_event(
        "use_directory",
        _params,
        %{assigns: %{browser: %{"directory" => path}}} = socket
      ) do
    {:noreply, assign(socket, directory: path, browser: nil, browsing: nil, error: nil)}
  end

  def handle_event(
        "install",
        %{"install" => %{"runtime" => runtime, "directory" => directory} = params},
        %{assigns: %{host_id: host_id, runtime_options: options}} = socket
      )
      when is_binary(runtime) and is_binary(directory) do
    socket = update_form(socket, params)

    with true <- List.keymember?(options, runtime, 0),
         {:ok, %{"valid" => true} = result} <-
           AgentPlugins.install_on_host(host_id, runtime, directory) do
      send(self(), {:host_plugin_installed, host_id, result})
      {:noreply, socket}
    else
      false -> {:noreply, assign(socket, error: error_message(:invalid_runtime))}
      {:ok, _result} -> {:noreply, assign(socket, error: error_message(:invalid_install))}
      {:error, reason} -> {:noreply, assign(socket, error: error_message(reason))}
    end
  end

  def handle_event("cancel", _params, socket) do
    send(self(), :close_host_plugin_install)
    {:noreply, socket}
  end

  @impl true
  def handle_async({:browse, request}, result, %{assigns: %{browsing: request}} = socket) do
    socket = assign(socket, :browsing, nil)

    case result do
      {:ok, {:ok, %{"directory" => path, "directories" => children} = page}}
      when is_binary(path) and is_list(children) ->
        {:noreply, assign(socket, browser: page, error: nil)}

      {:ok, {:error, reason}} ->
        {:noreply, assign(socket, error: error_message(reason))}

      _other ->
        {:noreply, assign(socket, error: error_message(:browse_failed))}
    end
  end

  def handle_async({:browse, _request}, _result, socket), do: {:noreply, socket}

  defp update_form(socket, %{"runtime" => runtime, "directory" => directory})
       when is_binary(runtime) and is_binary(directory) do
    assign(socket, runtime: runtime, directory: directory, error: nil)
  end

  defp update_form(socket, _params), do: socket

  defp error_message(:not_connected),
    do: dgettext("admin", "This Host Agent is offline.")

  defp error_message(:invalid_runtime),
    do: dgettext("admin", "Select a supported agent runtime.")

  defp error_message(:invalid_install),
    do: dgettext("admin", "The Host Agent could not verify the plugin installation.")

  defp error_message(:browse_failed),
    do: dgettext("admin", "The Host Agent could not list directories.")

  defp error_message(":invalid_install_directory"),
    do: dgettext("admin", "Choose a directory inside the Host Agent user's home directory.")

  defp error_message(":unexpected_target_contents"),
    do:
      dgettext(
        "admin",
        "That location contains a different installation. Choose another directory."
      )

  defp error_message("{:unknown_method," <> _),
    do: dgettext("admin", "Update this Host Agent to browse or use a custom directory.")

  defp error_message(reason) when is_binary(reason), do: reason
  defp error_message(reason), do: inspect(reason)

  defp directory_help("cursor") do
    dgettext(
      "admin",
      "Choose the directory that should contain hooks.json and mcp.json, such as a project's .cursor directory. Leave blank to use the current or default location."
    )
  end

  defp directory_help(_runtime) do
    dgettext(
      "admin",
      "Enter the parent directory using an absolute path or ~/ under the host user's home. Backplane appends the plugin folder name. Leave blank to use the current or default location."
    )
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div>
    <.dm_modal
      id={@id}
      phx-hook="OpenAIServiceModal"
      phx-target={@myself}
      phx-remove={JS.dispatch("click", to: "##{@id} .dialog-close") |> JS.pop_focus()}
      close_label={dgettext("common", "Close")}
    >
      <:title>{dgettext("admin", "Install Backplane Memory")}</:title>
      <:body>
        <.form for={%{}} id="host-plugin-install-form" phx-target={@myself} phx-submit="install" phx-change="change" class="space-y-4">
          <.dm_select id="plugin-install-runtime" name="install[runtime]" label={dgettext("admin", "Agent runtime")}
            value={@runtime} options={@runtime_options} prompt={dgettext("admin", "Select an agent runtime")} autofocus />
          <.dm_input id="plugin-install-directory" name="install[directory]" label={dgettext("admin", "Installation directory")}
            value={@directory} maxlength="4096" helper={directory_help(@runtime)} />
          <p :if={!@online} role="status" class="text-sm text-on-surface-variant">{error_message(:not_connected)}</p>
          <.dm_btn id="browse-plugin-directories" type="button" variant="outline" size="sm"
            phx-target={@myself} phx-click="browse" disabled={!@online or @browsing != nil}>
            {dgettext("admin", "Browse directories")}
          </.dm_btn>
          <p :if={@browsing} role="status" class="text-sm">{dgettext("admin", "Loading directories…")}</p>
          <div :if={@browser} id="plugin-directory-browser" class="min-w-0 space-y-2 rounded-md border border-outline-variant p-3">
            <p class="break-all font-mono text-sm">{@browser["directory"]}</p>
            <ul class="max-h-36 space-y-1 overflow-y-auto text-sm">
              <li :if={@browser["parent"]}>
                <button type="button" class="link" phx-target={@myself} phx-click="browse"
                  phx-value-directory={@browser["parent"]} disabled={@browsing != nil}>
                  {dgettext("admin", "Parent directory")}
                </button>
              </li>
              <li :for={directory <- @browser["directories"]}>
                <button type="button" class="link break-all" phx-target={@myself} phx-click="browse"
                  phx-value-directory={Path.join(@browser["directory"], directory)} disabled={@browsing != nil}>{directory}</button>
              </li>
            </ul>
            <p :if={@browser["truncated"]} class="text-sm text-on-surface-variant">
              {dgettext("admin", "More directories exist. Enter a path directly if needed.")}
            </p>
            <.dm_btn type="button" size="sm" variant="outline" phx-target={@myself} phx-click="use_directory" disabled={@browsing != nil}>
              {dgettext("admin", "Use this directory")}
            </.dm_btn>
          </div>
          <p :if={@error} role="alert" class="text-sm text-error break-words">{@error}</p>
        </.form>
      </:body>
      <:footer>
        <.dm_btn type="button" variant="ghost" phx-target={@myself} phx-click="cancel">{dgettext("common", "Cancel")}</.dm_btn>
        <.dm_btn type="submit" form="host-plugin-install-form" variant="primary" disabled={!@online or @runtime == "" or @browsing != nil}
          phx-disable-with={dgettext("admin", "Installing…")}>{dgettext("admin", "Install")}</.dm_btn>
      </:footer>
    </.dm_modal>
    </div>
    """
  end
end
