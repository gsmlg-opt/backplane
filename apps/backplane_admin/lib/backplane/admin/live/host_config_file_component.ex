defmodule Backplane.Admin.HostConfigFileComponent do
  use Backplane.Admin, :live_component

  alias Backplane.Admin.Audit
  alias Backplane.Skills.AgentManage

  @impl true
  def mount(socket) do
    {:ok, assign(socket, file: nil, draft: nil, operation: nil, error: nil, saved: false)}
  end

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, assigns)

    %{
      active: active,
      online: online,
      supported: supported,
      file: file,
      operation: operation,
      error: error
    } =
      socket.assigns

    if connected?(socket) and active and online and supported and is_nil(file) and
         is_nil(operation) and
         is_nil(error) do
      {:ok, read_file(socket)}
    else
      {:ok, socket}
    end
  end

  @impl true
  def handle_event(
        "reload",
        _,
        %{assigns: %{online: true, supported: true, operation: nil}} = socket
      ) do
    {:noreply, read_file(socket)}
  end

  def handle_event(
        "change",
        %{"host_config_file" => %{"content" => content, "revision" => revision}},
        %{assigns: %{file: %{"revision" => current}, operation: nil}} = socket
      )
      when is_binary(content) do
    socket = assign(socket, draft: content, saved: false)
    {:noreply, if(revision == current, do: socket, else: assign(socket, :error, :conflict))}
  end

  def handle_event(
        "save",
        %{"host_config_file" => %{"content" => content, "revision" => revision}},
        %{
          assigns: %{
            online: true,
            supported: true,
            file: %{"revision" => current},
            operation: nil,
            error: error
          }
        } = socket
      )
      when is_binary(content) and error not in [:conflict, :unconfirmed] do
    socket = assign(socket, draft: content, saved: false)
    host_id = socket.assigns.host_id

    if revision == current do
      {:noreply,
       socket
       |> assign(operation: :save, error: nil)
       |> start_async(:save, fn ->
         with {:ok, file} <- AgentManage.write_config_file(host_id, revision, content) do
           Audit.record("host_agent.config_file.update", "host_agent", host_id)
           {:ok, file}
         end
       end)}
    else
      {:noreply, assign(socket, :error, :conflict)}
    end
  end

  def handle_event(event, _params, socket) when event in ["change", "reload", "save"],
    do: {:noreply, socket}

  defp read_file(socket) do
    host_id = socket.assigns.host_id

    socket
    |> assign(operation: :read, saved: false)
    |> start_async(:read, fn -> AgentManage.read_config_file(host_id) end)
  end

  @impl true
  def handle_async(operation, {:ok, {:ok, file}}, socket) do
    {:noreply,
     assign(socket,
       file: file,
       draft: file["content"],
       operation: nil,
       error: nil,
       saved: operation == :save
     )}
  end

  def handle_async(:save, {:ok, {:error, reason}}, socket)
      when reason in [:timeout, :not_connected, :invalid_response, :unauthorized] do
    {:noreply, assign(socket, operation: nil, error: :unconfirmed)}
  end

  def handle_async(:read, {:ok, {:error, :protected_settings}}, socket),
    do: {:noreply, assign(socket, operation: nil, error: :protected_file)}

  def handle_async(_operation, {:ok, {:error, reason}}, socket),
    do: {:noreply, assign(socket, operation: nil, error: reason)}

  def handle_async(operation, {:exit, _reason}, socket) do
    error = if operation == :save, do: :unconfirmed, else: :unavailable
    {:noreply, assign(socket, operation: nil, error: error)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <section id={@id} aria-busy={to_string(not is_nil(@operation))}>
      <.dm_settings_list>
        <.dm_settings_section title={dgettext("admin", "Configuration file")}>
          <.dm_settings_tile
            title={if @file, do: dgettext("admin", "%{format} configuration", format: String.upcase(@file["format"])), else: dgettext("admin", "Host Agent")}
            description={@file && @file["path"]}
            stacked
          >
            <div class="w-full min-w-0 space-y-3">
              <p :if={!@online} role="status" class="text-sm text-on-surface-variant">
                {dgettext("admin", "Host Agent is offline. Reconnect it to edit its configuration file.")}
              </p>
              <p :if={@online and !@supported} role="status" class="text-sm text-on-surface-variant">
                {dgettext("admin", "Update this Host Agent to enable remote configuration editing.")}
              </p>
              <p :if={@operation == :read} role="status" class="text-sm text-on-surface-variant">
                {dgettext("admin", "Reading the file from the host…")}
              </p>
              <p :if={@error} role="alert" class="text-sm text-error">{error_message(@error)}</p>
              <p :if={@saved} role="status" class="text-sm text-success">
                {dgettext("admin", "Saved on the host. Restart Host Agent to apply the configuration.")}
              </p>

              <form :if={@file} id="host-config-file-form" phx-change="change" phx-submit="save" phx-target={@myself} class="w-full min-w-0 space-y-3">
                <input type="hidden" name="host_config_file[revision]" value={@file["revision"]} />
                <.dm_textarea
                  id="host-config-content"
                  name="host_config_file[content]"
                  label={dgettext("admin", "%{format} configuration", format: String.upcase(@file["format"]))}
                  label_class="sr-only"
                  helper={dgettext("admin", "The host keeps its token. Restart Host Agent after saving to apply changes.")}
                  value={@draft}
                  rows={16}
                  textarea_class="w-full font-mono text-sm"
                  spellcheck="false"
                  readonly={not is_nil(@operation)}
                  phx-debounce="300"
                />
                <div class="flex flex-wrap gap-2">
                  <.dm_btn id="save-host-config-file" type="submit" size="sm" variant="primary"
                    disabled={!@online or !@supported or @operation != nil or @error in [:conflict, :unconfirmed]}
                    phx-disable-with={dgettext("common", "Saving...")}>
                    {if @operation == :save, do: dgettext("common", "Saving..."), else: dgettext("admin", "Save file")}
                  </.dm_btn>
                  <.dm_btn id="reload-host-config-file" type="button" size="sm" variant="outline"
                    disabled={!@online or !@supported or @operation != nil}
                    data-confirm={@draft != @file["content"] && dgettext("admin", "Discard your edits and reload the file from the host?")}
                    phx-click="reload" phx-target={@myself}>
                    {dgettext("admin", "Reload file")}
                  </.dm_btn>
                </div>
              </form>

              <.dm_btn :if={!@file and not is_nil(@error) and @online and @supported} type="button" size="sm" variant="outline"
                disabled={@operation != nil} phx-click="reload" phx-target={@myself}>
                {dgettext("common", "Retry")}
              </.dm_btn>
            </div>
          </.dm_settings_tile>
        </.dm_settings_section>
      </.dm_settings_list>
    </section>
    """
  end

  defp error_message(:conflict),
    do:
      dgettext(
        "errors",
        "The file changed on the host. Copy any edits you want to keep, then reload the file."
      )

  defp error_message(:protected_settings),
    do:
      dgettext(
        "errors",
        "Keep the host ID, hub URL and token placeholder unchanged. Edit credentials directly on the host."
      )

  defp error_message(:protected_file),
    do:
      dgettext(
        "errors",
        "Check the connection settings and credentials in this file directly on the host before editing remotely."
      )

  defp error_message(:invalid_config),
    do:
      dgettext(
        "errors",
        "Invalid configuration. Check the file syntax and required agent settings."
      )

  defp error_message(:too_large),
    do: dgettext("errors", "The file exceeds the 64 KiB editing limit.")

  defp error_message(:read_only),
    do: dgettext("errors", "The configuration file is read-only on the host.")

  defp error_message(:unconfirmed),
    do:
      dgettext(
        "errors",
        "The host did not confirm the save. Reload the file to check its contents."
      )

  defp error_message(:timeout),
    do: dgettext("errors", "The host did not respond in time. Try reading the file again.")

  defp error_message(_),
    do: dgettext("errors", "Unable to access the configuration file on this host.")
end
