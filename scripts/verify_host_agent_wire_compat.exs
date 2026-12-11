# Run with MIX_ENV=test from the current or legacy checkout, using two precompiled checkouts.
# mix run --no-start --no-compile --no-deps-check /absolute/path/to/this/script server current /path/to/legacy
# mix run --no-start --no-compile --no-deps-check /absolute/path/to/this/script server legacy /path/to/current
# The server creates its host/token inside a rolled-back SQL sandbox transaction. Peer credentials
# are private input to the child process; only check outcomes are printed.
defmodule HostAgentWireCompat do
  import ExUnit.Assertions

  alias Backplane.Api.Endpoint
  alias Backplane.HostAgent.{Channel, Connector, Worker}
  alias Backplane.Skills.Hosts
  alias Ecto.Adapters.SQL.Sandbox

  defmodule UpgradeRecorder do
    def init(owner), do: owner

    def call(conn, owner) do
      if conn.request_path == "/host-agent/socket/websocket" do
        send(owner, {:compat, {:upgrade, URI.decode_query(conn.query_string)["vsn"]}})
      end

      Endpoint.call(conn, [])
    end
  end

  def channel_event([:phoenix, :channel_joined], _, %{socket: %{topic: "host_agent:" <> _}}, pid),
    do: send(pid, {:compat, :join})

  def channel_event(
        [:phoenix, :channel_handled_in],
        _,
        %{socket: %{topic: "host_agent:" <> _}, event: event},
        pid
      ),
      do: send(pid, {:compat, {:event, event}})

  def channel_event(_, _, _, _), do: :ok

  def server(generation, peer_dir) do
    assert_side(generation)
    assert Application.get_env(:backplane_system, Backplane.Repo)[:pool] == Sandbox
    {:ok, _} = Application.ensure_all_started(:backplane_system)
    # Wait for the application's asynchronous startup settings read before changing pool mode.
    {:ok, %{}} = Backplane.Settings.fetch_many([])
    Sandbox.mode(Backplane.Repo, :manual)
    owner = Sandbox.start_owner!(Backplane.Repo, shared: true)

    try do
      {:ok, _} = Application.ensure_all_started(:backplane_api)

      {:ok, host, _, token} =
        Hosts.create_agent_with_token(%{"name" => "wire-compat-#{Ecto.UUID.generate()}"})

      {:ok, server} =
        Gaoxy.HTTP.start_link(plug: {UpgradeRecorder, self()}, ip: {127, 0, 0, 1}, port: 0)

      %{local: {:ok, {_, port}}} = Gaoxy.info(server, :http)

      :ok =
        :telemetry.attach_many(
          __MODULE__,
          [[:phoenix, :channel_joined], [:phoenix, :channel_handled_in]],
          &__MODULE__.channel_event/4,
          self()
        )

      try do
        peer = if generation == "current", do: "legacy", else: "current"
        test_id = if peer == "legacy", do: "T04", else: "T05"
        run_client(peer_dir, peer, "json", host.id, token, port)
        events = events()
        assert Enum.filter(events, &match?({:upgrade, _}, &1)) == [{:upgrade, "2.0.0"}]
        assert Enum.count(events, &(&1 == :join)) == 1
        assert Enum.count(events, &(&1 == {:event, "get_desired"})) == 1

        IO.puts(
          "#{test_id} #{peer} agent -> #{generation} endpoint: JSON v2 handshake, authenticated join and get_desired passed"
        )

        if peer == "current" do
          run_client(peer_dir, peer, "etf", host.id, token, port)
          assert events() == [{:upgrade, "3.0.0"}]

          IO.puts(
            "T06 current ETF worker -> legacy endpoint: one v3.0.0 attempt, handshake rejection, bounded retry timer, zero channel events"
          )
        end
      after
        :telemetry.detach(__MODULE__)
        Supervisor.stop(server)
      end
    after
      Sandbox.stop_owner(owner)
    end
  end

  defp run_client(dir, generation, mode, host, token, port) do
    env = [
      {"BPH_COMPAT_TOKEN", token},
      {"BPH_COMPAT_HOST", host},
      {"BPH_COMPAT_PORT", Integer.to_string(port)}
    ]

    args = [
      "run",
      "--no-start",
      "--no-compile",
      "--no-deps-check",
      __ENV__.file,
      "client",
      generation,
      mode
    ]

    {output, status} = System.cmd("mix", args, cd: dir, env: env, stderr_to_stdout: true)

    # Forward only the harness's fixed diagnostic enum. Other dependency output can contain
    # connection details and does not belong in a compatibility report.
    for line <- String.split(output, "\n"),
        Regex.match?(~r/^WIRE_CHECK [a-z_]+( [0-9]+)?$/, line),
        do: IO.puts(line)

    assert status == 0, "compatibility peer failed in #{mode} mode"
    assert output =~ "WIRE_CHECK passed"
  end

  def client(generation, mode) do
    assert_side(generation)
    {:ok, _} = Application.ensure_all_started(:backplane_host_agent)
    host = System.fetch_env!("BPH_COMPAT_HOST")
    port = System.fetch_env!("BPH_COMPAT_PORT")
    url = "ws://127.0.0.1:#{port}/host-agent/socket/websocket?host_id=#{host}"

    config = %{
      socket_url: url,
      machine_name: "compat",
      host_id: host,
      hub_url: "http://127.0.0.1:#{port}",
      token: System.fetch_env!("BPH_COMPAT_TOKEN"),
      interval_ms: 60_000,
      http_port: 0,
      memory: %{enabled: false}
    }

    case mode do
      "json" ->
        config =
          if generation == "legacy", do: config, else: Map.put(config, :wire_format, "json_v2")

        case Connector.connect(config) do
          {:ok, connection} ->
            try do
              {:ok, result} = Channel.push(connection.channel, "get_desired", %{})
              assert result["host"]["id"] == host
              assert is_list(result["skills"])
            after
              Channel.retire_socket(connection.socket)
            end

          {:error, _reason} ->
            raise "JSON peer connection failed"
        end

      "etf" ->
        {:ok, worker} =
          Worker.start_link(config: Map.put(config, :wire_format, "etf_v1"), connect?: true)

        try do
          state = :sys.get_state(worker, 10_000)

          case state.last_error do
            {:handshake_rejected, status} when status in 400..499 ->
              IO.puts("WIRE_CHECK handshake_rejected #{status}")

            _ ->
              raise "handshake rejection classification missing"
          end

          assert is_nil(state.channel)
          assert is_nil(state.socket)
          assert :erlang.read_timer(state.connect_retry_ref) in 1..60_000
          Process.sleep(300)
          assert :sys.get_state(worker).connect_retry_ref == state.connect_retry_ref
        after
          GenServer.stop(worker)
        end
    end

    IO.puts("WIRE_CHECK passed")
  end

  defp events(acc \\ []) do
    receive do
      {:compat, item} -> events([item | acc])
    after
      100 -> Enum.reverse(acc)
    end
  end

  defp assert_side(generation) do
    assert Mix.env() == :test
    assert Code.ensure_loaded?(Phoenix.SocketClient.Codec) == (generation == "current")
    assert Code.ensure_loaded?(Backplane.Api.HostETFSerializer) == (generation == "current")
    assert String.starts_with?(to_string(:code.which(Connector)), File.cwd!() <> "/_build/test/")
  end
end

Logger.configure(level: :warning)

case System.argv() do
  ["server", generation, peer_dir] when generation in ["legacy", "current"] ->
    HostAgentWireCompat.server(generation, peer_dir)

  ["client", generation, mode] ->
    HostAgentWireCompat.client(generation, mode)

  _ ->
    raise "expected server GENERATION OTHER_BUILD_DIR"
end
