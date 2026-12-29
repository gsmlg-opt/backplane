defmodule Backplane.Memory.AdminQueries do
  @moduledoc "Bounded read-only queries for the admin Memory pages."

  import Ecto.Query

  alias Backplane.Memory.{Config, Distillation, Distillations, ModelRoutes}
  alias Backplane.Memory.Embedding.{CircuitBreaker, Profile}
  alias Backplane.Memory.Events.Event
  alias Backplane.Memory.Projections.ProjectedSession
  alias Backplane.Memory.Record

  @doc "Non-collector records keyed by `{kind, status}`."
  @spec record_counts() :: %{{String.t(), String.t()} => non_neg_integer()}
  def record_counts do
    Record
    |> where([r], r.writer != "host_collector")
    |> group_by([r], [r.kind, r.status])
    |> select([r], {{r.kind, r.status}, count(r.id)})
    |> repo().all()
    |> Map.new()
  end

  @doc "Content-free counts and route checks. Opening the overview never calls a model."
  def overview(now \\ DateTime.utc_now()) do
    since = DateTime.add(now, -86_400)
    profile = Profile.current()
    model = Config.llm_model()
    api = Config.llm_api()
    embedding = profile && profile.name

    %{
      enabled: Config.service_enabled?(),
      records: record_health(profile),
      events: event_health(since),
      sessions: session_health(),
      distillation: Distillations.counts(),
      processing: %{
        name: model,
        api: api,
        route: ModelRoutes.processing_route(api, model),
        requests: Backplane.LLM.LogQuery.internal_requests(api, model, since)
      },
      embedding: %{
        name: embedding,
        routed: not is_nil(profile && profile.model),
        dimensions: profile && profile.dimensions,
        circuit: CircuitBreaker.state(profile),
        requests: Backplane.LLM.LogQuery.internal_requests("embeddings", embedding, since)
      }
    }
  end

  defp record_health(profile) do
    eligible = dynamic([r], r.writer != "host_collector" and r.status == "active")

    compatible =
      if profile && profile.model && profile.dimensions do
        matches = Record.compatible_embedding(profile.key, profile.dimensions)
        dynamic([r], ^eligible and ^matches)
      else
        dynamic(false)
      end

    counts =
      Record
      |> select(
        ^%{
          searchable: dynamic([r], filter(count(), ^eligible)),
          compatible: dynamic([r], filter(count(), ^compatible)),
          collectors: dynamic([r], filter(count(), r.writer == "host_collector")),
          distilled:
            dynamic([r], filter(count(), r.writer == "memory_agent" and r.status == "active"))
        }
      )
      |> repo().one()

    Map.put(counts, :pending, counts.searchable - counts.compatible)
  end

  defp event_health(since) do
    # Only captured session events count as agent activity. A snapshot,
    # maintenance heartbeat or locally generated timeout is not an agent input.
    captured =
      dynamic(
        [e],
        not is_nil(e.session_id) and
          e.event_type not in [
            "host.snapshot.collected",
            "agent.session.abandoned",
            "heartbeat.triggered"
          ] and
          not is_nil(e.agent_id)
      )

    Event
    |> select(
      ^%{
        agents: dynamic([e], filter(count(), ^captured and e.inserted_at >= ^since)),
        snapshots:
          dynamic(
            [e],
            filter(count(), e.event_type == "host.snapshot.collected" and e.inserted_at >= ^since)
          ),
        last_agent: dynamic([e], filter(max(e.inserted_at), ^captured))
      }
    )
    |> repo().one()
  end

  defp session_health do
    from(s in ProjectedSession,
      left_join: d in Distillation,
      on: d.subject_id == s.subject_id,
      select: %{
        open: filter(count(), s.status == "active"),
        missing: filter(count(), s.status in ["completed", "abandoned"] and is_nil(d.subject_id)),
        gaps: filter(count(), s.gap_count > 0)
      }
    )
    |> repo().one()
  end

  @doc "Page captured metadata without loading envelopes, payloads or tool output."
  def events_page(filters, page, size) do
    Event
    |> history_filters(filters)
    |> filter_enum(:event_type, filters["event_type"])
    |> order_by([e], desc: e.occurred_at, desc: e.inserted_at, desc: e.id)
    |> select(
      [e],
      map(e, [:id, :event_type, :host_id, :agent_id, :integration, :session_id, :occurred_at])
    )
    |> history_page(page, size)
  end

  @doc "Page sessions, including those that predate the distillation queue."
  def sessions_page(filters, page, size) do
    from(s in ProjectedSession,
      left_join: d in Distillation,
      on: d.subject_id == s.subject_id,
      order_by: [desc: s.last_event_at, asc: s.subject_id],
      select: %{session: s, distillation: d}
    )
    |> history_filters(filters)
    |> filter_enum(:status, filters["status"])
    |> distillation_filter(filters["distillation"])
    |> history_page(page, size)
    |> Map.update!(:rows, &session_counts/1)
  end

  defp history_filters(query, filters) do
    fields = [:session_id, :host_id, :agent_id, :integration]

    query =
      Enum.reduce(fields, query, fn field, acc ->
        case filters[Atom.to_string(field)] do
          nil -> acc
          value -> where(acc, [row], ilike(field(row, ^field), ^pattern(value)))
        end
      end)

    if value = filters["q"] do
      match =
        Enum.reduce(fields, dynamic(false), fn field, acc ->
          dynamic([row], ^acc or ilike(field(row, ^field), ^pattern(value)))
        end)

      where(query, ^match)
    else
      query
    end
  end

  defp pattern(value), do: "%" <> String.replace(value, ~r/[\\%_]/, fn c -> "\\" <> c end) <> "%"

  defp filter_enum(query, _, nil), do: query

  defp filter_enum(query, field, values),
    do: where(query, [row], field(row, ^field) in ^List.wrap(values))

  defp distillation_filter(query, nil), do: query

  defp distillation_filter(query, values),
    do: where(query, [_s, d], coalesce(d.status, "missing") in ^List.wrap(values))

  defp history_page(query, page, size) do
    size = size |> max(1) |> min(1_000)
    total = repo().aggregate(query, :count)
    page = page |> max(1) |> min(max(1, div(total + size - 1, size)))
    rows = query |> offset(^((page - 1) * size)) |> limit(^size) |> repo().all()
    %{rows: rows, total: total, page: page}
  end

  defp session_counts([]), do: []

  defp session_counts(rows) do
    session_ids = Enum.map(rows, & &1.session.session_id)
    hosts = Enum.map(rows, & &1.session.host_id)

    counts =
      Event
      |> where([e], e.session_id in ^session_ids and e.host_id in ^hosts)
      |> group_by([e], [e.host_id, e.session_id])
      |> select([e], {{e.host_id, e.session_id}, count()})
      |> repo().all()
      |> Map.new()

    Enum.map(rows, fn %{session: s} = row ->
      Map.put(row, :event_count, Map.get(counts, {s.host_id, s.session_id}, 0))
    end)
  end

  defp repo, do: Application.fetch_env!(:backplane_memory, :repo)
end
