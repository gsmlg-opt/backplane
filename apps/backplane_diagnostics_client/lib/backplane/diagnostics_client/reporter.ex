defmodule Backplane.DiagnosticsClient.Reporter do
  @moduledoc "Admits bounded diagnostics evidence without waiting for either durable delivery hop."

  use GenServer
  import Bitwise

  alias Backplane.DiagnosticsClient.{
    Canonical,
    Context,
    Envelope,
    LocalTransport,
    ProducerEpoch,
    Receipt,
    Redaction
  }

  @count_unit 1 <<< 32
  @epoch_age_ms 24 * 60 * 60 * 1_000
  @default_interval 1_000

  def start_link(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, {name, opts}, name: name)
  end

  @doc "Reports a string-keyed v1 observation, adding the registered source and transport identity."
  def report(attrs, name \\ __MODULE__) when is_map(attrs) do
    report_current(attrs, name, 3)
  end

  defp report_current(_attrs, _name, 0), do: {:error, :epoch_rotating}

  defp report_current(attrs, name, attempts) do
    case :persistent_term.get({__MODULE__, name}, nil) do
      %{pid: pid} = handle ->
        if Process.alive?(pid) do
          :atomics.add(handle.lifecycle, 2, 1)

          result =
            try do
              if :atomics.get(handle.lifecycle, 1) == 0,
                do: admit(handle, attrs),
                else: :rotated
            after
              :atomics.sub(handle.lifecycle, 2, 1)
            end

          if result == :rotated, do: report_current(attrs, name, attempts - 1), else: result
        else
          {:error, :disabled}
        end

      nil ->
        {:error, :disabled}
    end
  end

  @doc "Stops allocating identities in the current epoch while retaining its outstanding delivery."
  def rotate(name \\ __MODULE__), do: GenServer.call(name, :rotate_epoch)

  @doc "Reads queue and loss counters without waiting for delivery."
  def health(name \\ __MODULE__) do
    case :persistent_term.get({__MODULE__, name}, nil) do
      %{meters: meters} = handle ->
        packed = :atomics.get(meters, 1)

        %{
          pending: div(packed, @count_unit),
          pending_bytes: rem(packed, @count_unit),
          max_events: handle.max_events,
          max_bytes: handle.max_bytes,
          dropped: :atomics.get(meters, 2),
          rejected: :atomics.get(meters, 3),
          pending_epoch_closures: :atomics.get(meters, 6),
          last_confirmed_at_ms: positive(:atomics.get(meters, 4)),
          transport: transport_state(:atomics.get(meters, 5))
        }

      nil ->
        %{transport: :disabled}
    end
  end

  @doc false
  def boot_id(name \\ __MODULE__) do
    case :persistent_term.get({__MODULE__, name}, nil) do
      %{boot_id: id} -> id
      _ -> nil
    end
  end

  @impl true
  def init({name, opts}) do
    source_id = Keyword.fetch!(opts, :source_id)
    app = Keyword.fetch!(opts, :application)
    max_events = Keyword.get(opts, :max_events, 1_000)
    max_bytes = Keyword.get(opts, :max_bytes, 4 * 1024 * 1024)
    interval = Keyword.get(opts, :interval_ms, @default_interval)
    epoch_age = Keyword.get(opts, :epoch_age_ms, @epoch_age_ms)
    epoch_max_events = Keyword.get(opts, :epoch_max_events, 2_048)

    true =
      Envelope.id?(source_id) and Envelope.id?(app) and max_events in 1..100_000 and
        max_bytes in 1..1_073_741_824 and interval in 1..60_000 and
        is_integer(epoch_age) and epoch_age > 0 and is_integer(epoch_max_events) and
        epoch_max_events > 0

    sender = Keyword.get_lazy(opts, :send_batch, fn -> LocalTransport.sender(opts, source_id) end)

    identity = %{
      "source_id" => source_id,
      "application" => app,
      "version" => Keyword.get(opts, :version, %{})
    }

    identity =
      if instance = Keyword.get(opts, :service_instance),
        do: Map.put(identity, "service_instance", instance),
        else: identity

    handle = %{
      pid: self(),
      boot_id: random_id(),
      meters: :atomics.new(6, signed: false),
      identity: identity,
      max_events: max_events,
      max_bytes: max_bytes,
      reserve: min(max_bytes, Canonical.max_bytes())
    }

    {:ok,
     schedule(
       %{
         name: name,
         sender: sender,
         closer:
           Keyword.get_lazy(opts, :close_epoch, fn ->
             if Keyword.has_key?(opts, :host_url),
               do: LocalTransport.closer(opts, source_id),
               else: fn _epoch -> {:error, :unsupported_capability} end
           end),
         epoch_age_ms: epoch_age,
         epoch_max_events: epoch_max_events,
         retired: [],
         interval: interval,
         queue: :queue.new(),
         active: nil,
         handle: handle
       }
       |> rotate_epoch()
     )}
  end

  @impl true
  def handle_call(:rotate_epoch, _from, state) do
    if length(state.retired) < 32 do
      {:reply, :ok, rotate_epoch(state)}
    else
      {:reply, {:error, :epoch_closure_pending}, state}
    end
  end

  @impl true
  def handle_info({:enqueue, record}, state),
    do: {:noreply, %{state | queue: :queue.in(record, state.queue)}}

  def handle_info(:flush, state) do
    rotate? =
      state.epoch_expires_at <= monotonic_ms() or
        :atomics.get(state.handle.sequence, 1) >= state.epoch_max_events

    state = if rotate? and length(state.retired) < 32, do: rotate_epoch(state), else: state
    {:noreply, state |> send_ready_batch() |> schedule()}
  end

  def handle_info({:delivery_result, pid, result}, %{active: %{pid: pid} = active} = state) do
    Process.demonitor(active.monitor, [:flush])
    {:noreply, apply_result(state, active, result)}
  end

  def handle_info(
        {:DOWN, monitor, :process, _pid, _reason},
        %{active: %{monitor: monitor} = active} = state
      ) do
    {:noreply, apply_result(state, active, {:error, :host_unavailable})}
  end

  @impl true
  def terminate(_reason, state) do
    if state.active, do: Process.exit(state.active.pid, :kill)
    :persistent_term.erase({__MODULE__, state.name})
    :ok
  end

  defp admit(handle, attrs) do
    if reserve(handle, 8) do
      :atomics.add(handle.lifecycle, 3, 1)

      case prepare(handle, attrs) do
        {:ok, record} ->
          :atomics.sub(handle.meters, 1, handle.reserve - record.size)
          send(handle.pid, {:enqueue, record})
          :enqueued

        {:error, _} = error ->
          :atomics.sub(handle.lifecycle, 3, 1)
          :atomics.sub(handle.meters, 1, @count_unit + handle.reserve)
          :atomics.add(handle.meters, 3, 1)
          error
      end
    else
      :atomics.add(handle.meters, 2, 1)
      {:error, :queue_full}
    end
  end

  defp prepare(handle, attrs) do
    event =
      attrs
      |> Context.attach()
      |> Map.put_new("occurred_at", DateTime.utc_now() |> DateTime.to_iso8601())
      |> Map.merge(handle.identity)
      |> Map.put("schema_version", 1)
      |> Map.put("event_id", random_id())
      |> Map.put("producer_epoch", handle.epoch)
      |> Map.put("source_sequence", :atomics.add_get(handle.sequence, 1, 1))
      |> Redaction.project()

    case Envelope.seal(event) do
      {:ok, bytes, digest} when byte_size(bytes) <= handle.reserve ->
        {:ok,
         %{
           id: event["event_id"],
           bytes: bytes,
           size: byte_size(bytes),
           digest: digest,
           attempts: 0,
           lifecycle: handle.lifecycle,
           due: monotonic_ms()
         }}

      {:ok, _, _} ->
        {:error, :event_too_large}

      {:error, _} = error ->
        error
    end
  rescue
    _error -> {:error, :invalid_event}
  end

  defp reserve(_handle, 0), do: false

  defp reserve(handle, attempts) do
    packed = :atomics.get(handle.meters, 1)

    cond do
      div(packed, @count_unit) >= handle.max_events or
          rem(packed, @count_unit) + handle.reserve > handle.max_bytes ->
        false

      :atomics.compare_exchange(handle.meters, 1, packed, packed + @count_unit + handle.reserve) ==
          :ok ->
        true

      true ->
        reserve(handle, attempts - 1)
    end
  end

  defp rotate_epoch(%{handle: %{lifecycle: lifecycle}} = state) do
    if :atomics.get(lifecycle, 2) == 0 and :atomics.get(lifecycle, 3) == 0 and
         :atomics.get(lifecycle, 4) == 0,
       do: %{state | epoch_expires_at: monotonic_ms() + state.epoch_age_ms},
       else: start_epoch(state)
  end

  defp rotate_epoch(state), do: start_epoch(state)

  defp start_epoch(state) do
    retired =
      if Map.has_key?(state.handle, :epoch) do
        :atomics.put(state.handle.lifecycle, 1, 1)

        if :atomics.get(state.handle.lifecycle, 2) > 0 or
             :atomics.get(state.handle.lifecycle, 3) > 0 or
             :atomics.get(state.handle.lifecycle, 4) > 0,
           do: state.retired ++ [state.handle],
           else: state.retired
      else
        state.retired
      end

    handle =
      Map.merge(state.handle, %{
        epoch:
          if(Map.has_key?(state.handle, :epoch),
            do: ProducerEpoch.next(state.handle.epoch),
            else: ProducerEpoch.first()
          ),
        sequence: :atomics.new(1, signed: false),
        lifecycle: :atomics.new(4, signed: false)
      })

    :persistent_term.put({__MODULE__, state.name}, handle)
    :atomics.put(handle.meters, 6, length(retired))

    state
    |> Map.put(:handle, handle)
    |> Map.put(:retired, retired)
    |> Map.put(:epoch_expires_at, monotonic_ms() + state.epoch_age_ms)
  end

  defp schedule(state) do
    Process.send_after(self(), :flush, state.interval)
    state
  end

  defp send_ready_batch(%{active: active} = state) when not is_nil(active), do: state

  defp send_ready_batch(state) do
    {empty, retired} =
      Enum.split_with(state.retired, fn handle ->
        :atomics.get(handle.lifecycle, 2) == 0 and :atomics.get(handle.lifecycle, 3) == 0 and
          :atomics.get(handle.lifecycle, 4) == 0
      end)

    :atomics.sub(state.handle.meters, 6, length(empty))
    state = %{state | retired: retired}

    eligible =
      Enum.find(state.retired, fn handle ->
        :atomics.get(handle.lifecycle, 2) == 0 and :atomics.get(handle.lifecycle, 3) == 0 and
          Map.get(handle, :close_after, monotonic_ms()) <= monotonic_ms()
      end)

    if eligible do
      caller = self()
      closer = state.closer

      {pid, monitor} =
        spawn_monitor(fn -> send(caller, {:delivery_result, self(), closer.(eligible.epoch)}) end)

      %{state | active: %{pid: pid, monitor: monitor, epoch: eligible.epoch, kind: :closure}}
    else
      send_events(state)
    end
  end

  defp send_events(state) do
    now = monotonic_ms()
    {ready, retained} = Enum.split_with(:queue.to_list(state.queue), &(&1.due <= now))
    {chosen, receipts, backlog} = take_batch(ready)

    if chosen != [] do
      id = random_id()
      batch = Receipt.batch(:local, id, receipts)
      caller = self()
      sender = state.sender

      {pid, monitor} =
        spawn_monitor(fn -> send(caller, {:delivery_result, self(), sender.(batch)}) end)

      %{
        state
        | active: %{pid: pid, monitor: monitor, id: id, records: chosen, entries: receipts},
          queue: :queue.from_list(retained ++ backlog)
      }
    else
      state
    end
  end

  defp take_batch(ready) do
    {records, entries, _, _} =
      Enum.reduce_while(ready, {[], [], 0, 0}, fn record, {records, entries, count, bytes} ->
        cost = record.size + 96

        if count < 100 and bytes + cost <= 524_032 do
          entry = Receipt.entry(Formata.JSON.decode!(record.bytes), record.digest)
          {:cont, {[record | records], [entry | entries], count + 1, bytes + cost}}
        else
          {:halt, {records, entries, count, bytes}}
        end
      end)

    {Enum.reverse(records), Enum.reverse(entries), Enum.drop(ready, length(records))}
  end

  defp apply_result(state, %{kind: :closure, epoch: epoch}, result) do
    source_id = state.handle.identity["source_id"]

    case result do
      {:ok, %{"status" => "closed", "source_id" => ^source_id, "producer_epoch" => ^epoch}} ->
        :atomics.sub(state.handle.meters, 6, 1)

        %{
          state
          | active: nil,
            retired: Enum.reject(state.retired, &(&1.epoch == epoch))
        }

      _ ->
        retired =
          Enum.map(state.retired, fn handle ->
            if handle.epoch == epoch,
              do: Map.put(handle, :close_after, monotonic_ms() + 60_000),
              else: handle
          end)

        %{state | active: nil, retired: retired}
    end
  end

  defp apply_result(state, active, {:ok, reply}) do
    receipts = Receipt.reconcile(reply, :local, active.id, active.entries)
    status = if map_size(receipts) == length(active.records), do: 1, else: 4
    apply_receipts(state, active.records, receipts, status)
  end

  defp apply_result(state, active, {:error, :unauthorized}),
    do: apply_receipts(state, active.records, %{}, 3)

  defp apply_result(state, active, _error), do: apply_receipts(state, active.records, %{}, 2)

  defp apply_receipts(state, records, receipts, status) do
    now = monotonic_ms()
    meters = state.handle.meters
    :atomics.put(meters, 5, status)

    queue =
      Enum.reduce(records, state.queue, fn record, queue ->
        result = receipts[record.id]

        case result do
          %{"status" => status} when status in ~w(stored duplicate) ->
            :atomics.add(record.lifecycle, 4, 1)
            :atomics.sub(record.lifecycle, 3, 1)
            :atomics.put(meters, 4, System.system_time(:millisecond))
            :atomics.sub(meters, 1, @count_unit + record.size)
            queue

          %{"status" => status} when status in ~w(permanent_rejection identity_conflict) ->
            # A matched terminal receipt proves earlier Host acceptance even if its ACK was lost.
            if status == "permanent_rejection" and result["reason"] in ~w(expired dead_letter),
              do: :atomics.add(record.lifecycle, 4, 1)

            :atomics.sub(record.lifecycle, 3, 1)
            :atomics.add(meters, 3, 1)
            :atomics.sub(meters, 1, @count_unit + record.size)
            queue

          _ ->
            :queue.in(retry(record, result, status, now), queue)
        end
      end)

    %{state | active: nil, queue: queue}
  end

  defp retry(record, result, status, now) do
    delay = min(60_000, Integer.pow(2, min(record.attempts, 6)) * 1_000)

    offset =
      if status == 3 or (result && result["status"] == "unsupported_schema"), do: 60_000, else: 0

    hint = if result, do: result["retry_after_ms"] || 0, else: 0
    delay = max(max(offset, hint), min(60_000, delay + :rand.uniform(max(1, div(delay, 2))) - 1))
    %{record | attempts: record.attempts + 1, due: now + delay}
  end

  defp monotonic_ms, do: System.monotonic_time(:millisecond)
  defp random_id, do: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
  defp positive(0), do: nil
  defp positive(time), do: time
  defp transport_state(0), do: :untried
  defp transport_state(1), do: :available
  defp transport_state(2), do: :unavailable
  defp transport_state(3), do: :unauthorized
  defp transport_state(4), do: :invalid_receipt
end
