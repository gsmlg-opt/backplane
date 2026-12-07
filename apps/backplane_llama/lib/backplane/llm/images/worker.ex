defmodule Backplane.LLM.Images.Worker do
  @moduledoc "Claims durable image operations. Only the transition to running admits an upstream POST."
  use GenServer
  alias Backplane.LLM.Images.{Assets, Backend, Observation, Operation, Operations, Policy, Store}
  alias Backplane.Settings.Encryption

  @interval 500
  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @impl true
  def init(_opts) do
    Process.flag(:trap_exit, true)
    send(self(), :poll)
    {:ok, %{tasks: %{}, sweep_at: nil}}
  end

  @impl true
  def handle_info(:poll, state) do
    state = tick(state)
    Process.send_after(self(), :poll, @interval)
    {:noreply, state}
  end

  def handle_info({:deadline, ref}, state) do
    case state.tasks[ref] do
      %{task: task} ->
        Process.exit(task.pid, :kill)
        {:noreply, put_in(state.tasks[ref].failure, :execution_timeout)}

      nil ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({ref, _result}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, forget(state, ref)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    if entry = state.tasks[ref], do: recover(entry.id, entry.failure, entry.started)
    {:noreply, forget(state, ref)}
  end

  def handle_info({:EXIT, _, _}, state), do: {:noreply, state}

  defp forget(state, ref) do
    {entry, tasks} = Map.pop(state.tasks, ref)
    if entry, do: Process.cancel_timer(entry.timer)
    %{state | tasks: tasks}
  end

  defp tick(state) do
    now = System.monotonic_time(:millisecond)

    state =
      if is_nil(state.sweep_at) or state.sweep_at <= now do
        utc = DateTime.utc_now()
        Enum.each(Operations.stale(utc), &recover/1)
        Assets.cleanup(utc)
        Operations.clear_expired(utc)
        %{state | sweep_at: now + 5_000}
      else
        state
      end

    case Operations.claim() do
      {:ok, %Operation{} = op} ->
        task = Task.async(fn -> run(op.id) end)
        timer = Process.send_after(self(), {:deadline, task.ref}, op.route["request_timeout_ms"])

        put_in(state, [:tasks, task.ref], %{
          task: task,
          id: op.id,
          timer: timer,
          failure: :unknown_outcome,
          started: System.monotonic_time(:millisecond)
        })

      _ ->
        state
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> state
  end

  def run(id) do
    started = System.monotonic_time(:millisecond)
    op = Operations.get(id)
    auth = Policy.restore(op.authorization)
    action = String.to_existing_atom(op.action)

    with true <- Policy.accepting?(),
         {:ok, _} <- Policy.authorize(auth, action),
         :ok <- Policy.model(auth, op.route),
         :ok <- Store.preflight(),
         {:ok, json} <- Encryption.decrypt(op.payload),
         {:ok, args} <- Formata.JSON.decode(json),
         {:ok, inputs} <- Assets.inputs(op, auth),
         {:ok, prepared} <- Backend.prepare(op.route, action, args, inputs),
         {:ok, _} <- Operations.mark_sending(op, auth) do
      execute(op, prepared, started)
    else
      false -> finish(Operations.fail(id, :image_service_unconfigured, :not_attempted), started)
      {:error, code} -> finish(Operations.fail(id, code, :not_attempted), started)
    end

    :ok
  rescue
    # Task crash reports must never inspect the prepared HTTP request or decoded prompt.
    _ -> recover(id)
  catch
    :exit, _ -> recover(id)
  end

  defp execute(op, prepared, started) do
    counts = %{request_bytes: byte_size(Keyword.fetch!(prepared.http, :body))}

    case Backend.execute(prepared) do
      {:ok, output} ->
        metadata = %{
          "source" => "generated",
          "operation_id" => op.id,
          "relations" => Map.delete(op.relations, "client_reference"),
          "request_id" => output.request_id,
          "usage" => output.usage,
          "generation_id" => output.generation_id,
          "image_metadata" => output.image_metadata
        }

        result =
          case Store.publish(
                 op.output_id,
                 output.bytes,
                 output.declared_mime || output.expected_mime,
                 metadata
               ) do
            {:ok, descriptor} -> Operations.finalize(op.id, descriptor)
            {:error, code} -> finish_local_result(op, code, output)
          end

        finish(result, started, Map.put(counts, :response_bytes, byte_size(output.bytes)))

      {:error, code, evidence, request_id} ->
        finish(Operations.fail(op.id, code, evidence, request_id), started, counts)

      {:error, code, evidence, request_id, usage} ->
        finish(Operations.fail(op.id, code, evidence, request_id, usage), started, counts)
    end
  end

  defp finish_local_result(op, code, output) do
    case Store.recover(op.output_id) do
      {:ok, descriptor} -> Operations.finalize(op.id, descriptor)
      _ -> Operations.fail(op.id, code, :response_received, output.request_id, output.usage)
    end
  end

  def recover(id), do: recover(id, :unknown_outcome, :recovered)

  defp recover(id, reason, started) do
    case Operations.get(id) do
      %{submission_state: "not_attempted", status: status}
      when status in ["submitting", "cancel_requested"] ->
        finish(Operations.fail(id, :execution_timeout, :not_attempted), started)

      %{status: status} = op
      when status in ["running", "submitting", "cancel_requested", "unknown_outcome"] ->
        recover_output(op, reason, started)

      _ ->
        :ok
    end
  end

  defp recover_output(op, reason, started) do
    case Store.recover(op.output_id) do
      {:ok, descriptor} ->
        result = Operations.finalize(op.id, descriptor)

        if op.status != "unknown_outcome" do
          finish(result, started, %{response_bytes: descriptor["byte_size"]})
        end

      {:error, _} when op.status == "unknown_outcome" ->
        Operations.defer_local_recovery(op.id)

      {:error, error} ->
        code = if error == :storage_failure, do: :storage_failure, else: reason
        finish(Operations.fail(op.id, code, :may_have_been_sent), started)
    end
  end

  # Only the process that wins the terminal transition emits the stop event.
  defp finish(result, started, counts \\ %{})

  defp finish({:ok, %Operation{} = final}, started, counts),
    do: Observation.stop(final, started, counts)

  defp finish(_unchanged_or_failed, _started, _counts), do: :ok
end
