defmodule Backplane.Admin.Audit do
  @moduledoc """
  Append-only admin operation records; no payloads or secrets.

  Completion actions follow successful mutation results. `*_start`, `*_enqueue`
  and `*_requested` actions record initiation or acknowledgement, not completion.
  Persistence failures are logged or raised, never silently treated as durable.
  """
  import Ecto.Query
  require Logger
  alias Backplane.Admin.Audit.Event
  alias Backplane.Repo

  def record(action, target_type, target_id \\ nil) do
    changeset =
      Ecto.Changeset.change(%Event{},
        action: action,
        target_type: target_type,
        target_id: if(is_nil(target_id), do: nil, else: to_string(target_id))
      )
      |> Ecto.Changeset.validate_required([:action, :target_type])

    case Repo.insert(changeset) do
      {:ok, event} ->
        {:ok, event}

      {:error, _} = error ->
        Logger.error("Admin audit persistence failed for #{action} (#{target_type})")
        error
    end
  end

  def list(filters \\ %{}, opts \\ []) do
    limit = opts |> Keyword.get(:limit, 50) |> max(1) |> min(1_000)
    offset = Keyword.get(opts, :offset, 0)

    filters
    |> matching_events()
    |> before(Keyword.get(opts, :cursor))
    |> order_by([e], desc: e.inserted_at, desc: e.id)
    |> offset(^offset)
    |> limit(^limit)
    |> Repo.all()
  end

  def count(filters), do: filters |> matching_events() |> Repo.aggregate(:count)

  defp matching_events(filters) do
    query =
      Enum.reduce([:action, :target_type, :target_id], from(e in Event), fn key, query ->
        case filters[key] do
          value when is_binary(value) and value != "" ->
            where(query, [e], field(e, ^key) == ^value)

          _ ->
            query
        end
      end)

    query =
      if filters[:since], do: where(query, [e], e.inserted_at >= ^filters.since), else: query

    if filters[:until], do: where(query, [e], e.inserted_at <= ^filters.until), else: query
  end

  defp before(query, {time, id}) do
    where(query, [e], e.inserted_at < ^time or (e.inserted_at == ^time and e.id < ^id))
  end

  defp before(query, nil), do: query
end
