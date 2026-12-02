defmodule Backplane.HostAgent.Diagnostics.Collectors.Runner do
  @moduledoc "Samples registered targets in a bounded worker and retains pending evidence across restart."

  use GenServer

  alias Backplane.DiagnosticsClient.ProducerEpoch
  alias Backplane.HostAgent.Diagnostics.Collectors.{Cursor, Observation, Probes, Service}
  alias Backplane.HostAgent.Diagnostics.Collectors.Process, as: ProcessProbe

  @target_limit 32
  @interval_ms 15_000
  @trigger_interval_ms 60_000
  @worker_timeout_ms 5_000

  def start_link(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, Keyword.put(opts, :name, name), name: name)
  end

  @doc "Returns bounded process health counters without waiting for an active probe."
  def health(server \\ __MODULE__), do: GenServer.call(server, :health, 250)

  @doc "Coalesces an extra sample for a previously registered target."
  def trigger(server \\ __MODULE__, target_id)

  def trigger(server, target_id)
      when is_atom(server) and is_binary(target_id) and byte_size(target_id) in 1..128 do
    with {pid, gate} <- :persistent_term.get({__MODULE__, server}, nil),
         true <- Process.alive?(pid),
         :ok <- :atomics.compare_exchange(gate, 1, 0, 1) do
      send(pid, {:trigger, target_id})
      :ok
    else
      nil -> {:error, :unavailable}
      false -> {:error, :unavailable}
      _ -> :coalesced
    end
  end

  def trigger(_, _), do: {:error, :invalid_target}

  @doc "Parses the local operator's explicitly registered collector targets."
  def targets(input) when is_list(input) do
    input
    |> Enum.take(@target_limit)
    |> Enum.flat_map(fn item ->
      case parse_target(item) do
        nil -> []
        target -> [target]
      end
    end)
    |> Enum.group_by(& &1.id)
    |> Enum.flat_map(fn
      {_id, [target]} -> [target]
      _ -> []
    end)
    |> Enum.sort_by(& &1.id)
  end

  def targets(_input), do: []

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    targets = targets(Keyword.fetch!(opts, :targets))
    name = Keyword.fetch!(opts, :name)
    gate = :atomics.new(1, signed: false)

    env = %{
      platform: Keyword.get(opts, :platform, Probes.platform()),
      command: Keyword.get(opts, :command, &Probes.command/2),
      read: Keyword.get(opts, :read, &Probes.read/2),
      docker_socket: absolute_path(Keyword.get(opts, :docker_socket))
    }

    interval = Keyword.get(opts, :interval_ms, @interval_ms)
    spacing = max(250, div(max(1_000, interval), max(1, length(targets))))
    :persistent_term.put({__MODULE__, name}, {self(), gate})

    state = %{
      name: name,
      gate: gate,
      targets: targets,
      spacing: spacing,
      index: 0,
      active: nil,
      pending_trigger: nil,
      last_trigger: %{},
      producer_session: random_id(),
      epoch_max_samples: Keyword.get(opts, :epoch_max_samples, 128),
      env: env,
      cursor_path: Keyword.fetch!(opts, :cursor_path),
      emit: Keyword.fetch!(opts, :emit),
      prepare_observation:
        Keyword.get(opts, :prepare_observation, fn _, record -> {:ok, record} end),
      close_epoch: Keyword.get(opts, :close_epoch, fn _, _ -> {:error, :unavailable} end),
      health: %{
        "samples" => 0,
        "failures" => 0,
        "unavailable_probes" => 0,
        "last_error" => nil,
        "last_sample_at" => nil
      }
    }

    Process.send_after(self(), :sample, spacing)
    {:ok, state}
  end

  @impl true
  def handle_call(:health, _from, state) do
    response =
      Map.merge(state.health, %{
        "targets" => length(state.targets),
        "sampling" => not is_nil(state.active),
        "platform" => Atom.to_string(state.env.platform),
        "service_adapters" => Service.capabilities(state.env.platform),
        "container_socket_configured" => is_binary(state.env.docker_socket),
        "terminal_losses" => loss_summary(state.cursor_path)
      })

    {:reply, response, state}
  end

  @impl true
  def handle_info(:sample, state) do
    Process.send_after(self(), :sample, state.spacing)

    case state do
      %{active: nil, targets: [_ | _] = targets, index: index} ->
        task = start_worker(state, Enum.at(targets, index))
        {:noreply, %{task | index: rem(index + 1, length(targets))}}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:trigger, id}, state) do
    :atomics.put(state.gate, 1, 0)
    target = Enum.find(state.targets, &(&1.id == id))
    now = System.monotonic_time(:millisecond)
    last = Map.get(state.last_trigger, id, now - @trigger_interval_ms)

    if target && now - last >= @trigger_interval_ms do
      state = %{state | last_trigger: Map.put(state.last_trigger, id, now)}

      {:noreply,
       if(state.active, do: %{state | pending_trigger: target}, else: start_worker(state, target))}
    else
      {:noreply, state}
    end
  end

  def handle_info({:sample_finished, pid, result}, %{active: %{pid: pid} = active} = state) do
    Process.demonitor(active.monitor, [:flush])
    _ = Process.cancel_timer(active.timeout)
    {:noreply, complete(state, result)}
  end

  def handle_info({:sample_timeout, pid}, %{active: %{pid: pid} = active} = state) do
    Process.exit(pid, :kill)
    {:noreply, %{state | active: Map.put(active, :timed_out, true)}}
  end

  def handle_info(
        {:DOWN, monitor, :process, _, _},
        %{active: %{monitor: monitor} = active} = state
      ) do
    _ = Process.cancel_timer(active.timeout)
    reason = if active[:timed_out], do: :sample_timeout, else: :sample_failed
    {:noreply, complete(state, {:error, reason})}
  end

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.active, do: Process.exit(state.active.pid, :kill)
    :persistent_term.erase({__MODULE__, state.name})
    :ok
  end

  @impl true
  def format_status(status), do: Map.put(status, :state, Map.get(status.state, :health, %{}))

  defp start_worker(state, target) do
    parent = self()
    env = state.env
    path = state.cursor_path
    emit = state.emit
    prepare_observation = state.prepare_observation
    close_epoch = state.close_epoch
    producer = %{session: state.producer_session, max_samples: state.epoch_max_samples}
    valid = Enum.map(state.targets, & &1.key)

    {pid, monitor} =
      :erlang.spawn_opt(
        fn ->
          result =
            sample(target, env, path, producer, valid, emit, close_epoch, prepare_observation)

          send(parent, {:sample_finished, self(), result})
        end,
        [:link, :monitor]
      )

    timeout = Process.send_after(self(), {:sample_timeout, pid}, @worker_timeout_ms)

    %{state | active: %{pid: pid, monitor: monitor, timeout: timeout}}
  end

  defp complete(state, result) do
    health =
      case result do
        {:ok, missing} ->
          state.health
          |> Map.update!("samples", &(&1 + 1))
          |> Map.update!("unavailable_probes", &(&1 + missing))
          |> Map.put("last_sample_at", DateTime.utc_now() |> DateTime.to_iso8601())
          |> Map.put("last_error", nil)

        {:error, reason} ->
          state.health
          |> Map.update!("failures", &(&1 + 1))
          |> Map.put("last_error", Atom.to_string(reason))
      end

    selected = state.pending_trigger
    state = %{state | active: nil, health: health, pending_trigger: nil}
    if selected, do: start_worker(state, selected), else: state
  end

  defp sample(target, env, path, producer, valid, emit, close_epoch, prepare_observation) do
    with {:ok, store} <- Cursor.load(path),
         {:ok, prepared, records} <- prepare(target, store, env, producer, valid),
         {:ok, frozen, ready} <-
           freeze_records(records, target, path, prepared, prepare_observation),
         :ok <- emit_records(ready, target, path, frozen, emit) do
      _ = retire_epochs(path, close_epoch)

      {:ok,
       Enum.reduce(records, 0, fn record, count -> count + unavailable(record["fields"]) end)}
    end
  rescue
    _error -> {:error, :sample_failed}
  catch
    _, _ -> {:error, :sample_failed}
  end

  defp prepare(target, store, env, producer, valid) do
    previous = get_in(store, ["targets", target.key]) || %{}

    case previous["pending"] do
      [_ | _] = pending -> {:ok, store, pending}
      _ -> new_sample(target, previous, store, env, producer, valid)
    end
  end

  defp new_sample(target, previous, store, env, producer, valid) do
    env = Map.put(env, :boot_id, ProcessProbe.boot_identity(env))
    {observations, snapshot} = Observation.sample(target, previous["snapshot"] || %{}, env)
    {producers, current, retired} = source_producer(store, target.source_id, producer)

    {records, sequence} =
      wire_records(observations, target, current["epoch"], current["sequence"])

    targets =
      store["targets"]
      |> Map.filter(fn {key, saved} ->
        key in valid or saved["pending"] not in [nil, []] or is_map(saved["losses"])
      end)
      |> Map.put(target.key, Map.merge(previous, %{"snapshot" => snapshot, "pending" => records}))

    current = %{current | "sequence" => sequence, "samples" => current["samples"] + 1}

    prepared =
      Map.merge(store, %{
        "targets" => targets,
        "producers" => Map.put(producers, target.source_id, current),
        "retired_epochs" => retired
      })

    {:ok, prepared, records}
  end

  defp freeze_records(records, target, path, store, prepare_observation) do
    records
    |> Enum.reduce_while({:ok, store}, fn record, {:ok, current} ->
      case prepare_observation.(target.source_id, record) do
        {:ok, frozen} ->
          changed =
            update_in(current, ["targets", target.key, "pending"], fn pending ->
              Enum.map(pending, fn item ->
                if item["id"] == record["id"], do: frozen, else: item
              end)
            end)

          {:cont, {:ok, changed}}

        {:settled, :ok} ->
          {:cont, {:ok, record_disposition(current, target, record, nil)}}

        {:settled, {:terminal_loss, reason}} when reason in ~w(expired dead_letter) ->
          {:cont, {:ok, record_disposition(current, target, record, reason)}}

        _ ->
          {:halt, {:error, :observation_unavailable}}
      end
    end)
    |> case do
      {:ok, frozen} ->
        with :ok <- save(path, frozen),
             do: {:ok, frozen, get_in(frozen, ["targets", target.key, "pending"]) || []}

      error ->
        error
    end
  end

  defp source_producer(store, source, %{session: session, max_samples: max_samples}) do
    now = System.system_time(:millisecond)
    producers = store["producers"] || legacy_producers(store)
    retired = store["retired_epochs"] || []

    current =
      Map.get_lazy(producers, source, fn -> new_producer(ProducerEpoch.first(), now, session) end)

    if current["sequence"] > 0 and
         (current["session"] != session or current["samples"] >= max_samples or
            now - current["started_at"] >= 86_400_000) do
      next = new_producer(ProducerEpoch.next(current["epoch"]), now, session)
      retired = Enum.uniq(retired ++ [%{"source_id" => source, "epoch" => current["epoch"]}])
      {producers, next, retired}
    else
      {producers, current, retired}
    end
  end

  defp legacy_producers(%{"epoch" => epoch, "sequences" => sequences}) when is_binary(epoch) do
    Map.new(sequences, fn {source, sequence} ->
      {source, %{new_producer(epoch, 0, nil) | "sequence" => sequence}}
    end)
  end

  defp legacy_producers(_store), do: %{}

  defp new_producer(epoch, now, session),
    do: %{
      "epoch" => epoch,
      "sequence" => 0,
      "samples" => 0,
      "started_at" => now,
      "session" => session
    }

  defp retire_epochs(path, close_epoch) do
    with {:ok, store} <- Cursor.load(path) do
      Enum.reduce_while(store["retired_epochs"] || [], {:ok, store}, fn retired, {:ok, current} ->
        pending? =
          Enum.any?(current["targets"], fn {_key, target} ->
            Enum.any?(
              target["pending"] || [],
              &(&1["fields"]["producer_epoch"] == retired["epoch"])
            )
          end)

        if not pending? and close_epoch.(retired["source_id"], retired["epoch"]) == {:ok, :ok} do
          changed = Map.update!(current, "retired_epochs", &List.delete(&1, retired))

          case save(path, changed) do
            :ok -> {:cont, {:ok, changed}}
            error -> {:halt, error}
          end
        else
          {:cont, {:ok, current}}
        end
      end)
    end
  end

  defp wire_records(observations, target, epoch, sequence) do
    timestamp = DateTime.utc_now() |> DateTime.to_iso8601()

    Enum.map_reduce(observations, sequence, fn %{fields: fields} = observation, sequence ->
      sequence = sequence + 1

      id =
        if observation[:id],
          do: Probes.fingerprint({target.key, observation.id}),
          else: random_id()

      target_reference = %{"kind" => "registered_target", "reference" => target.id}

      fields =
        fields
        |> Map.merge(%{
          "event_id" => id,
          "producer_epoch" => epoch,
          "source_sequence" => sequence,
          "occurred_at" => timestamp
        })
        |> update_in(["evidence", "breadcrumbs"], &Enum.take([target_reference | &1 || []], 16))

      {%{"id" => id, "fields" => fields}, sequence}
    end)
  end

  defp emit_records(records, target, path, store, emit) do
    records
    |> Enum.reduce_while({:ok, store}, fn %{"id" => id, "fields" => fields} = record,
                                          {:ok, current} ->
      result = emit.(target.source_id, %{id: id, fields: fields, digest: record["digest"]})

      case result do
        :ok ->
          persist_disposition(current, target, path, record, nil)

        {:terminal_loss, reason} when reason in ~w(expired dead_letter) ->
          persist_disposition(current, target, path, record, reason)

        _ ->
          {:cont, {:ok, current}}
      end
    end)
    |> case do
      {:ok, current} ->
        if get_in(current, ["targets", target.key, "pending"]) in [nil, []],
          do: :ok,
          else: {:error, :delivery_unavailable}

      {:error, _} = error ->
        error
    end
  end

  defp persist_disposition(store, target, path, record, reason) do
    current = record_disposition(store, target, record, reason)

    case save(path, current) do
      :ok -> {:cont, {:ok, current}}
      {:error, _} = error -> {:halt, error}
    end
  end

  defp record_disposition(store, target, record, reason) do
    pending = get_in(store, ["targets", target.key, "pending"]) || []

    current =
      put_in(
        store,
        ["targets", target.key, "pending"],
        Enum.reject(pending, &(&1["id"] == record["id"]))
      )

    current =
      if reason do
        update_in(current, ["targets", target.key], fn saved ->
          losses = saved["losses"] || %{"count" => 0, "by_reason" => %{}}

          losses =
            losses
            |> Map.update!("count", &(&1 + 1))
            |> update_in(["by_reason"], &Map.update(&1, reason, 1, fn count -> count + 1 end))
            |> Map.put("last", %{
              "event_id" => record["id"],
              "producer_epoch" => record["fields"]["producer_epoch"],
              "source_sequence" => record["fields"]["source_sequence"],
              "reason" => reason
            })

          Map.put(saved, "losses", losses)
        end)
      else
        current
      end

    current
  end

  defp save(path, store) do
    case Cursor.save(path, store) do
      :ok -> :ok
      {:error, :cursor_capacity} -> {:error, :cursor_capacity}
      {:error, _} -> {:error, :cursor_unavailable}
    end
  end

  defp unavailable(fields) do
    fields
    |> get_in(["evidence", "breadcrumbs"])
    |> List.wrap()
    |> Enum.count(&(&1["reference"] == "unavailable" or &1["kind"] == "measurement_unavailable"))
  end

  defp loss_summary(path) do
    case Cursor.load(path) do
      {:ok, store} ->
        Map.new(store["targets"], fn {key, target} ->
          {key, target["losses"] || %{"count" => 0}}
        end)

      _ ->
        nil
    end
  end

  defp parse_target(%{"id" => id, "source_id" => source} = raw) do
    pid = positive_pid(raw["pid"])
    service = Service.parse(raw["service"])
    log = absolute_path(raw["log_path"])
    crash = absolute_path(raw["crash_path"])
    disk = absolute_path(raw["disk_path"])

    if id?(id) and id?(source) and (is_nil(pid) or is_nil(service)) and
         Enum.any?([pid, service, log, crash, disk]) do
      target = %{
        id: id,
        source_id: source,
        pid: pid,
        service: service,
        log_path: log,
        rotated_log_path: absolute_path(raw["rotated_log_path"]),
        crash_path: crash,
        disk_path: disk
      }

      Map.put(target, :key, Probes.fingerprint(target))
    end
  end

  defp parse_target(_), do: nil

  defp id?(value) when is_binary(value) and byte_size(value) in 1..128,
    do: Regex.match?(~r/\A[a-zA-Z0-9][a-zA-Z0-9_.:-]*\z/, value)

  defp id?(_), do: false

  defp positive_pid(value) when is_integer(value) and value in 1..2_147_483_647, do: value
  defp positive_pid(_), do: nil

  defp absolute_path(path) when is_binary(path) and byte_size(path) in 1..1_024 do
    if Path.type(path) == :absolute and String.valid?(path) and
         not String.contains?(path, [<<0>>, "\n", "\r"]),
       do: path
  end

  defp absolute_path(_), do: nil

  defp random_id, do: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
end
