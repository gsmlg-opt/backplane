defmodule Backplane.Memory.Records.Search do
  @moduledoc """
  Full-text search over `memory_records`.

  Uses `websearch_to_tsquery('simple', ...)` (which never raises on operator
  characters) OR'd with `ILIKE` matches so queries consisting only of
  operators, and CJK text without word separators, still match.
  """

  import Ecto.Query

  alias Backplane.Memory.Embedding.{CircuitBreaker, Profile}
  alias Backplane.Memory.Record

  require Logger

  @default_limit 10
  @max_limit 50
  @default_budget 4000
  @max_terms 10

  @leg_size 50
  @rrf_k 60

  # The base query's first binding is always aliased `m0` by Ecto; the generated
  # tsvector column is not a schema field, so it is referenced by that alias.
  @spec search(String.t(), map()) :: [Record.t()]
  def search(query, filters \\ %{}) when is_binary(query) do
    limit = clamp(filters["limit"], @default_limit, @max_limit)
    budget = clamp(filters["token_budget"], @default_budget, :infinity)

    query
    |> hybrid_or_text(filters, limit)
    |> within_budget(budget)
  end

  @doc "Pages all records matching the admin text query and its filters."
  def page(query, filters, page, size, sorting) do
    base = filtered(filters)

    {matches, ranked} =
      if query == "" do
        {base, base}
      else
        {match(base, query, patterns(query)), text_query(query, filters)}
      end

    total = repo().aggregate(matches, :count, :id)
    page = min(page, max(1, div(total + size - 1, size)))

    rows =
      ranked
      |> page_order(sorting)
      |> offset(^((page - 1) * size))
      |> limit(^size)
      |> repo().all()

    %{records: rows, page: page, total: total}
  end

  defp page_order(query, []) do
    order_by(query, [r], desc: r.observed_at, desc: r.inserted_at, asc: r.id)
  end

  defp page_order(query, sorting) do
    Enum.reduce(sorting, exclude(query, :order_by), fn
      %{"columnId" => "observed_at", "direction" => direction}, query ->
        order_by(query, [r], [{^sort_direction(direction), r.observed_at}])

      %{"columnId" => "kind", "direction" => direction}, query ->
        order_by(query, [r], [{^sort_direction(direction), r.kind}])

      _, query ->
        query
    end)
    |> order_by([r], asc: r.id)
  end

  defp sort_direction("desc"), do: :desc_nulls_first
  defp sort_direction(_), do: :asc_nulls_last

  defp hybrid_or_text(query, filters, limit) do
    case vector_ids(query, filters) do
      {:ok, vector_ids, compatible} ->
        fuse(vector_ids, text_ids(query, filters), compatible, filters, limit)

      :unavailable ->
        query |> text_query(filters) |> limit(^limit) |> repo().all()
    end
  end

  # Shared filter pipeline for both retrieval legs.
  defp filtered(filters) do
    Record
    |> filter_host_collectors(filters)
    |> status_filter(filters["include_inactive"])
    |> filter_equal(:host_id, filters["host_id"])
    |> filter_equal(:agent_id, filters["agent_id"])
    |> filter_equal(:kind, filters["kind"])
    |> filter_equal(:status, filters["status"])
    |> filter_equal(:writer, filters["writer"])
    |> filter_subject(filters["subject"])
    |> filter_time(:since, filters["since"])
    |> filter_time(:until, filters["until"])
  end

  # Ranked by full-text relevance, then by how many query terms the record
  # contains (so fallback hits matching more of the query come first), then by
  # recency.
  defp text_query(query, filters) do
    patterns = patterns(query)

    filters
    |> filtered()
    |> match(query, patterns)
    |> order_by([r],
      desc:
        fragment(
          "ts_rank_cd(m0.search_tsv, websearch_to_tsquery('simple', ?))",
          ^query
        ),
      desc:
        fragment(
          """
          (SELECT count(*) FROM unnest(?::text[]) AS p
           WHERE m0.content ILIKE p OR coalesce(m0.title, '') ILIKE p
              OR EXISTS (SELECT 1 FROM unnest(m0.subject_keys) AS k
                         WHERE substr(k, strpos(k, ':') + 1) ILIKE p
                            OR (strpos(p, ':') > 0 AND k ILIKE p)))
          """,
          type(^patterns, {:array, :string})
        ),
      desc: r.observed_at
    )
  end

  defp text_ids(query, filters) do
    query |> text_query(filters) |> limit(^@leg_size) |> select([r], r.id) |> repo().all()
  end

  # Embeds the query and returns the nearest ids; any problem yields :unavailable so the
  # caller silently uses full-text only (the embed worker carries the warning). A blank
  # query is never embedded and never touches the circuit breaker.
  defp vector_ids(query, filters) do
    if String.trim(query) == "", do: :unavailable, else: nearest_ids(query, filters)
  end

  defp nearest_ids(query, filters) do
    with true <- CircuitBreaker.allow_request?(),
         %Profile{} = profile <- Profile.current(),
         {:ok, [vector]} <- Profile.embed(profile, [query], :query) do
      CircuitBreaker.record_success()
      compatible = Record.compatible_embedding(profile.key, length(vector))

      ids =
        filters
        |> filtered()
        |> where(^compatible)
        |> order_by([r], asc: fragment("? <=> ?", r.embedding, ^Pgvector.new(vector)))
        |> limit(^@leg_size)
        |> select([r], r.id)
        |> repo().all()

      {:ok, ids, compatible}
    else
      skipped when skipped in [false, nil, {:error, :embedding_model_changed}] ->
        :unavailable

      {:error, reason} ->
        CircuitBreaker.record_failure()
        Logger.debug("memory search: embedding unavailable, using full-text: #{inspect(reason)}")
        :unavailable
    end
  end

  # Reciprocal-rank fusion. A record that has no compatible embedding (the embed worker
  # backfills asynchronously) can never appear in the vector leg, which would make
  # even the best full-text hit lose to weaker records found by both legs; such
  # records get their full-text rank as their vector rank too.
  defp fuse(vector_ids, text_ids, compatible, filters, limit) do
    unembedded = unembedded(text_ids, compatible)

    imputed =
      text_ids
      |> Enum.with_index(1)
      |> Enum.filter(fn {id, _rank} -> Map.has_key?(unembedded, id) end)

    scores =
      [vector_ids, text_ids]
      |> Enum.flat_map(fn ids -> Enum.with_index(ids, 1) end)
      |> Enum.concat(imputed)
      |> Enum.reduce(%{}, fn {id, rank}, acc ->
        Map.update(acc, id, 1 / (@rrf_k + rank), &(&1 + 1 / (@rrf_k + rank)))
      end)

    top = scores |> Enum.sort_by(fn {_id, score} -> -score end) |> Enum.take(limit)
    ids = Enum.map(top, &elem(&1, 0))

    by_id =
      filters |> filtered() |> where([r], r.id in ^ids) |> repo().all() |> Map.new(&{&1.id, &1})

    ids |> Enum.map(&Map.get(by_id, &1)) |> Enum.reject(&is_nil/1)
  end

  defp unembedded([], _compatible), do: %{}

  defp unembedded(ids, compatible) do
    Record
    |> where(^dynamic([r], r.id in ^ids and not (^compatible)))
    |> select([r], r.id)
    |> repo().all()
    |> Map.new(&{&1, true})
  end

  @doc false
  def clamp(nil, default, _max), do: default
  def clamp(n, _default, :infinity) when is_integer(n) and n > 0, do: n
  def clamp(n, _default, max) when is_integer(n) and n > 0, do: min(n, max)

  def clamp(n, _default, _max),
    do: raise(ArgumentError, "invalid positive integer: #{inspect(n)}")

  @doc false
  def filter_host_collectors(query, filters) do
    # Historical inventory stays available through explicit management filters.
    if filters["include_inactive"] == true or
         "host_collector" in List.wrap(filters["writer"]) or
         not is_nil(filters["status"]) do
      query
    else
      where(query, [r], r.writer != "host_collector")
    end
  end

  @doc false
  def filter_equal(q, _field, nil), do: q

  def filter_equal(q, field, values) when is_list(values) and field in [:kind, :status, :writer],
    do: where(q, [r], field(r, ^field) in ^values)

  def filter_equal(q, field, value), do: where(q, [r], field(r, ^field) == ^value)

  @doc false
  def filter_time(q, _which, nil), do: q
  def filter_time(q, :since, v), do: where(q, [r], r.observed_at >= ^parse_time!(v))
  def filter_time(q, :until, v), do: where(q, [r], r.observed_at <= ^parse_time!(v))

  defp parse_time!(%DateTime{} = dt), do: dt

  defp parse_time!(v) when is_binary(v) do
    case DateTime.from_iso8601(v) do
      {:ok, dt, _offset} ->
        dt

      {:error, reason} ->
        raise ArgumentError, "invalid ISO 8601 timestamp #{inspect(v)}: #{reason}"
    end
  end

  defp status_filter(q, true), do: q
  defp status_filter(q, _), do: where(q, [r], r.status == "active")

  defp filter_subject(q, nil), do: q

  defp filter_subject(_q, subject) when not is_binary(subject),
    do: raise(ArgumentError, "invalid subject")

  defp filter_subject(q, subject) do
    key = subject |> String.trim() |> String.downcase()
    where(q, [r], ^key in r.subject_keys)
  end

  defp match(q, query, patterns) do
    where(
      q,
      [r],
      fragment("m0.search_tsv @@ websearch_to_tsquery('simple', ?)", ^query) or
        fragment("? ILIKE ANY(?)", r.content, type(^patterns, {:array, :string})) or
        fragment("coalesce(?, '') ILIKE ANY(?)", r.title, type(^patterns, {:array, :string})) or
        fragment(
          # Plain terms match the subject key without its `type:` prefix, so
          # "service" does not match every `service:*` subject; a term that
          # itself contains `:` (e.g. "repo:x") still matches the full key.
          """
          EXISTS (SELECT 1 FROM unnest(?) AS k, unnest(?::text[]) AS p
                  WHERE substr(k, strpos(k, ':') + 1) ILIKE p
                     OR (strpos(p, ':') > 0 AND k ILIKE p))
          """,
          r.subject_keys,
          type(^patterns, {:array, :string})
        )
    )
  end

  defp patterns(query) do
    trimmed = String.trim(query)

    terms =
      trimmed
      |> String.split(~r/\s+/, trim: true)
      |> Enum.filter(&(String.length(&1) >= 2))
      |> Enum.take(@max_terms)

    [trimmed | terms]
    |> Enum.filter(&(String.length(&1) >= 2))
    |> Enum.uniq()
    |> Enum.map(&("%" <> escape_like(&1) <> "%"))
  end

  defp escape_like(s), do: String.replace(s, ~r/[\\%_]/, "\\\\\\0")

  defp within_budget(records, budget) do
    {kept, _} =
      Enum.reduce_while(records, {[], 0}, fn r, {acc, used} ->
        cost = div(String.length(r.content), 3)

        if acc == [] or used + cost <= budget,
          do: {:cont, {[r | acc], used + cost}},
          else: {:halt, {acc, used}}
      end)

    Enum.reverse(kept)
  end

  defp repo, do: Application.fetch_env!(:backplane_memory, :repo)
end
