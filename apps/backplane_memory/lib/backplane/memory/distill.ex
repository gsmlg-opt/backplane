defmodule Backplane.Memory.Distill do
  @moduledoc """
  Runs background distillation for one claimed session.

  Loads projected observations without a completed event receipt, in
  `source_sequence` order, joined with
  their captured event's `payload.source.tool_input`, and runs the memory agent
  over each chunk sequentially. After every completed chunk its event receipts, watermark,
  heartbeat and accumulated `records_written` are stored, so a failed or
  interrupted run keeps its progress and a retry or a reopened session resumes
  from its remaining observations, including late arrivals below the watermark.
  At most 20 chunks run per call; when more remain the row goes back
  to `pending` for the next scheduler tick. A session without new observations
  completes with no LLM call.
  """

  import Ecto.Query

  alias Backplane.Memory.{Distillation, Distillations}
  alias Backplane.Memory.Distill.{Agent, Chunker}
  alias Backplane.Memory.Distill.Receipt
  alias Backplane.Memory.Events.Event
  alias Backplane.Memory.Projections.{ProjectedObservation, ProjectedSession, Rebuild}

  @max_chunks_per_run 20

  @spec run(String.t(), keyword()) :: :ok
  def run(subject_id, opts \\ []) when is_binary(subject_id) do
    case Distillations.start_run(subject_id, opts[:attempt]) do
      nil ->
        :ok

      %Distillation{} = row ->
        try do
          distill(row, opts)
        rescue
          exception -> Distillations.fail(row, Exception.message(exception))
        end
    end
  end

  defp distill(row, opts) do
    with :ok <- refresh_lifecycle_projection(row) do
      observations = observations(row.subject_id)

      case Chunker.chunks(observations) do
        [] -> Distillations.complete(row)
        chunks -> run_chunks(row, chunks, sequences(observations), opts)
      end
    else
      {:error, reason} ->
        Distillations.fail(row, "projection rebuild failed: #{inspect(reason)}")
    end
  end

  # Existing v1 observations omitted the lifecycle payload. Upgrade on a
  # scheduled run or an explicit retry without resetting the session watermark.
  defp refresh_lifecycle_projection(%{integration: integration, subject_id: id})
       when integration in ["sigma", "synapsis"] do
    case repo().get(ProjectedSession, id) do
      %ProjectedSession{processing_version: "session-v1"} = session ->
        with {:ok, _} <- Rebuild.session(session.host_id, session.session_id), do: :ok

      _ ->
        :ok
    end
  end

  defp refresh_lifecycle_projection(_row), do: :ok

  defp run_chunks(row, chunks, sequences, opts) do
    total = length(chunks)
    {batch, rest} = Enum.split(chunks, @max_chunks_per_run)

    batch
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {chunk, index}, :ok ->
      agent_opts = Keyword.put(opts, :chunk_index, index)

      case Agent.run_chunk(session(row), chunk, row.mode, agent_opts) do
        {:ok, %{records_written: count}} ->
          event_ids = Enum.map(chunk, & &1["event_id"])

          case Distillations.record_chunk(row, event_ids, through(chunk, sequences), count) do
            {:ok, :ok} -> {:cont, :ok}
            {:error, :claim_lost} -> {:halt, :claim_lost}
          end

        {:error, reason} ->
          {:halt, {:error, "chunk #{index + 1}/#{total}: #{reason}"}}
      end
    end)
    |> finish(row, rest)
  end

  defp finish(:ok, row, []), do: Distillations.complete(row)
  defp finish(:ok, row, _remaining), do: Distillations.requeue(row)
  defp finish(:claim_lost, _row, _remaining), do: :ok

  defp finish({:error, message}, row, _remaining),
    do: Distillations.fail(row, message)

  defp through(chunk, sequences),
    do: chunk |> Enum.map(&Map.fetch!(sequences, &1["event_id"])) |> Enum.max()

  defp sequences(observations),
    do: Map.new(observations, fn {o, _input} -> {o.event_id, o.source_sequence} end)

  defp session(row) do
    Map.take(row, [:subject_id, :host_id, :session_id, :agent_id, :integration, :mode, :attempts])
  end

  defp observations(subject_id) do
    repo().all(
      from(o in ProjectedObservation,
        left_join: e in Event,
        on: e.id == o.event_id,
        left_join: receipt in Receipt,
        on: receipt.subject_id == o.subject_id and receipt.event_id == o.event_id,
        where: o.subject_id == ^subject_id and is_nil(receipt.event_id),
        order_by: [asc: o.source_sequence, asc: o.event_id],
        select: {o, e.payload["source"]["tool_input"]}
      )
    )
  end

  defp repo, do: Application.fetch_env!(:backplane_memory, :repo)
end
