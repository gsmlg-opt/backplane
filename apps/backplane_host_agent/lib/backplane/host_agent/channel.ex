defmodule Backplane.HostAgent.Channel do
  @moduledoc """
  Thin wrapper around phoenix_socket_client for host-agent channel operations.
  """

  alias Backplane.HostAgent.{Config, ETFCodec}
  alias Backplane.HostProtocol.{Capabilities, Limits}

  @doc "Starts the Phoenix socket connection for a host-agent config."
  def start_socket(config) do
    format = Map.get(config, :wire_format, "json_v2")

    with {:ok, url, vsn} <- Config.socket_version(Map.fetch!(config, :socket_url), format) do
      start_socket(config, [url: url, vsn: vsn] ++ codec_options(format))
    end
  end

  defp codec_options("json_v2"), do: []

  defp codec_options("etf_v1") do
    [
      codec: ETFCodec,
      transport_opts: [max_message_size: Limits.max_message_bytes(), compression: false]
    ]
  end

  defp start_socket(config, wire_opts) do
    headers = [{"X-Backplane-Host-Token", Map.fetch!(config, :token)}]

    socket_client_module =
      Application.get_env(:backplane_host_agent, :socket_client_module, Phoenix.SocketClient)

    channel_module =
      Application.get_env(
        :backplane_host_agent,
        :socket_channel_module,
        Backplane.HostAgent.AgentChannel
      )

    identity =
      :crypto.hash(
        :sha256,
        :erlang.term_to_binary({wire_opts, headers, config_file_source(config)})
      )

    opts =
      [
        host_connection_identity: identity,
        headers: headers,
        config_file_source: config_file_source(config),
        # Worker owns reconnect and refreshes all consumers after a fresh join.
        reconnect?: false,
        reconnect_interval: min(Map.get(config, :interval_ms, 60_000), 60_000),
        default_channel_module: channel_module,
        # Connect explicitly below so Worker controls the connection lifecycle.
        auto_connect: false
      ] ++ wire_opts

    with {:ok, socket} <- start_or_reuse_socket(socket_client_module, opts) do
      case ensure_connected(socket_client_module, socket) do
        :ok ->
          {:ok, socket}

        {:error, _} = error ->
          retire_socket(socket)
          error
      end
    end
  end

  defp start_or_reuse_socket(socket_client_module, opts) do
    case socket_client_module.start_link(opts) do
      {:ok, socket} ->
        {:ok, socket}

      {:error, {:already_started, socket}} when is_pid(socket) ->
        if socket_client_module.get_state(socket, :host_connection_identity) ==
             opts[:host_connection_identity],
           do: {:ok, socket},
           else: {:error, :socket_configuration_mismatch}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp ensure_connected(socket_client_module, socket) do
    if function_exported?(socket_client_module, :connected?, 1) and
         socket_client_module.connected?(socket) do
      :ok
    else
      socket_client_module.connect(socket)
    end
  end

  @doc "Joins the host-agent channel for the authenticated host."
  def join(socket, host_id) do
    join(socket, host_id, %{
      memory: Application.get_env(:backplane_host_agent, :memory_config, %{})
    })
  end

  @doc "Joins using the supplied agent configuration for optional capabilities."
  def join(socket, host_id, config) do
    channel_join_module =
      Application.get_env(
        :backplane_host_agent,
        :socket_channel_join_module,
        Phoenix.SocketClient.Channel
      )

    payload =
      Map.merge(join_payload(config), %{
        "skill_actions" => true,
        "skill_controls" => true
      })
      |> Map.merge(Capabilities.offer(Map.get(config, :wire_format, "json_v2")))

    payload =
      case config_file_source(config) do
        %{host_id: ^host_id} -> Map.put(payload, "config_file", %{"protocol" => "config_file.v1"})
        _ -> payload
      end

    channel_join_module.join(socket, "host_agent:#{host_id}", payload)
  end

  # This is socket-local state. Only the capability is advertised to the hub.
  defp config_file_source(%{source_path: path, host_id: id, hub_url: url})
       when is_binary(path) and is_binary(id) and is_binary(url),
       do: %{path: path, host_id: id, hub_url: url}

  defp config_file_source(_config), do: nil

  defp join_payload(%{memory: %{enabled: false}}), do: %{}

  defp join_payload(_config) do
    %{"memory_v2" => %{"extensions" => ["hermes_capture.v1", "openclaw_capture.v1"]}}
  end

  @doc "Pushes an event through the joined host-agent channel."
  def push(channel, event, payload, timeout \\ 5_000) do
    # Reporter DTOs can contain local status enums and time values.
    with {:ok, payload} <- report_dto(event, payload) do
      Phoenix.SocketClient.Channel.push(channel, event, payload, timeout)
    end
  end

  defp report_dto(event, payload) when event in ["config_report", "heartbeat", "sync_result"],
    do: Backplane.HostProtocol.DTO.project(payload)

  defp report_dto(_event, payload), do: {:ok, payload}

  @doc false
  def retire_socket(socket) when is_pid(socket) do
    Process.unlink(socket)

    client =
      Application.get_env(:backplane_host_agent, :socket_client_module, Phoenix.SocketClient)

    try do
      try do
        client.disconnect(socket)

        # disconnect/1 is asynchronous. Let cancellation finish while the parent
        # supervisor can still serve the socket's cleanup calls.
        if function_exported?(client, :connection_info, 1), do: client.connection_info(socket)
      catch
        :exit, _ -> :ok
      end

      retire(socket)
    catch
      :exit, _ -> {:error, :socket_retirement_failed}
    end
  end

  @doc false
  def retire(channel) when is_pid(channel) do
    ref = Process.monitor(channel)

    try do
      GenServer.stop(channel, :normal, 5_000)
    catch
      :exit, {:noproc, _} -> :ok
      :exit, {:timeout, _} -> Process.exit(channel, :kill)
    end

    receive do
      {:DOWN, ^ref, :process, ^channel, _reason} -> :ok
    after
      1_000 ->
        Process.demonitor(ref, [:flush])
        exit(:channel_retirement_timeout)
    end
  end
end
