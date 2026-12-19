defmodule Backplane.HostAgent.PluginPoller do
  @moduledoc "Opt-in managed plugin reconciliation. A disconnected poll is retried on the next tick."
  use GenServer
  alias Backplane.HostAgent.{AgentPlugins, HTTPBody}
  alias Backplane.PluginProtocol.Client

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    url = Keyword.fetch!(opts, :base_url)
    client_id = Keyword.fetch!(opts, :client_id)
    interval = Keyword.get(opts, :interval_ms, 60_000)

    with %URI{scheme: "https", host: host, userinfo: nil, query: nil, fragment: nil}
         when is_binary(host) and host != "" <- URI.parse(url),
         true <- is_binary(client_id) and client_id != "",
         true <- is_integer(interval) and interval >= 1_000 do
      send(self(), :poll)
      {:ok, %{options: opts, target: "client:" <> client_id, interval: interval}}
    else
      _ -> {:stop, :invalid_managed_plugin_configuration}
    end
  end

  @impl true
  def handle_info(:poll, state) do
    result = poll(state.options, state.target)
    :telemetry.execute([:backplane, :host_agent, :plugin_poll], %{count: 1}, %{result: result})
    Process.send_after(self(), :poll, state.interval)
    {:noreply, state}
  end

  defp poll(opts, target) do
    with token when is_binary(token) and token != "" <-
           System.get_env(Keyword.get(opts, :token_env, "BACKPLANE_PLUGIN_TOKEN")),
         client =
           Client.new(
             base_url: Keyword.fetch!(opts, :base_url),
             auth: token,
             transport: Keyword.get(opts, :transport, &fetch/1)
           ),
         {:ok, reports} <-
           AgentPlugins.reconcile(client, [target: target] ++ Keyword.take(opts, [:root])) do
      if Enum.all?(reports, &successful?/1), do: :ok, else: :partial
    else
      _ -> :unavailable
    end
  rescue
    _ -> :unavailable
  catch
    :exit, _ -> :unavailable
  end

  defp successful?({_, {:ok, %{"status" => status}}})
       when status in ~w(installed disabled absent),
       do: true

  defp successful?(_), do: false

  @doc "Bounded, non-redirecting transport for explicit registry clients."
  def fetch(request) do
    deadline = System.monotonic_time(:millisecond) + 60_000

    opts = [
      method: String.upcase(to_string(request.method)),
      request_mode: :proxy,
      body: request.body,
      headers: request.headers,
      redirect: :manual,
      stream_response: true,
      decode_body: false,
      timeout: 60_000,
      connect_timeout: 10_000,
      read_idle_timeout: 15_000
    ]

    with %HTTP.Response{} = response <- HTTP.Promise.await(HTTP.fetch(request.url, opts), 65_000),
         {:ok, {chunks, _}} <- HTTPBody.reduce(response, deadline, {[], 0}, &collect/2) do
      {:ok, %{status: response.status, body: IO.iodata_to_binary(Enum.reverse(chunks))}}
    else
      _ -> {:error, :registry_unavailable}
    end
  end

  defp collect(chunk, {chunks, size}) when size + byte_size(chunk) <= 33_554_432,
    do: {:cont, {[chunk | chunks], size + byte_size(chunk)}}

  defp collect(_, acc), do: {:halt, acc}
end
