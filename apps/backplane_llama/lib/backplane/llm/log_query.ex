defmodule Backplane.LLM.LogQuery do
  @moduledoc """
  Query helpers for persisted LLM proxy access records.
  """

  import Ecto.Query

  alias Backplane.Clients.Client
  alias Backplane.LLM.ProxyRequest
  alias Backplane.LLM.Provider
  alias Backplane.Repo

  @api_operations %{
    images: ~w(images/generations images/edits),
    audio: ~w(audio/speech audio/transcriptions audio.speech audio.transcriptions
              audio.preview.speech audio.preview.transcriptions
              realtime/client_secrets realtime/calls realtime.connection
              live/sessions live.connection),
    decisions: ~w(decisions),
    embeddings: ~w(embeddings)
  }
  @separate_operations @api_operations |> Map.values() |> List.flatten()
  @type category :: :llm | :images | :audio | :decisions | :embeddings

  @type filters :: %{
          optional(:category) => category(),
          optional(:provider_id) => binary(),
          optional(:model) => binary(),
          optional(:since) => DateTime.t(),
          optional(:until) => DateTime.t(),
          optional(:outcome) => binary(),
          optional(:trace_id) => binary(),
          optional(:request_id) => binary()
        }

  @type list_opts :: %{
          optional(:limit) => pos_integer(),
          optional(:offset) => non_neg_integer(),
          optional(:cursor) => {DateTime.t(), binary()}
        }

  @type daily_tokens_result :: [
          %{
            date: Date.t(),
            input_tokens: non_neg_integer(),
            cached_tokens: non_neg_integer(),
            output_tokens: non_neg_integer()
          }
        ]

  @type aggregate_result :: %{
          total_requests: non_neg_integer(),
          total_input_tokens: non_neg_integer(),
          total_output_tokens: non_neg_integer(),
          avg_latency_ms: non_neg_integer(),
          by_provider: [
            %{
              provider: binary(),
              requests: non_neg_integer(),
              input_tokens: non_neg_integer(),
              cached_tokens: non_neg_integer(),
              output_tokens: non_neg_integer(),
              alias_calls: non_neg_integer(),
              models: [
                %{
                  model: binary(),
                  requests: non_neg_integer(),
                  input_tokens: non_neg_integer(),
                  cached_tokens: non_neg_integer(),
                  output_tokens: non_neg_integer()
                }
              ]
            }
          ],
          by_model: [
            %{
              model: binary(),
              requests: non_neg_integer(),
              input_tokens: non_neg_integer(),
              output_tokens: non_neg_integer()
            }
          ],
          by_status: %{binary() => non_neg_integer()}
        }

  @doc "Counts retained internal requests for one configured model without reading request bodies."
  def internal_requests(_operation, nil, _since), do: %{total: 0, failed: 0}

  def internal_requests(operation, model, since)
      when operation in ~w(embeddings messages responses) do
    from(l in ProxyRequest,
      where: l.inserted_at >= ^since and l.requested_model == ^model,
      where: l.operation == ^operation and is_nil(l.client_id),
      where: l.metadata["client_name"] == "[internal]",
      select: %{total: count(), failed: filter(count(), l.outcome != "success")}
    )
    |> Repo.one()
  end

  @doc "Lists access records ordered by `(inserted_at, id)` with an optional cursor or offset."
  @spec list(filters(), list_opts()) :: [ProxyRequest.t()]
  def list(filters \\ %{}, opts \\ %{}) do
    limit = Map.get(opts, :limit, 50)
    offset = Map.get(opts, :offset, 0)
    cursor = Map.get(opts, :cursor)

    filters
    |> base_query()
    |> apply_cursor(cursor)
    |> with_client_name()
    |> order_by([l], desc: l.inserted_at, desc: l.id)
    |> offset(^offset)
    |> limit(^limit)
    |> Repo.all()
    |> Enum.map(&with_virtual_fields/1)
  end

  @doc "Counts all persisted access records matching the same filters as the list."
  @spec count(filters()) :: non_neg_integer()
  def count(filters), do: filters |> base_query() |> Repo.aggregate(:count)

  @doc "Gets a single access record by primary key."
  @spec get(binary(), category() | nil) :: ProxyRequest.t() | nil
  def get(id, category \\ nil) do
    case ProxyRequest
         |> where([l], l.id == ^id)
         |> maybe_filter_category(category)
         |> with_client_name()
         |> Repo.one() do
      nil -> nil
      row -> with_virtual_fields(row)
    end
  end

  @doc "Lists access records for a request ID."
  @spec list_by_request_id(String.t(), list_opts()) :: [ProxyRequest.t()]
  def list_by_request_id(request_id, opts \\ %{}) do
    list(%{request_id: request_id}, opts)
  end

  @doc "Lists access records for a trace ID."
  @spec list_by_trace_id(String.t(), list_opts()) :: [ProxyRequest.t()]
  def list_by_trace_id(trace_id, opts \\ %{}) do
    list(%{trace_id: trace_id}, opts)
  end

  @doc "Returns daily token usage for the 30 UTC calendar days ending on today, optionally filtered by log category."
  @spec daily_tokens(Date.t(), category() | nil) :: daily_tokens_result()
  def daily_tokens(today \\ Date.utc_today(), category \\ nil) do
    first_date = Date.add(today, -29)
    since = DateTime.new!(first_date, ~T[00:00:00], "Etc/UTC")
    until = DateTime.new!(Date.add(today, 1), ~T[00:00:00], "Etc/UTC")

    by_date =
      ProxyRequest
      |> maybe_filter_category(category)
      |> where([l], l.inserted_at >= ^since and l.inserted_at < ^until)
      |> group_by([l], fragment("?::date", l.inserted_at))
      |> select([l], %{
        date: type(fragment("?::date", l.inserted_at), :date),
        input_tokens: coalesce(sum(l.input_tokens), 0),
        cached_tokens: coalesce(sum(l.cached_tokens), 0),
        output_tokens: coalesce(sum(l.output_tokens), 0)
      })
      |> Repo.all()
      |> Map.new(&{&1.date, &1})

    first_date
    |> Date.range(today)
    |> Enum.map(fn date ->
      Map.get(by_date, date, %{date: date, input_tokens: 0, cached_tokens: 0, output_tokens: 0})
    end)
  end

  @doc """
  Aggregates usage with optional filters.

  Returns the same shape as `Backplane.LLM.UsageQuery.aggregate/1`.
  """
  @spec aggregate(filters()) :: aggregate_result()
  def aggregate(filters \\ %{}) do
    base = base_query(filters)

    totals =
      base
      |> select([l], %{
        total_requests: count(l.id),
        total_input_tokens: sum(l.input_tokens),
        total_output_tokens: sum(l.output_tokens),
        avg_latency_ms: avg(l.duration_ms)
      })
      |> Repo.one()

    by_model =
      base
      |> group_by([l], l.requested_model)
      |> select([l], %{
        model: l.requested_model,
        requests: count(l.id),
        input_tokens: sum(l.input_tokens),
        output_tokens: sum(l.output_tokens)
      })
      |> order_by([l], l.requested_model)
      |> Repo.all()
      |> Enum.map(fn row ->
        %{
          model: row.model,
          requests: row.requests,
          input_tokens: row.input_tokens || 0,
          output_tokens: row.output_tokens || 0
        }
      end)

    models_by_provider =
      base
      |> join(:left, [l], p in Provider, on: p.id == l.provider_id)
      |> group_by(
        [l, p],
        fragment("coalesce(nullif(?, ''), ?, 'Unknown')", l.provider_name, p.name)
      )
      |> group_by(
        [l, _p],
        fragment(
          "coalesce(nullif(?, ''), nullif(?, ''), 'Unknown')",
          l.resolved_model,
          l.requested_model
        )
      )
      |> select([l, p], %{
        provider: fragment("coalesce(nullif(?, ''), ?, 'Unknown')", l.provider_name, p.name),
        model:
          fragment(
            "coalesce(nullif(?, ''), nullif(?, ''), 'Unknown')",
            l.resolved_model,
            l.requested_model
          ),
        requests: count(l.id),
        input_tokens: sum(l.input_tokens),
        cached_tokens: sum(l.cached_tokens),
        output_tokens: sum(l.output_tokens)
      })
      |> order_by([l, p],
        asc: fragment("coalesce(nullif(?, ''), ?, 'Unknown')", l.provider_name, p.name),
        asc:
          fragment(
            "coalesce(nullif(?, ''), nullif(?, ''), 'Unknown')",
            l.resolved_model,
            l.requested_model
          )
      )
      |> Repo.all()
      |> Enum.group_by(& &1.provider, fn row ->
        %{
          model: row.model,
          requests: row.requests,
          input_tokens: row.input_tokens || 0,
          cached_tokens: row.cached_tokens || 0,
          output_tokens: row.output_tokens || 0
        }
      end)

    by_provider =
      base
      |> join(:left, [l], p in Provider, on: p.id == l.provider_id)
      |> group_by(
        [l, p],
        fragment("coalesce(nullif(?, ''), ?, 'Unknown')", l.provider_name, p.name)
      )
      |> select([l, p], %{
        provider: fragment("coalesce(nullif(?, ''), ?, 'Unknown')", l.provider_name, p.name),
        requests: count(l.id),
        input_tokens: sum(l.input_tokens),
        cached_tokens: sum(l.cached_tokens),
        output_tokens: sum(l.output_tokens),
        alias_calls:
          fragment(
            "count(*) filter (where ? is not null and ? is not null and ? <> ? and ? <> concat_ws('/', coalesce(nullif(?, ''), ?), ?))",
            l.requested_model,
            l.resolved_model,
            l.requested_model,
            l.resolved_model,
            l.requested_model,
            l.provider_name,
            p.name,
            l.resolved_model
          )
      })
      |> order_by([l, p],
        asc: fragment("coalesce(nullif(?, ''), ?, 'Unknown')", l.provider_name, p.name)
      )
      |> Repo.all()
      |> Enum.map(fn row ->
        %{
          provider: row.provider,
          requests: row.requests,
          input_tokens: row.input_tokens || 0,
          cached_tokens: row.cached_tokens || 0,
          output_tokens: row.output_tokens || 0,
          alias_calls: row.alias_calls || 0,
          models: Map.get(models_by_provider, row.provider, [])
        }
      end)

    by_status =
      base
      |> where([l], not is_nil(l.status))
      |> group_by([l], l.status)
      |> select([l], {l.status, count(l.id)})
      |> Repo.all()
      |> Enum.into(%{}, fn {status, count} -> {to_string(status), count} end)

    %{
      total_requests: totals.total_requests || 0,
      total_input_tokens: totals.total_input_tokens || 0,
      total_output_tokens: totals.total_output_tokens || 0,
      avg_latency_ms: round_or_zero(totals.avg_latency_ms),
      by_provider: by_provider,
      by_model: by_model,
      by_status: by_status
    }
  end

  @doc "Aggregates persisted LLM usage by client ID and requested model."
  @spec aggregate_by_client(filters()) :: %{optional(binary()) => map()}
  def aggregate_by_client(filters \\ %{}) do
    filters
    |> base_query()
    |> where([l], not is_nil(l.client_id))
    |> group_by([l], [l.client_id, l.requested_model])
    |> select(
      [l],
      {l.client_id, l.requested_model, count(l.id), sum(l.input_tokens), sum(l.cached_tokens),
       sum(l.output_tokens)}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0))
    |> Map.new(fn {client_id, rows} ->
      models =
        Enum.map(rows, fn {_id, model, requests, input_tokens, cached_tokens, output_tokens} ->
          %{
            model: model || "Unknown",
            requests: requests,
            input_tokens: input_tokens || 0,
            cached_tokens: cached_tokens || 0,
            output_tokens: output_tokens || 0
          }
        end)
        |> Enum.sort_by(& &1.model)

      {client_id, %{requests: Enum.sum(Enum.map(models, & &1.requests)), models: models}}
    end)
  end

  defp base_query(filters) do
    from(l in ProxyRequest)
    |> maybe_filter_category(filters[:category])
    |> maybe_filter_provider(filters[:provider_id])
    |> maybe_filter_model(filters[:model])
    |> maybe_filter_since(filters[:since])
    |> maybe_filter_until(filters[:until])
    |> maybe_filter_outcome(filters[:outcome])
    |> maybe_filter_trace(filters[:trace_id])
    |> maybe_filter_request(filters[:request_id])
  end

  defp maybe_filter_category(query, nil), do: query

  defp maybe_filter_category(query, :llm) do
    where(query, [l], is_nil(l.operation) or l.operation not in ^@separate_operations)
  end

  defp maybe_filter_category(query, category) do
    operations = Map.fetch!(@api_operations, category)
    where(query, [l], l.operation in ^operations)
  end

  defp apply_cursor(query, nil), do: query

  defp apply_cursor(query, {inserted_at, id}) do
    where(
      query,
      [l],
      l.inserted_at < ^inserted_at or (l.inserted_at == ^inserted_at and l.id < ^id)
    )
  end

  defp with_client_name(query) do
    query
    |> join(:left, [l], client in Client, on: client.id == l.client_id)
    |> select_merge([_l, client], %{client_name: client.name})
  end

  defp maybe_filter_provider(query, nil), do: query
  defp maybe_filter_provider(query, id), do: where(query, [l], l.provider_id == ^id)

  defp maybe_filter_model(query, nil), do: query

  defp maybe_filter_model(query, model),
    do: where(query, [l], l.requested_model == ^model)

  defp maybe_filter_since(query, nil), do: query
  defp maybe_filter_since(query, since), do: where(query, [l], l.inserted_at >= ^since)

  defp maybe_filter_until(query, nil), do: query
  defp maybe_filter_until(query, until), do: where(query, [l], l.inserted_at <= ^until)

  defp maybe_filter_outcome(query, nil), do: query

  defp maybe_filter_outcome(query, outcome),
    do: where(query, [l], l.outcome in ^List.wrap(outcome))

  defp maybe_filter_trace(query, nil), do: query
  defp maybe_filter_trace(query, trace_id), do: where(query, [l], l.trace_id == ^trace_id)

  defp maybe_filter_request(query, nil), do: query
  defp maybe_filter_request(query, request_id), do: where(query, [l], l.request_id == ^request_id)

  defp with_virtual_fields(
         %ProxyRequest{client_id: nil, metadata: %{"client_name" => "[internal]"}} = row
       ) do
    %{row | model: row.requested_model, client_name: "[internal]"}
  end

  defp with_virtual_fields(%ProxyRequest{} = row) do
    %{row | model: row.requested_model}
  end

  defp round_or_zero(nil), do: 0

  defp round_or_zero(%Decimal{} = val) do
    val |> Decimal.to_float() |> round()
  end

  defp round_or_zero(val) when is_number(val), do: round(val)
end
