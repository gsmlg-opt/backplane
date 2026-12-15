defmodule Backplane.Admin.SystemConfigLive do
  use Backplane.Admin, :live_view

  import Backplane.Admin.Components.OutboundProxySelect

  alias Backplane.Admin.{Audit, Layouts}
  alias Backplane.Auth.{Notifications, PublicRead}
  alias Backplane.Monitor.ApiAccounts
  alias Backplane.OutboundProxies
  alias Backplane.SecretHub.{Sync, SyncWorker}
  alias Backplane.Settings

  @setting "monitor.api_usage.enabled"
  @mcp_compatibility "mcp.tool_name_compatibility.enabled"
  @account_settings ~w(auth.registration.open auth.mail.from auth.mail.postmark_credential)

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Settings.subscribe()

    {:ok, socket}
  end

  @impl true
  def handle_params(_params, _uri, socket) do
    section = socket.assigns.live_action
    socket = assign(socket, Layouts.system_config_page(section))
    {:noreply, load_section(socket, section)}
  end

  defp load_section(socket, :public_accounts), do: assign_accounts(socket)
  defp load_section(socket, :public_reads), do: assign_public_reads(socket)
  defp load_section(socket, :mcp_tool_names), do: assign_setting(socket, @mcp_compatibility)

  defp load_section(socket, :api_usage),
    do: assign(socket, fetching_enabled: ApiAccounts.fetching_enabled?())

  defp load_section(socket, :secrethub), do: assign_secrethub(socket)

  @impl true
  def handle_event(
        "account-setting",
        %{"config" => %{"key" => key, "value" => raw} = params},
        socket
      )
      when key in @account_settings and is_binary(raw) do
    with {:ok, value} <- account_value(key, String.trim(raw)),
         :ok <- save_account_setting(key, value, params) do
      Audit.record("system_setting.update", "system_setting", key)

      {:noreply,
       socket
       |> assign_accounts()
       |> put_flash(:info, dgettext("admin", "Account setting saved."))}
    else
      {:error, :outbound_proxy_unavailable} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           dgettext("errors", "The selected outbound proxy is unavailable.")
         )}

      _ ->
        {:noreply,
         put_flash(
           socket,
           :error,
           dgettext("errors", "Choose a valid account setting and try again.")
         )}
    end
  end

  def handle_event("account-setting", _, socket),
    do: {:noreply, put_flash(socket, :error, dgettext("errors", "Invalid account setting."))}

  def handle_event("set-fetching", %{"config" => %{"enabled" => value}}, socket)
      when value in [true, false, "true", "false"] do
    enabled = value in [true, "true"]

    case ApiAccounts.set_fetching_enabled(enabled) do
      :ok ->
        socket = assign(socket, fetching_enabled: ApiAccounts.fetching_enabled?())

        case Audit.record("system_setting.update", "system_setting", @setting) do
          {:ok, _event} ->
            {:noreply,
             socket
             |> clear_flash()
             |> put_flash(:info, dgettext("admin", "API information fetching updated."))}

          {:error, _reason} ->
            {:noreply,
             socket
             |> clear_flash()
             |> put_flash(
               :error,
               dgettext("errors", "Setting updated, but the audit record could not be saved.")
             )}
        end

      {:error, _reason} ->
        {:noreply,
         socket
         |> assign(fetching_enabled: ApiAccounts.fetching_enabled?())
         |> clear_flash()
         |> put_flash(
           :error,
           dgettext("errors", "Could not update API information fetching. Please try again.")
         )}
    end
  end

  def handle_event("set-fetching", _params, socket) do
    {:noreply,
     socket
     |> clear_flash()
     |> put_flash(:error, dgettext("errors", "Invalid API fetching setting."))}
  end

  def handle_event(
        "set-public-read",
        %{"public_read" => %{"surface" => surface, "enabled" => value}},
        socket
      )
      when surface in ["skills", "plugins", "marketplace"] and
             value in [true, false, "true", "false"] do
    kind = public_read_kind(surface)
    enabled = value in [true, "true"]
    socket = clear_flash(socket)

    case Settings.set(PublicRead.key(kind), enabled) do
      :ok ->
        socket = assign_public_reads(socket)

        case Audit.record("system_setting.update", "system_setting", PublicRead.key(kind)) do
          {:ok, _event} ->
            {:noreply, put_flash(socket, :info, dgettext("admin", "Public read setting saved."))}

          {:error, _reason} ->
            {:noreply,
             put_flash(
               socket,
               :error,
               dgettext("errors", "Setting updated, but the audit record could not be saved.")
             )}
        end

      {:error, _reason} ->
        {:noreply,
         socket
         |> assign_public_reads()
         |> put_flash(
           :error,
           dgettext("errors", "Could not update the public read setting. Please try again.")
         )}
    end
  end

  def handle_event("set-public-read", _params, socket) do
    {:noreply,
     socket
     |> clear_flash()
     |> put_flash(:error, dgettext("errors", "Invalid public read setting."))}
  end

  def handle_event("set-mcp-compatibility", %{"mcp" => %{"enabled" => value}}, socket)
      when value in [true, false, "true", "false"] do
    update_setting(
      socket,
      @mcp_compatibility,
      value in [true, "true"],
      dgettext("admin", "MCP tool name compatibility mode updated.")
    )
  end

  def handle_event("set-mcp-compatibility", _params, socket) do
    {:noreply,
     socket
     |> clear_flash()
     |> put_flash(:error, dgettext("errors", "Invalid MCP compatibility setting."))}
  end

  def handle_event("set-secrethub", %{"secrethub" => %{"enabled" => value}}, socket)
      when value in [true, false, "true", "false"] do
    update_setting(socket, Sync.enabled_key(), value in [true, "true"], "SecretHub sync updated.")
  end

  def handle_event("set-secrethub", _params, socket),
    do:
      {:noreply, socket |> clear_flash() |> put_flash(:error, "Invalid SecretHub sync setting.")}

  def handle_event("save-secrethub-socket", %{"secrethub" => %{"socket_path" => raw}}, socket)
      when is_binary(raw) do
    case String.trim(raw) do
      "" ->
        update_setting(socket, Sync.socket_key(), nil, "SecretHub Agent socket reset to default.")

      "/" <> _ = path ->
        update_setting(socket, Sync.socket_key(), path, "SecretHub Agent socket updated.")

      _ ->
        {:noreply,
         socket
         |> clear_flash()
         |> put_flash(:error, "The SecretHub Agent socket must be an absolute path.")}
    end
  end

  def handle_event("secrethub-sync-now", _params, socket) do
    socket = clear_flash(socket)

    case SyncWorker.enqueue() do
      {:ok, _job} ->
        {:noreply, socket |> assign_secrethub() |> put_flash(:info, "SecretHub sync queued.")}

      _ ->
        {:noreply,
         put_flash(socket, :error, "Could not queue a SecretHub sync. Please try again.")}
    end
  end

  @impl true
  def handle_info({:setting_changed, key, _value}, socket) do
    section = socket.assigns.live_action

    if key in section_keys(section) do
      {:noreply, load_section(socket, section)}
    else
      {:noreply, socket}
    end
  end

  defp section_keys(:public_accounts), do: @account_settings

  defp section_keys(:public_reads),
    do: Enum.map([:skills, :plugins, :marketplace], &PublicRead.key/1)

  defp section_keys(:mcp_tool_names), do: [@mcp_compatibility]
  defp section_keys(:api_usage), do: [@setting]
  defp section_keys(:secrethub), do: [Sync.enabled_key(), Sync.socket_key()]

  defp assign_setting(socket, @mcp_compatibility) do
    assign(socket, mcp_compatibility_enabled: Settings.get(@mcp_compatibility) == true)
  end

  defp assign_setting(socket, key) do
    if key in [Sync.enabled_key(), Sync.socket_key()], do: assign_secrethub(socket), else: socket
  end

  defp update_setting(socket, key, value, message) do
    socket = clear_flash(socket)

    case Settings.set(key, value) do
      :ok ->
        socket = assign_setting(socket, key)

        case Audit.record("system_setting.update", "system_setting", key) do
          {:ok, _event} ->
            {:noreply, put_flash(socket, :info, message)}

          {:error, _reason} ->
            {:noreply,
             put_flash(
               socket,
               :error,
               "Setting updated, but the audit record could not be saved."
             )}
        end

      {:error, _reason} ->
        {:noreply,
         socket
         |> assign_setting(key)
         |> put_flash(
           :error,
           dgettext("errors", "Could not update this setting. Please try again.")
         )}
    end
  end

  defp public_read_kind("skills"), do: :skills
  defp public_read_kind("plugins"), do: :plugins
  defp public_read_kind("marketplace"), do: :marketplace

  defp assign_public_reads(socket) do
    assign(socket,
      public_read_skills: Settings.get(PublicRead.key(:skills)) == true,
      public_read_plugins: Settings.get(PublicRead.key(:plugins)) == true,
      public_read_marketplace: Settings.get(PublicRead.key(:marketplace)) == true
    )
  end

  defp assign_accounts(socket) do
    assign(socket,
      registration_open: Settings.get("auth.registration.open"),
      mail_from: Settings.get("auth.mail.from"),
      mail_credential: Settings.get("auth.mail.postmark_credential"),
      mail_proxy_id: OutboundProxies.binding_id(Notifications.proxy_binding_key()),
      mail_credentials: Notifications.credential_names()
    )
  end

  defp save_account_setting("auth.mail.postmark_credential" = key, value, %{
         "outbound_proxy_id" => id
       }) do
    Settings.set_with_proxy_bindings([{key, value}], %{Notifications.proxy_binding_key() => id})
  end

  defp save_account_setting(key, value, _params), do: Settings.set(key, value)

  defp account_value("auth.registration.open", value) when value in ["true", "false"],
    do: {:ok, value == "true"}

  defp account_value("auth.mail.from", ""), do: {:ok, nil}

  defp account_value("auth.mail.from", address) do
    if byte_size(address) <= 254 and Regex.match?(~r/\A[^\s@]+@[^\s@]+\z/, address),
      do: {:ok, address},
      else: :error
  end

  defp account_value("auth.mail.postmark_credential", ""), do: {:ok, nil}

  defp account_value("auth.mail.postmark_credential", key) do
    if key in Backplane.Auth.Notifications.credential_names(), do: {:ok, key}, else: :error
  end

  defp account_value(_, _), do: :error

  # Status reads the database, so only connected renders load it.
  defp assign_secrethub(socket) do
    assign(socket,
      secrethub_enabled: Sync.enabled?(),
      secrethub_socket: Settings.get(Sync.socket_key()) || "",
      secrethub_status: if(connected?(socket), do: Sync.status())
    )
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.system_config current_path={@current_path} title={@page_title}>
      <div :if={@live_action == :public_accounts} id="account-config" class="space-y-5">
        <.form for={%{}} phx-change="account-setting" id="registration-policy">
          <input type="hidden" name="config[key]" value="auth.registration.open" />
          <.dm_switch id="registration-open" name="config[value]" checked={@registration_open}
            label={dgettext("admin", "Allow public registration")}
            helper={dgettext("admin", "When disabled, new accounts require an invitation.")} />
        </.form>
        <.form for={%{}} phx-submit="account-setting" id="mail-sender" class="grid items-end gap-3 border-t border-outline-variant pt-5 sm:grid-cols-[minmax(0,1fr)_auto]">
          <input type="hidden" name="config[key]" value="auth.mail.from" />
          <.dm_input type="email" name="config[value]" id="account-mail-from" value={@mail_from}
            label={dgettext("admin", "Verified Postmark sender")} />
          <.dm_btn native_submit variant="primary" size="sm" class="justify-self-start sm:mb-2 sm:w-28" phx-disable-with={dgettext("common", "Saving...")}>
            {dgettext("admin", "Save sender")}
          </.dm_btn>
        </.form>
        <.form for={%{}} phx-submit="account-setting" id="mail-service" class="grid items-end gap-3 border-t border-outline-variant pt-5 sm:grid-cols-[minmax(0,1fr)_auto]">
          <input type="hidden" name="config[key]" value="auth.mail.postmark_credential" />
          <div class="grid min-w-0 gap-3 xl:grid-cols-2">
            <.dm_select name="config[value]" id="account-mail-credential" value={@mail_credential}
              label={dgettext("admin", "Postmark service credential")}
              options={[{"", dgettext("admin", "Disabled")} | Enum.map(@mail_credentials, &{&1, &1})]} />
            <.outbound_proxy_select name="config[outbound_proxy_id]" id="account-mail-proxy" value={@mail_proxy_id}
              label={dgettext("admin", "Postmark outbound proxy")} />
          </div>
          <.dm_btn native_submit variant="primary" size="sm" class="justify-self-start sm:mb-2 sm:w-28" phx-disable-with={dgettext("common", "Saving...")}>
            {dgettext("common", "Save")}
          </.dm_btn>
        </.form>
      </div>

      <div :if={@live_action == :public_reads} id="public-read-config" class="space-y-5">
        <p class="text-on-surface-variant">
          {dgettext("admin", "Turn on a switch to let anyone who can reach the gateway read that surface without a credential. Changes are saved immediately. Creating or changing skills and plugins still requires authentication.")}
        </p>
        <.form id="public-read-skills-form" for={%{}} phx-change="set-public-read">
          <input type="hidden" name="public_read[surface]" value="skills" />
          <.dm_switch
            id="public-read-skills"
            name="public_read[enabled]"
            label={dgettext("admin", "Skills")}
            checked={@public_read_skills}
            helper={dgettext("admin", "Allow anonymous Skill Protocol reads.")}
          />
        </.form>
        <.form id="public-read-plugins-form" for={%{}} phx-change="set-public-read">
          <input type="hidden" name="public_read[surface]" value="plugins" />
          <.dm_switch
            id="public-read-plugins"
            name="public_read[enabled]"
            label={dgettext("admin", "Plugins")}
            checked={@public_read_plugins}
            helper={dgettext("admin", "Allow anonymous plugin registry reads.")}
          />
        </.form>
        <.form id="public-read-marketplace-form" for={%{}} phx-change="set-public-read">
          <input type="hidden" name="public_read[surface]" value="marketplace" />
          <.dm_switch
            id="public-read-marketplace"
            name="public_read[enabled]"
            label={dgettext("admin", "Marketplace")}
            checked={@public_read_marketplace}
            helper={dgettext("admin", "Allow anonymous reads of the published marketplace, including its Git repository.")}
          />
        </.form>
      </div>

      <div :if={@live_action == :mcp_tool_names} id="mcp-tool-names-config" class="space-y-4">
        <.form
          id="mcp-compatibility-form"
          for={%{}}
          phx-change="set-mcp-compatibility"
          phx-submit="set-mcp-compatibility"
        >
          <.dm_switch
            id="mcp-compatibility-enabled"
            name="mcp[enabled]"
            label={dgettext("admin", "Compatibility mode")}
            checked={@mcp_compatibility_enabled}
            helper={dgettext("admin", "Use double underscores for clients that reject colons. Changes are saved immediately.")}
          />
        </.form>
        <p class="text-sm text-on-surface-variant">
          <code>memory::search</code> → <code>memory__search</code>
        </p>
        <p class="text-on-surface-variant">
          {dgettext("admin", "The gateway and named endpoints update immediately. Host Agents update on their next configuration sync. Refresh the tool list or reconnect your MCP client to see the new names.")}
        </p>
      </div>

      <div :if={@live_action == :api_usage} id="api-fetching-config" class="space-y-4">
        <.form
          id="api-fetching-config-form"
          for={%{}}
          phx-change="set-fetching"
          phx-submit="set-fetching"
        >
          <.dm_switch
            id="api-information-fetching"
            name="config[enabled]"
            label={dgettext("admin", "API information fetching")}
            checked={@fetching_enabled}
            helper={dgettext("admin", "Enabled by default. Changes are saved immediately.")}
          />
        </.form>

        <.dm_badge id="api-fetching-status" variant={if @fetching_enabled, do: "success", else: "warning"}>
          {if @fetching_enabled, do: dgettext("admin", "Fetching enabled"), else: dgettext("admin", "Fetching disabled")}
        </.dm_badge>

        <p class="text-on-surface-variant">
          {dgettext("admin", "This global switch controls automatic and manual API information fetching. Disabling cancels in-flight requests and preserves cached successful snapshots. Re-enabling refreshes active accounts.")}
        </p>
        <p class="text-on-surface-variant">
          {dgettext("admin", "Subscription Plan Usage is independent and unaffected. The per-account active flags still apply; enabling this switch does not resume paused accounts.")}
        </p>

        <div class="flex flex-wrap gap-4">
          <.dm_link navigate="/system/monitor/api-usage">{dgettext("admin", "Configure API accounts")}</.dm_link>
          <.dm_link navigate="/dashboard/usage/api">{dgettext("admin", "View API Usage dashboard")}</.dm_link>
        </div>
      </div>

      <div :if={@live_action == :secrethub} id="secrethub-sync-config" class="space-y-4 [overflow-wrap:anywhere]">
        <.form id="secrethub-sync-form" for={%{}} phx-change="set-secrethub" phx-submit="set-secrethub">
          <.dm_switch
            id="secrethub-sync-enabled"
            name="secrethub[enabled]"
            label="Publish API keys to SecretHub"
            checked={@secrethub_enabled}
            helper="Disabled by default. Changes are saved immediately."
          />
        </.form>

        <.form id="secrethub-socket-form" for={%{}} phx-submit="save-secrethub-socket" class="grid items-end gap-3 sm:grid-cols-[minmax(0,1fr)_auto]">
          <.dm_input
            id="secrethub-socket-path"
            name="secrethub[socket_path]"
            label="SecretHub Agent socket"
            value={@secrethub_socket}
            placeholder="Default: $SECRET_HUB_AGENT_SOCKET_PATH or /var/run/secrethub/agent.sock"
          />
          <.dm_btn native_submit variant="primary" size="sm" class="justify-self-start sm:mb-2 sm:w-28" phx-disable-with={dgettext("common", "Saving...")}>
            {dgettext("admin", "Save socket")}
          </.dm_btn>
        </.form>

        <div :if={@secrethub_status} id="secrethub-sync-status" class="space-y-2">
          <div class="flex flex-wrap gap-2">
            <.dm_badge variant={if @secrethub_enabled, do: "success", else: "warning"}>
              {if @secrethub_enabled, do: "Sync enabled", else: "Sync disabled"}
            </.dm_badge>
            <.dm_badge variant="info">{@secrethub_status.published} published</.dm_badge>
            <.dm_badge :if={@secrethub_status.failing > 0} variant="error">
              {@secrethub_status.failing} failing
            </.dm_badge>
          </div>
          <p :if={@secrethub_status.last_synced_at} class="text-on-surface-variant">
            Last published {Calendar.strftime(@secrethub_status.last_synced_at, "%Y-%m-%d %H:%M:%S UTC")}
          </p>
          <ul :if={@secrethub_status.errors != []} id="secrethub-sync-errors" class="list-disc pl-5">
            <li :for={error <- @secrethub_status.errors}>
              {error.credential_name}: {error.error}
            </li>
          </ul>
        </div>

        <.dm_btn
          id="secrethub-sync-now"
          phx-click="secrethub-sync-now"
          variant="secondary"
          size="sm"
          disabled={not @secrethub_enabled}
        >
          Sync now
        </.dm_btn>

        <p class="text-on-surface-variant">
          API key credentials (not OAuth or imported CLI sessions) are published to
          SecretHub at <code>backplane.&lt;kind&gt;.&lt;name&gt;</code> as <code>api_key</code>
          through the local SecretHub Agent. Saving credentials never depends on SecretHub:
          failures are retried and reconciled every five minutes. Disabling stops
          publication but does not remove published secrets.
        </p>
      </div>
    </Layouts.system_config>
    """
  end
end
