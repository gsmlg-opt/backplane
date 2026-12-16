defmodule Backplane.HostAgent.TraceSyncer do
  @moduledoc """
  Store-and-forward syncer for host-agent trace JSONL files.
  """

  use GenServer

  require Logger

  alias Backplane.HostAgent.{Channel, MemoryProxy, WireBatch}

  @protocol "host_trace.v1"
  @default_batch_size 100
  @default_interval_ms 10_000

  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :id, __MODULE__),
      start: {__MODULE__, :start_link, [opts]}
    }
  end

  def start_link(opts) do
    name = Keyword.get(opts, :name, __MODULE__)

    if name do
      GenServer.start_link(__MODULE__, opts, name: name)
    else
      GenServer.start_link(__MODULE__, opts)
    end
  end

  @impl true
  def init(opts) do
    state = normalize_opts(opts)
    File.mkdir_p!(state.dir)
    schedule_drain(state)
    {:ok, state}
  end

  @impl true
  def handle_info(:drain, state) do
    case drain_once(state) do
      {:error, {:wire_blocked, seq, reason}} ->
        Logger.warning("host trace sync blocked", sequence: seq, reason: reason)

      {:error, {operation, reason}}
      when operation in [:trace_read_failed, :cursor_write_failed] and is_atom(reason) ->
        Logger.warning("host trace sync failed", operation: operation, reason: reason)

      {:error, reason} ->
        # Channel exits can include the original request and trace metadata.
        Logger.warning("host trace sync failed",
          reason: if(is_atom(reason), do: reason, else: :channel_error)
        )

      _result ->
        :ok
    end

    schedule_drain(state)
    {:noreply, state}
  end

  @doc "Drains one batch of trace items if a channel is available."
  def drain_once(opts \\ []) do
    opts = normalize_opts(opts)
    cursor = load_cursor(opts.dir)

    case read_items(opts.dir, cursor, opts.batch_size) do
      {:ok, []} ->
        {:ok, %{"drained" => 0}}

      {:ok, items} ->
        with {:ok, channel} <- connected_channel(opts) do
          payload = &%{"protocol" => @protocol, "items" => &1}
          context = WireBatch.context(channel, opts.wire_context)

          case WireBatch.select(items, "trace_sync", payload, context) do
            {:ok, selected, _payload} -> send_items(opts, channel, cursor, selected)
            {:blocked, item, reason} -> {:error, {:wire_blocked, item["seq"], reason}}
          end
        else
          {:error, :not_connected} -> {:ok, %{"drained" => 0, "status" => "disconnected"}}
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp send_items(opts, channel, cursor, items) do
    payload = %{"protocol" => @protocol, "items" => items}

    case push_sync(opts.channel_module, channel, payload) do
      {:ok, %{"ok" => true, "result" => %{"items" => ack_items}}} ->
        advance_cursor(opts.dir, cursor, items, ack_items)

      {:ok, %{"items" => ack_items}} ->
        advance_cursor(opts.dir, cursor, items, ack_items)

      {:ok, _reply} ->
        {:error, :invalid_ack}

      {:error, reason} ->
        if WireBatch.encoding_error?(reason) do
          case items do
            [item] ->
              {:error, {:wire_blocked, item["seq"], reason}}

            _ ->
              send_items(opts, channel, cursor, Enum.take(items, max(1, div(length(items), 2))))
          end
        else
          {:error, reason}
        end
    end
  end

  defp advance_cursor(dir, cursor, items, ack_items) when is_list(ack_items) do
    with {:ok, acked} <- acknowledgements(ack_items) do
      # Retention may remove entire sequence ranges. Only the acknowledged
      # prefix of the records actually read and sent can advance the cursor.
      confirmed = Enum.take_while(items, &Map.get(acked, &1["seq"], false))
      next_cursor = if confirmed == [], do: cursor, else: List.last(confirmed)["seq"]

      case persist_cursor(dir, cursor, next_cursor) do
        :ok -> {:ok, %{"drained" => length(confirmed)}}
        {:error, reason} -> {:error, {:cursor_write_failed, reason}}
      end
    end
  end

  defp advance_cursor(_dir, _cursor, _items, _ack_items), do: {:error, :invalid_ack}

  defp acknowledgements(items) do
    Enum.reduce_while(items, {:ok, %{}}, fn
      %{"seq" => seq, "status" => status}, {:ok, acked}
      when is_integer(seq) and status in ["ok", "error"] ->
        {:cont, {:ok, Map.update(acked, seq, status == "ok", &(&1 and status == "ok"))}}

      _item, _acc ->
        {:halt, {:error, :invalid_ack}}
    end)
  end

  defp read_items(dir, cursor, batch_size) do
    dir
    |> trace_files()
    |> Enum.reduce_while({:ok, []}, fn path, {:ok, items} ->
      case read_file(path, cursor, batch_size) do
        {:ok, rows} ->
          # Files are appended in sequence order, but their dates may be out of
          # order after a clock change. Retain one bounded batch across files.
          pending =
            (items ++ rows)
            |> Enum.sort_by(& &1["seq"])
            |> Enum.uniq_by(& &1["seq"])
            |> Enum.take(batch_size)

          {:cont, {:ok, pending}}

        {:error, _reason} = error ->
          {:halt, error}
      end
    end)
  end

  defp read_file(path, cursor, batch_size) do
    path
    |> File.stream!(:line, [])
    |> Enum.reduce_while({:ok, [], 0, -1}, fn line, {:ok, items, count, previous} ->
      case Formata.JSON.decode(line) do
        {:ok, %{"seq" => seq} = item} when is_integer(seq) and seq > previous ->
          cond do
            seq <= cursor -> {:cont, {:ok, items, count, seq}}
            count + 1 == batch_size -> {:halt, {:ok, [item | items], count + 1, seq}}
            true -> {:cont, {:ok, [item | items], count + 1, seq}}
          end

        _ ->
          {:halt, {:error, {:trace_read_failed, :invalid_record}}}
      end
    end)
    |> case do
      {:ok, items, _count, _previous} -> {:ok, Enum.reverse(items)}
      {:error, _reason} = error -> error
    end
  rescue
    error in File.Error -> {:error, {:trace_read_failed, error.reason}}
  end

  defp push_sync(channel_module, channel, payload) do
    channel_module.push(channel, "trace_sync", payload)
  catch
    :exit, reason -> {:error, reason}
  end

  defp connected_channel(%{channel: channel}) when is_pid(channel), do: {:ok, channel}

  defp connected_channel(%{channel_provider: channel_provider}) do
    if function_exported?(channel_provider, :channel, 0) do
      case channel_provider.channel() do
        channel when is_pid(channel) -> {:ok, channel}
        _ -> {:error, :not_connected}
      end
    else
      {:error, :not_connected}
    end
  end

  defp normalize_opts(opts) when is_list(opts) do
    config =
      Keyword.get(
        opts,
        :config,
        Application.get_env(:backplane_host_agent, :telemetry_config, %{})
      )

    %{
      dir: Keyword.get(opts, :dir, config_value(config, :dir)),
      channel: Keyword.get(opts, :channel),
      channel_module: Keyword.get(opts, :channel_module, Channel),
      wire_context: Keyword.get(opts, :wire_context),
      channel_provider: Keyword.get(opts, :channel_provider, MemoryProxy),
      batch_size:
        Keyword.get(
          opts,
          :batch_size,
          config_value(config, :sync_batch_size) || @default_batch_size
        ),
      interval_ms:
        Keyword.get(
          opts,
          :interval_ms,
          config_value(config, :sync_interval_ms) || @default_interval_ms
        )
    }
  end

  defp normalize_opts(%{} = opts) do
    opts
    |> Map.to_list()
    |> normalize_opts()
  end

  defp schedule_drain(%{interval_ms: interval_ms})
       when is_integer(interval_ms) and interval_ms > 0 do
    Process.send_after(self(), :drain, interval_ms)
  end

  defp schedule_drain(_state), do: :ok

  defp load_cursor(dir) do
    case File.read(cursor_file(dir)) do
      {:ok, raw} ->
        case Formata.JSON.decode(raw) do
          {:ok, %{"seq" => seq}} when is_integer(seq) and seq >= 0 -> seq
          _ -> 0
        end

      {:error, _reason} ->
        0
    end
  end

  defp persist_cursor(_dir, cursor, cursor), do: :ok

  # Leave the last acknowledgement intact if storage fills up mid-write.
  defp persist_cursor(dir, _cursor, seq) do
    path = cursor_file(dir)
    tmp = path <> ".tmp-" <> Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)

    with :ok <- File.write(tmp, Formata.JSON.encode!(%{"seq" => seq}), [:exclusive, :sync]),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      {:error, :eexist} = error ->
        error

      {:error, _} = error ->
        File.rm(tmp)
        error
    end
  end

  defp cursor_file(dir), do: Path.join(dir, "cursor.json")

  defp trace_files(dir) do
    dir
    |> Path.join("traces-*.jsonl")
    |> Path.wildcard()
    |> Enum.sort()
  end

  defp config_value(config, key) when is_map(config) do
    Map.get(config, key, Map.get(config, Atom.to_string(key)))
  end

  defp config_value(_config, _key), do: nil
end
