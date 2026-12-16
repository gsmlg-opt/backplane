defmodule Backplane.HostAgent.AgentChannel do
  @moduledoc """
  Host-agent Phoenix channel client callbacks.
  """

  use Phoenix.SocketClient.Channel

  alias Backplane.HostAgent.{
    ApiForwarder,
    ApiRequest,
    ConfigFile,
    PluginInstaller,
    Services,
    SkillActions
  }

  alias Backplane.HostProtocol.Capabilities
  alias Phoenix.SocketClient.Channel.Helpers

  # Rejoining belongs to Worker, which also refreshes the capture channel
  # provider. An unjoined restarted channel is not a live connection.
  def child_spec(args) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [args]}, restart: :temporary}
  end

  @impl true
  def handle_join_reply(:ok, reply, state) do
    format =
      if match?(%{"host_api" => %{"versions" => _}}, state.params), do: "etf_v1", else: "json_v2"

    capabilities =
      case Capabilities.accept(format, reply) do
        {:ok, selection} -> selection
        {:error, _reason} -> %{host_api: nil, skill_bundle: nil}
      end

    {:noreply, put_in(state.hooks[:capabilities], capabilities)}
  end

  def handle_join_reply(_status, _reply, state), do: {:noreply, state}

  @impl true
  def handle_message(event, _payload, state) when event in ["phx_error", "phx_close"],
    do: {:stop, :normal, state}

  def handle_message("reload_mcp", _payload, %{topic: "host_agent:" <> _, caller: worker} = state)
      when is_pid(worker) do
    send(worker, {:reload_mcp, self()})
    {:noreply, state}
  end

  def handle_message("plugin_call", payload, state) when is_map(payload) do
    Helpers.handle_push_cast(
      {"plugin_call_result", wire_plugin_result(payload)},
      state
    )
  end

  def handle_message(
        "skill_action_request",
        %{"call_id" => id, "operation" => op} = request,
        %{topic: "host_agent:" <> _, caller: worker} = state
      )
      when is_binary(id) and byte_size(id) == 36 and op in ["refresh", "sync", "reset"] do
    if is_pid(worker) and Process.alive?(worker) do
      # The join caller owns this connection. It needs this channel to process
      # the desired-state, bundle and inventory pushes while the action runs.
      control = if op == "reset", do: {:reset, request["revision"]}, else: op
      send(worker, {:skill_control, self(), id, control})
      {:noreply, state}
    else
      Helpers.handle_push_cast(
        {"skill_action_result", %{"call_id" => id, "ok" => false, "error" => "unavailable"}},
        state
      )
    end
  end

  def handle_message(
        "skill_action_request",
        %{"call_id" => id} = request,
        %{topic: "host_agent:" <> _} = state
      )
      when is_binary(id) and byte_size(id) == 36 do
    {actions, state} = skill_actions(state)
    GenServer.cast(actions, {:request, request})
    {:noreply, state}
  end

  def handle_message("config_file_request", %{"call_id" => id} = request, state)
      when is_binary(id) and byte_size(id) == 36 do
    response =
      case config_file_request(request, state) do
        {:ok, file} -> %{"call_id" => id, "ok" => true, "result" => file}
        {:error, code} -> %{"call_id" => id, "ok" => false, "error" => Atom.to_string(code)}
      end

    Helpers.handle_push_cast({"config_file_result", response}, state)
  end

  def handle_message("api_services", payload, state) when is_map(payload) do
    with protocol when is_binary(protocol) <- host_api_protocol(state),
         {:ok, forwarder, state} <- api_forwarder(state, protocol) do
      case ApiForwarder.configure(forwarder, payload) do
        :ok ->
          registrations =
            payload["services"]
            |> Enum.reject(&(&1["enabled"] == false))
            |> Enum.map(&Map.take(&1, ["id", "revision"]))

          Helpers.handle_push_cast(
            {"api_services_registered", %{"protocol" => protocol, "services" => registrations}},
            state
          )

        {:error, _reason} ->
          {:noreply, state}
      end
    else
      _ -> {:noreply, state}
    end
  end

  def handle_message("api_request", payload, state) when is_map(payload) do
    result =
      with {:ok, forwarder} <- current_api_forwarder(state) do
        ApiForwarder.request(forwarder, payload)
      end

    case result do
      :ok ->
        {:noreply, state}

      {:error, reason} ->
        case host_api_protocol(state) do
          nil ->
            {:noreply, state}

          protocol ->
            error = %{
              "request_id" => payload["request_id"],
              "type" => "error",
              "code" => Atom.to_string(reason)
            }

            Helpers.handle_push_cast(
              {"api_response", ApiRequest.wire_response(protocol, error)},
              state
            )
        end
    end
  end

  def handle_message("api_cancel", %{"request_id" => id}, state) do
    with {:ok, forwarder} <- current_api_forwarder(state) do
      ApiForwarder.cancel(forwarder, id)
    end

    {:noreply, state}
  end

  def handle_message(_event, _payload, state), do: {:noreply, state}

  @impl true
  def handle_info({SkillActions, :report, entries}, %{topic: "host_agent:" <> _} = state) do
    {actions, state} = skill_actions(state)
    GenServer.cast(actions, {:report, entries})
    {:noreply, state}
  end

  def handle_info(message, state), do: super(message, state)

  defp skill_actions(state) do
    pid = state.hooks[:skill_actions]

    if is_pid(pid) and Process.alive?(pid) do
      {pid, state}
    else
      "host_agent:" <> host_id = state.topic
      {:ok, actions} = SkillActions.start(self(), host_id)
      {actions, put_in(state.hooks[:skill_actions], actions)}
    end
  end

  defp wire_plugin_result(payload) do
    case Backplane.HostProtocol.DTO.project(plugin_call_result(payload, %{channel: self()})) do
      {:ok, result} -> result
      {:error, reason} -> plugin_call_error(payload["call_id"], Atom.to_string(reason))
    end
  end

  def plugin_call_result(payload), do: plugin_call_result(payload, %{})

  def plugin_call_result(%{"call_id" => call_id, "name" => name, "arguments" => args}, ctx)
      when is_binary(call_id) and is_binary(name) and is_map(args) do
    case call_plugin_tool(name, args, ctx) do
      {:ok, result} -> %{"call_id" => call_id, "ok" => true, "result" => result}
      {:error, reason} -> plugin_call_error(call_id, reason)
    end
  end

  def plugin_call_result(payload, _ctx) when is_map(payload) do
    plugin_call_error(payload["call_id"], "invalid plugin call")
  end

  defp call_plugin_tool("host_agent::browse_plugin_directories", args, _ctx),
    do: PluginInstaller.browse_directories(args["directory"])

  defp call_plugin_tool("host_agent::install_plugin_in_directory", args, _ctx),
    do: PluginInstaller.install_in_directory(args["plugin"], args["runtime"], args["directory"])

  defp call_plugin_tool(name, args, ctx) do
    case Services.resolve(name) do
      {:ok, service, bare} -> service.call(bare, args, ctx)
      :error -> {:error, {:unknown_tool, name}}
    end
  end

  defp config_file_request(request, %{sup_pid: socket, topic: "host_agent:" <> id}) do
    case Phoenix.SocketClient.get_state(socket, :config_file_source) do
      %{host_id: ^id} = source -> access_config_file(request, source)
      _ -> {:error, :unavailable}
    end
  end

  defp access_config_file(%{"operation" => "read"}, source), do: ConfigFile.read(source)

  defp access_config_file(
         %{"operation" => "write", "revision" => revision, "content" => content},
         source
       )
       when is_binary(revision) and byte_size(revision) in 1..128 and is_binary(content) and
              byte_size(content) <= 65_536,
       do: ConfigFile.write(source, revision, content)

  defp access_config_file(_request, _source), do: {:error, :invalid_config}

  defp plugin_call_error(call_id, reason) do
    %{"call_id" => call_id, "ok" => false, "error" => format_error(reason)}
  end

  defp current_api_forwarder(state) do
    case get_in(state.hooks, [:host_api_forwarder]) do
      pid when is_pid(pid) ->
        if Process.alive?(pid), do: {:ok, pid}, else: {:error, :service_unavailable}

      nil ->
        {:error, :service_unavailable}
    end
  end

  defp host_api_protocol(state), do: get_in(state.hooks, [:capabilities, :host_api])

  defp api_forwarder(state, protocol) do
    case current_api_forwarder(state) do
      {:ok, pid} ->
        {:ok, pid, state}

      {:error, :service_unavailable} ->
        with {:ok, pid} <- ApiForwarder.start(self(), protocol) do
          {:ok, pid, put_in(state.hooks[:host_api_forwarder], pid)}
        end
    end
  end

  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason), do: inspect(reason)
end
