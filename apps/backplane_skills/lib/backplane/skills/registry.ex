defmodule Backplane.Skills.Registry do
  @moduledoc """
  Local discovery index of enabled skills. Only the supervised owner writes ETS.
  Explicit refreshes read on the caller's connection. Background refreshes follow
  the committed protocol journal and occasionally reconcile non-protocol fields.
  """

  use GenServer

  import Ecto.Query
  require Logger

  alias Backplane.Repo
  alias Backplane.Skills.{ProtocolChanges, Publication, Revision, Skill}

  require Publication

  @table :backplane_skills
  @reconcile_ms :timer.minutes(5)
  @summary_fields ~w(id slug name description tags category version license homepage content_hash archive_ref size_bytes file_count)a
  @extra_fields ~w(content author meta source_kind source_uri source_rev)a

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :set, :protected, read_concurrency: true])
    index = new_index()
    version = make_ref()
    :ets.insert(@table, {:current, index, version})
    _ = ProtocolChanges.subscribe()
    Process.send_after(self(), :reconcile, @reconcile_ms)

    state = %{
      index: index,
      version: version,
      generation: nil,
      timer: nil,
      task: nil,
      dirty: false,
      reconcile: true
    }

    {:ok, schedule(state, 0)}
  end

  @impl true
  def handle_info(:reconcile, state) do
    Process.send_after(self(), :reconcile, @reconcile_ms)
    {:noreply, schedule(%{state | reconcile: true}, 0)}
  end

  def handle_info(:skill_protocol_changed, state), do: {:noreply, schedule(state, 50)}
  def handle_info(:skill_protocol_unavailable, state), do: {:noreply, schedule(state, 1_000)}

  def handle_info(:sync, state) do
    generation = unless state.reconcile, do: state.generation

    task =
      Task.Supervisor.async_nolink(Backplane.Skills.IndexSupervisor, fn ->
        follow(generation)
      end)

    {:noreply,
     %{state | timer: nil, task: {task.ref, state.version}, dirty: false, reconcile: false}}
  end

  def handle_info({ref, result}, %{task: {ref, version}} = state) do
    Process.demonitor(ref, [:flush])
    state = %{state | task: nil}

    case result do
      _ when state.version != version ->
        {:noreply, schedule(state, 50)}

      :changed ->
        {:noreply, schedule(%{state | reconcile: true}, 50)}

      {:error, _} ->
        {:noreply, schedule(%{state | reconcile: true}, 5_000)}

      {generation, ids, rows} ->
        state = publish(state, generation, ids, rows)
        {:noreply, if(state.dirty, do: schedule(state, 50), else: state)}
    end
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{task: {ref, _}} = state) do
    Logger.warning("Skill discovery refresh failed, retrying")
    {:noreply, schedule(%{state | task: nil, reconcile: true}, 5_000)}
  end

  defp schedule(%{task: task} = state, _) when not is_nil(task), do: %{state | dirty: true}

  defp schedule(%{timer: nil} = state, ms),
    do: %{state | timer: Process.send_after(self(), :sync, ms)}

  defp schedule(state, _), do: state

  defp follow(generation) do
    # Recheck the opaque journal token after reading rows. A concurrent multi-row
    # commit must never contribute only the IDs that were in an older delta.
    case ProtocolChanges.since(generation) do
      {:ok, %{generation: next, skill_ids: ids}} -> checked_rows(next, ids)
      {:reset, next} -> checked_rows(next, :all)
      {:error, _} = error -> error
    end
  end

  defp checked_rows(generation, ids) do
    result = rows(ids)

    if ProtocolChanges.current() == {:ok, generation},
      do: {generation, ids, result},
      else: :changed
  end

  @doc """
  Publish a complete snapshot synchronously. In an outer transaction reads use
  that connection directly and only a committed change may reach the shared ETS.
  """
  @spec refresh() :: :ok
  def refresh do
    if Repo.in_transaction?(), do: :ok, else: refresh_committed()
  end

  defp refresh_committed do
    {_, version} = current()
    before = ProtocolChanges.current()
    rows = rows(:all)

    # One SQL query sees the full set even if the listener is briefly down.
    # An unavailable or changing generation forces a new full sync.
    generation =
      case before do
        {:ok, token} -> if ProtocolChanges.current() == before, do: token
        _ -> nil
      end

    case GenServer.call(__MODULE__, {:publish, version, generation, rows}, :infinity) do
      :ok -> :ok
      :stale -> refresh_committed()
    end
  end

  @impl true
  def handle_call({:publish, version, generation, rows}, _, %{version: version} = state) do
    next = publish(state, generation, :all, rows)
    {:reply, :ok, if(is_nil(generation), do: schedule(next, 50), else: next)}
  end

  def handle_call({:publish, _, _, _}, _, state), do: {:reply, :stale, state}

  defp new_index, do: :ets.new(:skill_index, [:set, :protected, read_concurrency: true])

  defp publish(state, generation, :all, rows) do
    index = new_index()
    :ets.insert(index, rows)
    switch(state, index, generation)
  end

  defp publish(state, generation, [], []), do: %{state | generation: generation}

  defp publish(state, generation, ids, rows) do
    # Insert replacements and tombstones in one operation. Readers ignore
    # tombstones while the owner removes them.
    removed = ids -- Enum.map(rows, &elem(&1, 0))
    :ets.insert(state.index, rows ++ Enum.map(removed, &{&1, :deleted}))
    Enum.each(removed, &:ets.delete(state.index, &1))
    switch(state, state.index, generation)
  end

  defp switch(state, index, generation) do
    version = make_ref()
    :ets.insert(@table, {:current, index, version})
    if index != state.index, do: :ets.delete(state.index)
    %{state | index: index, generation: generation, version: version}
  end

  defp current do
    [{:current, index, version}] = :ets.lookup(@table, :current)
    {index, version}
  end

  defp read(fun) do
    {index, _} = snapshot = current()

    try do
      result = fun.(index)
      if current() == snapshot, do: result, else: read(fun)
    rescue
      error in ArgumentError ->
        if current() == snapshot, do: reraise(error, __STACKTRACE__), else: read(fun)
    end
  end

  defp rows([]), do: []

  defp rows(ids) do
    query =
      from s in Skill,
        left_join: r in Revision,
        on: r.skill_id == s.id and r.revision == s.current_revision,
        where: s.enabled,
        select: {s, Publication.disable_model_invocation(s, r)}

    query = if ids == :all, do: query, else: where(query, [s], s.id in ^ids)

    Enum.map(Repo.all(query), fn {skill, manual} ->
      {skill.id, Map.take(skill, @summary_fields), manual, Map.take(skill, @extra_fields)}
    end)
  end

  defp summaries(include_manual?) do
    if Repo.in_transaction?() do
      for {_, summary, manual, _} <- rows(:all), include_manual? or not manual, do: summary
    else
      manual = if include_manual?, do: :_, else: false
      read(fn index -> :ets.select(index, [{{:_, :"$1", manual, :_}, [], [:"$1"]}]) end)
    end
  end

  @doc "List all skills, optionally filtering by tags."
  @spec list(keyword()) :: [map()]
  def list(opts \\ []), do: maybe_filter_tags(summaries(true), Keyword.get(opts, :tags, []))

  @doc "Search model-visible skills. Management searches can include manual skills."
  @spec search(String.t(), keyword()) :: [map()]
  def search(query, opts \\ []) do
    terms = query |> String.downcase() |> String.split(~r/\s+/, trim: true)

    summaries(Keyword.get(opts, :include_manual, false))
    |> maybe_filter_tags(Keyword.get(opts, :tags, []))
    |> Enum.map(fn entry -> {entry, score_skill(entry, terms)} end)
    |> Enum.filter(fn {_entry, score} -> score > 0 end)
    |> Enum.sort_by(fn {entry, score} -> {-score, entry.id} end)
    |> Enum.take(Keyword.get(opts, :limit, 10))
    |> Enum.map(&elem(&1, 0))
  end

  @spec fetch(String.t()) :: {:ok, map()} | {:error, :not_found}
  def fetch(id) do
    result = if Repo.in_transaction?(), do: rows([id]), else: read(&:ets.lookup(&1, id))

    case result do
      [{^id, summary, manual, extra}] ->
        {:ok, summary |> Map.merge(extra) |> Map.put(:disable_model_invocation, manual)}

      _ ->
        {:error, :not_found}
    end
  end

  @spec count() :: non_neg_integer()
  def count do
    if Repo.in_transaction?(),
      do: Repo.aggregate(from(s in Skill, where: s.enabled), :count),
      else: read(&:ets.info(&1, :size))
  end

  defp score_skill(entry, terms) do
    name_down = String.downcase(entry.name)
    desc_down = String.downcase(entry.description || "")
    tags_down = Enum.map(entry.tags || [], &String.downcase/1)

    Enum.reduce(terms, 0, fn term, acc ->
      name_score = if String.contains?(name_down, term), do: 3, else: 0
      tag_score = if Enum.any?(tags_down, &String.contains?(&1, term)), do: 2, else: 0
      desc_score = if String.contains?(desc_down, term), do: 1, else: 0
      acc + name_score + tag_score + desc_score
    end)
  end

  defp maybe_filter_tags(entries, []), do: entries

  defp maybe_filter_tags(entries, tags) do
    tag_set = MapSet.new(tags)

    Enum.filter(entries, fn entry ->
      entry_tags = Map.get(entry, :tags, []) |> MapSet.new()
      MapSet.subset?(tag_set, entry_tags)
    end)
  end
end
