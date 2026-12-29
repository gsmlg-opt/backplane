defmodule Backplane.Api.HostAgentChannel do
  use Phoenix.Channel, log_join: false, log_handle_in: false

  require Logger
  import Ecto.Query

  alias Backplane.HostProtocol.{Capabilities, DTO}
  alias Backplane.AgentTraces
  alias Backplane.Clients
  alias Backplane.Diagnostics.Events, as: DiagnosticEvents
  alias Backplane.DiagnosticsClient.Receipt, as: DiagnosticReceipt
  alias Backplane.Memory.{Config, Records}
  alias Backplane.MCP.{Dispatch, HostAgentProxy}
  alias Backplane.PubSubBroadcaster
  alias Backplane.Registry.ToolRegistry
  alias Backplane.Skills.{AgentManage, AgentMcpServers, DesiredState, Hosts, SyncStatuses}
  alias Backplane.Transport.McpHandler

  @max_memory_event_batch_size 100
  @max_memory_event_payload_bytes 512 * 1024
  @default_host_agent_scopes ~w(host_agent.capture host_agent.recall host_agent.import)
  @diagnostics_scope "host_agent.diagnostics.write"

  @impl true
  def join("host_agent:" <> host_id, payload, socket) do
    with true <- socket.assigns.host.id == host_id,
         true <- active_token?(socket),
         metadata = Map.get(socket.assigns, :connection_metadata, %{}),
         supported = match?(%{"config_file" => %{"protocol" => "config_file.v1"}}, payload),
         :ok <-
           AgentManage.register_connection(
             socket.assigns.host,
             socket.assigns.auth_token,
             self(),
             Map.merge(metadata, %{
               config_file_supported: supported,
               skill_actions_supported: match?(%{"skill_actions" => true}, payload),
               skill_controls_supported: match?(%{"skill_controls" => true}, payload)
             })
           ) do
      PubSubBroadcaster.subscribe(PubSubBroadcaster.mcp_notifications_topic())
      AgentMcpServers.subscribe_reload(host_id)

      format =
        if socket.serializer == Backplane.Api.HostETFSerializer, do: "etf_v1", else: "json_v2"

      selected = Capabilities.select(format, payload)

      socket =
        socket
        |> assign(:host_api_protocol, selected.host_api)
        |> assign(:skill_bundle_protocol, selected.skill_bundle)
        |> Backplane.Api.HostApiChannel.join(payload)

      {:ok, Capabilities.reply(format, selected), socket}
    else
      false -> {:error, %{reason: "unauthorized"}}
      {:error, :not_started} -> {:error, %{reason: "registry_unavailable"}}
      {:error, reason} -> {:error, %{reason: format_memory_error(reason)}}
    end
  end

  @impl true
  def handle_in("heartbeat", payload, socket) when is_map(payload) do
    payload =
      if Map.has_key?(payload, "diagnostics") and not diagnostics_authorized?(socket),
        do: Map.delete(payload, "diagnostics"),
        else: payload

    case AgentManage.update_runtime(socket.assigns.host.id, payload, self()) do
      :ok -> {:reply, {:ok, %{"ok" => true}}, socket}
      {:error, :not_connected} -> {:reply, {:error, %{"reason" => "not_connected"}}, socket}
      {:error, _reason} -> invalid_payload(socket)
    end
  end

  def handle_in("heartbeat", _payload, socket) do
    invalid_payload(socket)
  end

  def handle_in("config_report", payload, socket) when is_map(payload) do
    case AgentManage.report_config(socket.assigns.host.id, payload) do
      :ok ->
        policy = %{
          "protocol" => "capture_policy.v1",
          "batch_size" => Config.host_batch_max_events(),
          "batch_bytes" => Config.host_batch_max_bytes(),
          "spool_max_bytes" => Config.host_spool_max_bytes(),
          "spool_max_age_days" => Config.host_spool_max_age_days()
        }

        {:reply, {:ok, %{"ok" => true, "capture_policy" => policy}}, socket}

      {:error, _reason} ->
        invalid_payload(socket)
    end
  end

  def handle_in("config_report", _payload, socket) do
    invalid_payload(socket)
  end

  def handle_in("skill_inventory", payload, socket) do
    if active_token?(socket) do
      case AgentManage.report_skill_inventory(socket.assigns.host.id, payload, self()) do
        :ok -> {:reply, {:ok, %{"ok" => true}}, socket}
        {:error, :not_connected} -> {:reply, {:error, %{"reason" => "not_connected"}}, socket}
        {:error, _reason} -> invalid_payload(socket)
      end
    else
      {:reply, {:error, %{"reason" => "unauthorized"}}, socket}
    end
  end

  def handle_in("api_services_registered", payload, socket) do
    Backplane.Api.HostApiChannel.registered(socket, payload, active_token?(socket))
  end

  def handle_in("api_response", payload, socket) do
    Backplane.Api.HostApiChannel.response(socket, payload, active_token?(socket))
  end

  def handle_in("get_desired", payload, socket) do
    with true <- active_token?(socket),
         %Backplane.Skills.Host{} = host <- Hosts.get_host(socket.assigns.host.id) do
      {:ok, desired_state} = DesiredState.for_host(host)

      case deployment_directories(desired_state, host, payload) do
        {:ok, desired} ->
          dto_reply(desired, socket)

        :unsupported ->
          {:reply, {:error, %{"reason" => "skill_directories_unsupported"}}, socket}
      end
    else
      _ -> {:reply, {:error, %{"reason" => "unauthorized"}}, socket}
    end
  end

  def handle_in("get_skill_bundle", payload, socket) when is_map(payload) do
    slug_or_id = payload["id"] || payload["slug"]
    chunk_index = payload["chunk_index"] || 0
    chunk_size = payload["chunk_size"] || 49_152

    cond do
      not active_token?(socket) ->
        {:reply, {:error, %{"reason" => "unauthorized"}}, socket}

      is_nil(socket.assigns.skill_bundle_protocol) ->
        {:reply, {:error, %{"reason" => "unsupported_protocol"}}, socket}

      is_binary(slug_or_id) and is_integer(chunk_index) and chunk_index >= 0 and
          chunk_size in 1..65_536 ->
        case AgentManage.skill_bundle_chunk(
               socket.assigns.host.id,
               slug_or_id,
               chunk_index,
               chunk_size,
               payload["checksum"],
               socket.assigns.skill_bundle_protocol
             ) do
          {:ok, chunk} ->
            {:reply, {:ok, %{"ok" => true, "result" => chunk}}, socket}

          {:error, reason} ->
            {:reply, {:ok, %{"ok" => false, "error" => format_memory_error(reason)}}, socket}
        end

      true ->
        invalid_payload(socket)
    end
  end

  def handle_in("get_skill_bundle", _payload, socket) do
    invalid_payload(socket)
  end

  def handle_in("sync_started", payload, socket) when is_map(payload) do
    {:reply, {:ok, %{"ok" => true}}, socket}
  end

  def handle_in("sync_started", _payload, socket) do
    invalid_payload(socket)
  end

  def handle_in("sync_result", payload, socket) when is_map(payload) do
    case SyncStatuses.record_sync_result(socket.assigns.host, payload) do
      {:ok, _statuses} ->
        AgentManage.record_sync(socket.assigns.host.id, payload)
        {:reply, {:ok, %{"ok" => true}}, socket}

      {:error, _reason} ->
        invalid_payload(socket)
    end
  end

  def handle_in("sync_result", _payload, socket) do
    invalid_payload(socket)
  end

  def handle_in("sync_error", payload, socket) when is_map(payload) do
    {:reply, {:ok, Map.put(payload, "ok", true)}, socket}
  end

  def handle_in("sync_error", _payload, socket) do
    invalid_payload(socket)
  end

  def handle_in(event, %{"call_id" => id} = payload, socket)
      when event in ["config_file_result", "skill_action_result"] and is_binary(id) and
             byte_size(id) == 36 do
    complete =
      if event == "skill_action_result",
        do: &AgentManage.complete_skill_action/3,
        else: &AgentManage.complete_config_file/3

    host_id = socket.assigns.host.id

    if active_token?(socket) do
      case complete.(host_id, id, payload) do
        :ok -> {:reply, {:ok, %{"ok" => true}}, socket}
        {:error, _} -> invalid_payload(socket)
      end
    else
      complete.(host_id, id, %{"ok" => false, "error" => "unauthorized"})
      {:reply, {:error, %{"reason" => "unauthorized"}}, socket}
    end
  end

  def handle_in("plugin_call_result", %{"call_id" => call_id} = payload, socket)
      when is_binary(call_id) do
    case AgentManage.complete_plugin_call(socket.assigns.host.id, call_id, payload) do
      :ok -> {:reply, {:ok, %{"ok" => true}}, socket}
      {:error, _reason} -> invalid_payload(socket)
    end
  end

  def handle_in("plugin_call_result", _payload, socket) do
    invalid_payload(socket)
  end

  def handle_in("trace_sync", %{"protocol" => "host_trace.v1", "items" => items}, socket)
      when is_list(items) do
    ack_items =
      socket.assigns.host.id
      |> AgentTraces.ingest(items)
      |> Enum.map(&trace_sync_ack_item/1)

    {:reply, {:ok, %{"ok" => true, "result" => %{"items" => ack_items}}}, socket}
  end

  def handle_in("trace_sync", _payload, socket) do
    invalid_payload(socket)
  end

  def handle_in("diagnostics_capabilities", _payload, socket) do
    if diagnostics_authorized?(socket) do
      capabilities =
        Map.put(DiagnosticReceipt.limits(), "protocol", DiagnosticReceipt.protocol(:remote))

      {:reply, {:ok, capabilities}, socket}
    else
      diagnostics_error(socket, :unauthorized, false)
    end
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] ->
      diagnostics_error(socket, :persistence_unavailable, true)
  end

  def handle_in("diagnostics_sync", payload, socket) do
    with true <- diagnostics_authorized?(socket),
         {:ok, batch_id, items} <- DiagnosticReceipt.validate_batch(payload, :remote),
         {:ok, _bytes} <- DiagnosticReceipt.encode_batch(payload) do
      response = DiagnosticEvents.ingest(socket.assigns.host.id, batch_id, items)
      {:reply, {:ok, response}, socket}
    else
      false -> diagnostics_error(socket, :unauthorized, false)
      {:error, reason} -> diagnostics_error(socket, reason, false)
    end
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] ->
      diagnostics_error(socket, :persistence_unavailable, true)
  end

  def handle_in(
        "diagnostics_seal_epoch",
        %{"source_id" => source, "producer_epoch" => epoch},
        socket
      ) do
    if diagnostics_authorized?(socket) do
      case DiagnosticEvents.seal_epoch(socket.assigns.host.id, source, epoch) do
        {:ok, _} ->
          {:reply,
           {:ok, %{"status" => "sealed", "source_id" => source, "producer_epoch" => epoch}},
           socket}

        {:error, :projection_pending} ->
          diagnostics_error(socket, :projection_pending, true)

        {:error, reason} when is_atom(reason) ->
          diagnostics_error(socket, reason, false)

        {:error, _} ->
          diagnostics_error(socket, :persistence_unavailable, true)
      end
    else
      diagnostics_error(socket, :unauthorized, false)
    end
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] ->
      diagnostics_error(socket, :persistence_unavailable, true)
  end

  # Never dispatch history through MCP forwarding or the session event pipeline.
  def handle_in(event, payload, socket)
      when event in ~w(shell_history_hello shell_history_push shell_history_pull shell_history_search shell_history_agent_search) do
    with true <- active_token?(socket),
         {:ok, reply} <-
           Backplane.Memory.ShellHistory.request(socket.assigns.host.id, event, payload) do
      dto_reply(reply, socket)
    else
      {:error, reason} when reason in [:invalid_payload, :invalid_cursor] ->
        invalid_payload(socket)

      {:error, :busy} ->
        {:reply, {:error, %{"code" => "persistence_unavailable", "retryable" => true}}, socket}

      _ ->
        {:reply, {:error, %{"code" => "forbidden", "retryable" => false}}, socket}
    end
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] ->
      {:reply, {:error, %{"code" => "persistence_unavailable", "retryable" => true}}, socket}
  end

  def handle_in(event, payload, socket)
      when event in ~w(mcp_tools_list mcp_tool_call memory_events memory_pull) do
    if active_token?(socket) do
      handle_memory_in(event, payload, socket)
    else
      {:reply, {:error, %{"code" => "unauthorized", "retryable" => false}}, socket}
    end
  end

  def handle_in(_event, _payload, socket) do
    {:reply, {:error, %{"code" => "unsupported_protocol", "retryable" => false}}, socket}
  end

  defp handle_memory_in("mcp_tools_list", payload, socket) when is_map(payload) do
    sources = socket.assigns.host.id |> Hosts.get_host() |> HostAgentProxy.allowed_sources()
    auth = host_memory_auth(socket.assigns.host, host_agent_scopes())

    tools =
      ToolRegistry.list_all()
      |> Enum.reject(&Backplane.Services.Diagnostics.tool?(&1.name))
      |> Enum.filter(fn tool ->
        Clients.scope_matches?(auth.scopes, tool.name) or HostAgentProxy.allowed?(sources, tool)
      end)
      |> Enum.map(&tool_to_json/1)

    dto_reply(%{"ok" => true, "result" => %{"tools" => tools}}, socket)
  end

  defp handle_memory_in("mcp_tools_list", _payload, socket) do
    invalid_payload(socket)
  end

  defp handle_memory_in("mcp_tool_call", %{"name" => name, "arguments" => args}, socket)
       when is_binary(name) and is_map(args) do
    auth = host_memory_auth(socket.assigns.host, host_agent_scopes())

    if Clients.scope_matches?(auth.scopes, name) do
      reply_memory_tool(McpHandler.dispatch_tool_call(name, args, auth), socket)
    else
      reply_proxied_tool(name, args, auth, socket)
    end
  end

  defp handle_memory_in("mcp_tool_call", _payload, socket) do
    invalid_payload(socket)
  end

  defp handle_memory_in("memory_pull", payload, socket) when is_map(payload) do
    with true <- authorized?("host_agent.recall", host_agent_scopes()),
         {:ok, mode, cursor} <- parse_memory_pull_cursor(payload) do
      limit = if is_integer(payload["limit"]), do: payload["limit"], else: 100

      case memory_pull_page(socket.assigns.host.id, mode, cursor, limit, payload) do
        {:ok, records, next} ->
          dto_reply(%{"records" => Enum.map(records, &pull_record/1), "cursor" => next}, socket)

        {:error, :sync_history_requires_rebase} ->
          {:reply, {:error, %{"code" => "sync_history_requires_rebase", "retryable" => false}},
           socket}

        {:error, :invalid_sync_cursor} ->
          {:reply, {:error, %{"code" => "invalid_cursor", "retryable" => false}}, socket}
      end
    else
      false -> {:reply, {:error, %{"code" => "unauthorized", "retryable" => false}}, socket}
      :error -> {:reply, {:error, %{"code" => "invalid_cursor", "retryable" => false}}, socket}
    end
  end

  defp handle_memory_in("memory_pull", _payload, socket), do: invalid_payload(socket)

  defp handle_memory_in("memory_events", payload, socket) when is_map(payload) do
    case validate_and_authorize_memory_events(payload, socket) do
      :ok ->
        case safe_memory_event_host(socket.assigns.host.id) do
          {:ok, host} ->
            ingest_memory_events(host, socket, payload)

          {:error, :ingest_unavailable} ->
            {:reply, {:error, %{"reason" => "ingest_unavailable"}}, socket}
        end

      {:error, reason} ->
        {:reply, {:error, %{"reason" => reason}}, socket}

      false ->
        {:reply, {:error, %{"reason" => "unauthorized"}}, socket}
    end
  end

  defp handle_memory_in("memory_events", _payload, socket) do
    invalid_payload(socket)
  end

  defp memory_pull_page(host_id, :stable, cursor, limit, _payload) do
    case Records.sync_page(host_id, cursor, limit) do
      {:error, _} = error ->
        error

      records ->
        last = List.last(records)

        next = %{
          "version" => 2,
          "xid" => if(last, do: last.sync_xid, else: cursor.xid),
          "id" => if(last, do: last.id, else: cursor.id)
        }

        {:ok, records, next}
    end
  end

  defp memory_pull_page(host_id, :legacy, cursor, limit, payload) do
    records = Records.changed_since(host_id, cursor, limit)

    next =
      case List.last(records) do
        nil -> payload["cursor"]
        last -> %{"updated_at" => DateTime.to_iso8601(last.updated_at), "id" => last.id}
      end

    {:ok, records, next}
  end

  defp reply_memory_tool(result, socket) do
    case result do
      {:ok, result} ->
        dto_reply(%{"ok" => true, "result" => result}, socket)

      {:error, reason} ->
        {:reply, {:ok, %{"ok" => false, "error" => format_memory_error(reason)}}, socket}
    end
  end

  defp reply_proxied_tool(name, args, auth, socket) do
    sources = socket.assigns.host.id |> Hosts.get_host() |> HostAgentProxy.allowed_sources()

    if HostAgentProxy.allowed?(sources, ToolRegistry.lookup(name)) do
      auth = %{auth | scopes: [name]}
      context = %{auth: auth, scopes: auth.scopes, protocol_version: "2025-11-25", client: nil}

      case Dispatch.execute("tools/call", %{"name" => name, "arguments" => args}, context) do
        {:ok, result} ->
          dto_reply(%{"ok" => true, "mcp_result" => true, "result" => result}, socket)

        {:error, _code, message} ->
          {:reply, {:ok, %{"ok" => false, "error" => message}}, socket}
      end
    else
      {:reply, {:ok, %{"ok" => false, "error" => "unauthorized"}}, socket}
    end
  end

  defp dto_reply(payload, socket) do
    case DTO.project(payload) do
      {:ok, dto} -> {:reply, {:ok, dto}, socket}
      {:error, reason} -> {:reply, {:error, %{"reason" => Atom.to_string(reason)}}, socket}
    end
  end

  # The host matches a pulled copy to its own pending row by request_key, so
  # pull replies carry it; MCP tool output does not.
  defp pull_record(record),
    do: record |> Records.to_map() |> Map.put("request_key", record.request_key)

  @impl true
  def handle_info(event, socket) when event in [:host_api_services, :host_api_services_changed] do
    Backplane.Api.HostApiChannel.inventory(socket, active_token?(socket))
  end

  def handle_info({:host_api_request, id, payload}, socket) do
    Backplane.Api.HostApiChannel.request(socket, id, payload, active_token?(socket))
  end

  def handle_info({:host_api_ack, reference, result}, socket) do
    Backplane.Api.HostApiChannel.ack(socket, reference, result, active_token?(socket))
  end

  def handle_info({:host_api_cancel, id}, socket) do
    Backplane.Api.HostApiChannel.cancel(socket, id)
  end

  def handle_info(:reload_mcp, socket) do
    if active_token?(socket), do: push(socket, "reload_mcp", %{})
    {:noreply, socket}
  end

  def handle_info({:mcp_notification, notification}, socket) do
    if active_token?(socket) do
      case DTO.project(notification) do
        {:ok, dto} -> push(socket, "mcp_notification", dto)
        {:error, reason} -> Logger.warning("Host MCP notification rejected: #{reason}")
      end
    end

    {:noreply, socket}
  end

  def handle_info({:agent_push, event, payload}, socket)
      when event in ["config_file_request", "skill_action_request"] do
    {pending?, complete} =
      if event == "skill_action_request" do
        {&AgentManage.skill_action_pending?/2, &AgentManage.complete_skill_action/3}
      else
        {&AgentManage.config_file_pending?/2, &AgentManage.complete_config_file/3}
      end

    host_id = socket.assigns.host.id
    call_id = payload["call_id"]

    if active_token?(socket) and pending?.(host_id, call_id) do
      push(socket, event, payload)
    else
      complete.(host_id, call_id, %{
        "ok" => false,
        "error" => "unauthorized"
      })
    end

    {:noreply, socket}
  end

  def handle_info({:agent_push, event, payload}, socket) do
    if active_token?(socket), do: push(socket, event, payload)
    {:noreply, socket}
  end

  def handle_info(:disconnect, socket) do
    {:stop, :normal, socket}
  end

  defp deployment_directories(desired, _host, %{"skill_directories" => true}), do: {:ok, desired}

  # Legacy agents use their local target unless an operator configured a directory.
  defp deployment_directories(%{skill_directories: [path]} = desired, host, _payload) do
    desired = Map.delete(desired, :skill_directories)
    selection = host.skill_selection || %{}

    if Map.has_key?(selection, "directories") or
         (is_binary(selection["directory"]) and selection["directory"] != ""),
       do: {:ok, Map.put(desired, :skill_directory, path)},
       else: {:ok, desired}
  end

  defp deployment_directories(_desired, _host, _payload), do: :unsupported

  defp active_token?(socket) do
    host = socket.assigns.host.id
    token = socket.assigns.auth_token.id

    Backplane.Repo.exists?(
      from a in Backplane.Skills.HostAgentToken,
        join: t in Backplane.Skills.HostAuthToken,
        on: t.id == a.auth_token_id,
        where: a.host_id == ^host and t.id == ^token
    )
  end

  defp diagnostics_authorized?(socket) do
    allowed =
      @diagnostics_scope in host_agent_scopes() or
        Backplane.Settings.get("diagnostics.host_write.enabled") == true

    allowed and active_token?(socket)
  end

  defp diagnostics_error(socket, reason, retryable) do
    {:reply, {:error, %{"code" => Atom.to_string(reason), "retryable" => retryable}}, socket}
  end

  defp host_memory_auth(host, host_agent_scopes) do
    memory_scopes =
      []
      |> maybe_add_memory_scope(host_agent_scopes, "host_agent.recall", "memory.read")
      |> maybe_add_memory_scope(host_agent_scopes, "host_agent.import", "memory.write")

    %{
      kind: :client_token,
      client_id: host.id,
      scopes: memory_scopes,
      subject: host.id,
      principal_metadata: %{"host_id" => host.id}
    }
  end

  defp maybe_add_memory_scope(memory_scopes, host_agent_scopes, permission, memory_scope) do
    if authorized?(permission, host_agent_scopes),
      do: [memory_scope | memory_scopes],
      else: memory_scopes
  end

  defp host_agent_scopes do
    Application.get_env(:backplane_api, :host_agent_scopes, @default_host_agent_scopes)
  end

  defp authorized?(permission, scopes),
    do: is_list(scopes) and (permission in scopes or "*" in scopes)

  defp parse_memory_pull_cursor(%{"protocol" => "memory_records.v2"} = payload) do
    case payload["cursor"] do
      %{"version" => 2, "xid" => xid, "id" => id}
      when is_integer(xid) and xid >= 0 and xid <= 9_223_372_036_854_775_807 ->
        case Ecto.UUID.cast(id) do
          {:ok, uuid} -> {:ok, :stable, %{xid: xid, id: uuid}}
          _ -> :error
        end

      %{"version" => _} ->
        :error

      cursor ->
        # The first pull after upgrading replays this host's records once. Old
        # gateways ignore the protocol hint and still receive their old cursor.
        case parse_pull_cursor(cursor) do
          {:ok, _} ->
            {:ok, :stable, %{xid: 0, id: "00000000-0000-0000-0000-000000000000"}}

          _ ->
            :error
        end
    end
  end

  defp parse_memory_pull_cursor(payload) do
    case parse_pull_cursor(payload["cursor"]) do
      {:ok, cursor} -> {:ok, :legacy, cursor}
      _ -> :error
    end
  end

  defp parse_pull_cursor(nil), do: {:ok, nil}

  defp parse_pull_cursor(%{"updated_at" => at, "id" => id})
       when is_binary(at) and is_binary(id) do
    with {:ok, dt, _} <- DateTime.from_iso8601(at),
         {:ok, uuid} <- Ecto.UUID.cast(id) do
      {:ok, %{updated_at: dt, id: uuid}}
    else
      _ -> :error
    end
  end

  defp parse_pull_cursor(_), do: :error

  defp validate_memory_events_payload(
         %{
           "protocol" => "host_events.v1",
           "batch_id" => batch_id,
           "host_id" => host_id,
           "events" => events
         } = payload,
         socket
       )
       when is_binary(batch_id) and is_binary(host_id) do
    cond do
      String.trim(batch_id) == "" or String.trim(host_id) == "" ->
        {:error, "invalid_payload"}

      not proper_list?(events) ->
        {:error, "invalid_payload"}

      host_id != socket.assigns.host.id ->
        {:error, "host_mismatch"}

      length(events) > @max_memory_event_batch_size ->
        {:error, "batch_too_large"}

      true ->
        validate_encoded_payload(payload)
    end
  end

  defp validate_memory_events_payload(_payload, _socket), do: {:error, "invalid_payload"}

  defp validate_and_authorize_memory_events(payload, socket) do
    case validate_memory_events_payload(payload, socket) do
      :ok -> if(authorized_memory_events?(payload), do: :ok, else: false)
      {:error, _reason} = error -> error
    end
  end

  defp authorized_memory_events?(%{"events" => events}) when is_list(events),
    do: authorized?("host_agent.capture", host_agent_scopes())

  defp authorized_memory_events?(_payload), do: false

  defp validate_encoded_payload(payload) do
    validate_encoded_payload(payload, @max_memory_event_payload_bytes)
  end

  defp validate_encoded_payload(payload, max_bytes) do
    if byte_size(Formata.JSON.encode!(payload)) <= max_bytes,
      do: :ok,
      else: {:error, "payload_too_large"}
  rescue
    _error -> {:error, "invalid_payload"}
  end

  defp proper_list?([]), do: true
  defp proper_list?([_head | tail]), do: proper_list?(tail)
  defp proper_list?(_other), do: false

  defp host_event_ingest_adapter do
    Application.get_env(
      :backplane_api,
      :host_event_ingest_adapter,
      Backplane.Memory.Ingest
    )
  end

  defp safe_memory_event_host(host_id) do
    case Hosts.get_host(host_id) do
      %{id: ^host_id} = host ->
        {:ok, host}

      _missing_or_invalid ->
        unavailable_host_registration(host_id)
    end
  rescue
    error ->
      log_host_event_ingest_failure(host_id, {:host_refresh_exception, error.__struct__})
      {:error, :ingest_unavailable}
  catch
    kind, _reason ->
      log_host_event_ingest_failure(host_id, {:host_refresh_caught, kind})
      {:error, :ingest_unavailable}
  end

  defp unavailable_host_registration(host_id) do
    log_host_event_ingest_failure(host_id, :host_registration_unavailable)
    {:error, :ingest_unavailable}
  end

  defp ingest_memory_events(host, socket, payload) do
    auth_context = %{
      host_id: host.id,
      auth_token_id: socket.assigns.auth_token.id,
      scopes: host_agent_scopes()
    }

    case safe_host_event_ingest(auth_context, payload) do
      {:ok, reply} when is_map(reply) ->
        {:reply, {:ok, reply}, socket}

      {:error, :host_mismatch} ->
        {:reply, {:error, %{"reason" => "host_mismatch"}}, socket}

      {:error, :invalid_batch} ->
        invalid_payload(socket)

      {:error, :ingest_unavailable} ->
        {:reply, {:error, %{"reason" => "ingest_unavailable"}}, socket}
    end
  end

  defp safe_host_event_ingest(auth_context, %{"batch_id" => expected_batch_id} = payload) do
    case host_event_ingest_adapter().ingest_batch(auth_context, payload) do
      {:ok, %{"batch_id" => batch_id, "results" => results} = reply} ->
        if batch_id == expected_batch_id and proper_list?(results) and json_encodable?(reply) do
          {:ok, reply}
        else
          unavailable_host_event_ingest(auth_context.host_id)
        end

      {:error, reason} when reason in [:host_mismatch, :invalid_batch] ->
        {:error, reason}

      _unexpected ->
        unavailable_host_event_ingest(auth_context.host_id)
    end
  rescue
    error ->
      log_host_event_ingest_failure(auth_context.host_id, {:exception, error.__struct__})
      {:error, :ingest_unavailable}
  catch
    kind, _reason ->
      log_host_event_ingest_failure(auth_context.host_id, {:caught, kind})
      {:error, :ingest_unavailable}
  end

  defp log_host_event_ingest_failure(host_id, category) do
    Logger.warning("Host event ingest failed for #{host_id}: #{inspect(category)}")
  end

  defp unavailable_host_event_ingest(host_id) do
    log_host_event_ingest_failure(host_id, :unexpected_reply)
    {:error, :ingest_unavailable}
  end

  defp json_encodable?(value) do
    _encoded = Formata.JSON.encode!(value)
    true
  rescue
    _error -> false
  end

  defp format_memory_error(reason) when is_binary(reason), do: reason
  defp format_memory_error(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_memory_error(reason), do: inspect(reason)

  defp trace_sync_ack_item({seq, :ok}) do
    %{"seq" => seq, "status" => "ok"}
  end

  defp trace_sync_ack_item({seq, {:error, reason}}) do
    %{"seq" => seq, "status" => "error", "error" => format_memory_error(reason)}
  end

  defp tool_to_json(tool) do
    %{
      "name" => tool.name,
      "description" => tool.description,
      "inputSchema" => tool.input_schema
    }
    |> maybe_put("annotations", tool.annotations)
    |> maybe_put("outputSchema", tool.output_schema)
    |> maybe_put("icon", tool.icon)
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp invalid_payload(socket) do
    {:reply, {:error, %{"reason" => "invalid_payload"}}, socket}
  end
end
