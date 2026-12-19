defmodule Backplane.Memory.HostSnapshots do
  @moduledoc """
  Operator-only maintenance of facts produced by pre-upgrade collectors.

  No ingest path calls this module. Preview a host one page at a time, review
  the metadata, and pass an explicit selection to retire/1. Keep its receipt
  for restore/1. Neither operation deletes events, vectors or snapshot state.
  """

  import Ecto.Query

  alias Backplane.Memory.Events.Event
  alias Backplane.Memory.HostSnapshots.Facts
  alias Backplane.Memory.Record

  @page_size 100
  @prefix "host snapshot retirement "

  @doc false
  def retired?(%Record{
        writer: "host_collector",
        status: "forgotten",
        forgotten_reason: @prefix <> _
      }),
      do: true

  def retired?(_), do: false

  @doc "Read-only counts by host, provenance, property and status, including inactive records."
  def inventory(host_id) when is_binary(host_id) do
    Record
    |> where([r], r.host_id == ^host_id and r.writer == "host_collector")
    |> group_by([r], [r.host_id, r.writer, r.integration, r.kind, r.property, r.status])
    |> select([r], %{
      host_id: r.host_id,
      writer: r.writer,
      integration: r.integration,
      kind: r.kind,
      property: r.property,
      status: r.status,
      count: count(r.id)
    })
    |> repo().all()
  end

  @doc "Read-only, ordered by id. Pass the last id as the next cursor."
  def preview(host_id, after_id \\ nil) when is_binary(host_id) do
    Record
    |> where([r], r.host_id == ^host_id and r.writer == "host_collector" and r.status == "active")
    |> then(fn q -> if after_id, do: where(q, [r], r.id > ^after_id), else: q end)
    |> order_by([r], asc: r.id)
    |> limit(@page_size)
    |> repo().all()
    |> review()
  end

  @doc "Retire only reviewed, unchanged facts. The receipt contains no record text."
  def retire(rows) when is_list(rows) and length(rows) <= @page_size do
    batch = Ecto.UUID.generate()
    selected = Enum.filter(rows, &(&1.review == :eligible))

    repo().transaction(fn ->
      updated =
        change(selected, "active", nil,
          status: "forgotten",
          forgotten_at: DateTime.utc_now(),
          forgotten_reason: @prefix <> batch
        )

      %{batch: batch, rows: updated}
    end)
  end

  @doc "Restore only unchanged members of this batch, skipping subsequent user actions."
  def restore(%{batch: batch, rows: rows}) when is_binary(batch) and length(rows) <= @page_size do
    repo().transaction(fn ->
      change(rows, "forgotten", @prefix <> batch,
        status: "active",
        forgotten_at: nil,
        forgotten_reason: nil
      )
    end)
  end

  # Lock in a stable order, then recheck provenance, conflicts and the preview version.
  defp change(rows, status, reason, attrs) do
    versions = Map.new(rows, &{&1.id, &1.updated_at})
    ids = Map.keys(versions)

    eligible =
      Record
      |> where([r], r.id in ^ids and r.writer == "host_collector" and r.status == ^status)
      |> then(fn q ->
        if reason, do: where(q, [r], r.forgotten_reason == ^reason), else: q
      end)
      |> order_by([r], asc: r.id)
      |> lock("FOR UPDATE")
      |> repo().all()
      |> Enum.filter(&(&1.updated_at == versions[&1.id]))
      |> review()
      |> eligible_ids()

    {_, changed} =
      Record
      |> where([r], r.id in ^eligible)
      |> select([r], %{id: r.id, updated_at: r.updated_at})
      |> repo().update_all(set: Keyword.put(attrs, :updated_at, DateTime.utc_now()))

    Enum.map(
      changed,
      &Map.merge(&1, %{previous_status: status, previous_updated_at: versions[&1.id]})
    )
  end

  defp eligible_ids(rows), do: for(%{review: :eligible, id: id} <- rows, do: id)

  defp review(rows) do
    ids = for %{source_event_ids: [id]} <- rows, do: id

    sources =
      Event
      |> where(
        [e],
        e.id in ^ids and e.event_type == "host.snapshot.collected" and
          e.integration == "host_collector"
      )
      |> select([e], {e.id, e.host_id, e.payload})
      |> repo().all()
      |> Map.new(fn {id, host, payload} -> {id, {host, payload}} end)

    conflicts = conflicts(rows)

    Enum.map(rows, fn row ->
      related = Map.get(conflicts, row.id, [])

      result =
        cond do
          related != [] -> :conflict
          not verified?(row, sources) -> :unverified
          true -> :eligible
        end

      row
      |> Map.take([:id, :host_id, :property, :updated_at])
      |> Map.merge(%{review: result, related: related})
    end)
  end

  # Match a reconstructed legacy fact. Missing or malformed evidence needs manual review.
  defp verified?(
         %Record{
           kind: "fact",
           integration: "host_collector",
           host_id: host,
           source_event_ids: [id]
         } = row,
         sources
       )
       when is_binary(host) do
    with {^host, payload} <- sources[id],
         {:ok, snapshot} <- Facts.validate(payload) do
      Enum.any?(snapshot.items, fn item ->
        Facts.facts(host, snapshot.collector, item, snapshot.host_label)
        |> Enum.any?(fn fact ->
          fact.property == row.property and fact.subject_keys == row.subject_keys and
            fact.content == row.content
        end)
      end)
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  defp verified?(_, _), do: false

  # Include links to displaced records so operators can inspect their history.
  defp conflicts(rows) do
    ids = Enum.map(rows, & &1.id)

    from(r in Record,
      join: other in Record,
      on:
        other.superseded_by == r.id or
          (other.kind == "fact" and other.writer != "host_collector" and
             other.subject_keys == r.subject_keys and other.property == r.property),
      where: r.id in ^ids,
      order_by: other.id,
      select: {r.id, %{id: other.id, writer: other.writer, superseded_by: other.superseded_by}}
    )
    |> repo().all()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp repo, do: Application.fetch_env!(:backplane_memory, :repo)
end
