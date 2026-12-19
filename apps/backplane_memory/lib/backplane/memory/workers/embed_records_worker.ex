defmodule Backplane.Memory.Workers.EmbedRecordsWorker do
  @moduledoc """
  Embeds active non-collector records missing a compatible vector, 50 at a time.

  Does nothing when no embedding model is configured. Errors never fail the job: they
  log a warning and leave records available for full-text recall and retry.
  """

  use Styx.Worker, queue: :embeddings, max_attempts: 1, unique: [period: 60]

  import Ecto.Query

  alias Backplane.Memory.Embedding.{CircuitBreaker, Profile}
  alias Backplane.Memory.Record

  require Logger

  @batch 50
  # 50 texts must stay within the client's 80_000 byte input cap.
  @max_text_bytes 1_600

  @impl Styx.Worker
  def perform(%Styx.Job{}) do
    with true <- CircuitBreaker.allow_request?(),
         %Profile{} = profile <- Profile.current(),
         [_ | _] = records <- pending(profile) do
      embed(profile, records)
    end

    :ok
  end

  defp pending(profile) do
    compatible = Record.compatible_embedding(profile.key, profile.dimensions)

    Record
    |> where(
      ^dynamic([r], r.status == "active" and r.writer != "host_collector" and not (^compatible))
    )
    |> order_by([r], asc: r.inserted_at, asc: r.id)
    |> limit(@batch)
    |> select([r], %{
      id: r.id,
      title: r.title,
      content: r.content,
      key: r.embedding_key,
      size: fragment("vector_dims(?)", r.embedding)
    })
    |> repo().all()
  end

  defp embed(profile, rows) do
    texts = Enum.map(rows, &text(&1.title, &1.content))

    case Profile.embed(profile, texts, :document) do
      {:ok, vectors} ->
        CircuitBreaker.record_success()

        rows
        |> Enum.zip(vectors)
        |> Enum.each(fn {row, vector} -> store(row, profile.key, vector) end)

      {:error, :embedding_model_changed} ->
        :ok

      {:error, reason} ->
        CircuitBreaker.record_failure()

        Logger.warning(
          "memory embedding failed; #{length(rows)} records pending: #{inspect(reason)}"
        )
    end
  end

  # Recheck eligibility and vector provenance after the request: a record may have
  # been retired, or a newer batch may have replaced its vector, while in flight.
  defp store(row, key, vector) do
    Record
    |> where([r], r.id == ^row.id and r.status == "active" and r.writer != "host_collector")
    |> where([r], fragment("? IS NOT DISTINCT FROM ?", r.embedding_key, ^row.key))
    |> where([r], fragment("vector_dims(?) IS NOT DISTINCT FROM ?", r.embedding, ^row.size))
    |> repo().update_all(set: [embedding: Pgvector.new(vector), embedding_key: key])
  end

  defp text(title, content) do
    [title, content]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n")
    |> truncate()
  end

  defp truncate(text) when byte_size(text) <= @max_text_bytes, do: text

  defp truncate(text) do
    case :unicode.characters_to_binary(binary_part(text, 0, @max_text_bytes)) do
      {:incomplete, valid, _rest} -> valid
      valid when is_binary(valid) -> valid
    end
  end

  defp repo, do: Application.fetch_env!(:backplane_memory, :repo)
end
