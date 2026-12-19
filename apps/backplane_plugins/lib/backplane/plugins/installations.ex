defmodule Backplane.Plugins.Installations do
  @moduledoc "Global registry assignments, observations and generation-bound receipts."
  import Ecto.Query
  alias Backplane.{Plugins, Repo}
  alias Backplane.Plugins.{Installation, Plugin, Release, Revocation, Source}

  def list(opts \\ []) do
    Installation
    |> filter(opts)
    |> order_by([i], [i.target, i.plugin_id])
    |> Repo.all()
  end

  def revocations(opts \\ []) do
    Revocation
    |> filter(opts)
    |> order_by([r], desc: r.inserted_at)
    |> Repo.all()
  end

  def release_options(opts) do
    query = filter(Release, opts)

    Repo.all(
      from r in query,
        join: p in Plugin,
        on: p.id == r.plugin_id,
        where: p.enabled and not is_nil(r.published_at),
        order_by: [p.identity, desc: r.published_at],
        select: %{id: r.id, plugin_id: p.id, name: p.identity, version: r.upstream_version}
    )
  end

  defp filter(schema, opts) do
    Enum.reduce(opts, schema, fn
      {:target, target}, q -> where(q, [i], i.target == ^target)
      {:plugin_id, id}, q -> where(q, [i], i.plugin_id == ^id)
      _, q -> q
    end)
  end

  def set_desired(target, plugin_id, release_id, attrs \\ %{}) do
    with {:ok, plugin_id} <- Ecto.UUID.cast(plugin_id),
         {:ok, release_id} <- Ecto.UUID.cast(release_id),
         {:ok, enabled} when is_boolean(enabled) <-
           Ecto.Type.cast(:boolean, value(attrs, :enabled, true)) do
      Repo.transact(fn ->
        # Acquire locks in the same order as source deletion. The plugin lock
        # serializes creation even when there is no assignment row to lock.
        source = from p in Plugin, where: p.id == ^plugin_id, select: p.source_id
        Repo.one(from s in Source, where: s.id in subquery(source), lock: "FOR SHARE")
        Repo.one(from p in Plugin, where: p.id == ^plugin_id, lock: "FOR UPDATE")

        current =
          Repo.one(
            from i in Installation,
              where: i.target == ^target and i.plugin_id == ^plugin_id,
              lock: "FOR UPDATE"
          )

        with :ok <- expected(current, Map.get(attrs, :expected)),
             :ok <- available(current, enabled, plugin_id, release_id) do
          assign(current, target, plugin_id, release_id, enabled)
        end
      end)
    else
      _ -> {:error, :invalid_installation}
    end
  end

  defp expected(_, nil), do: :ok
  defp expected(nil, :new), do: :ok
  defp expected(%{id: id, generation: generation}, {id, generation}), do: :ok
  defp expected(_, _), do: {:error, :stale_assignment}

  # Disabling an existing assignment must still work after it is withdrawn.
  defp available(%{desired_release_id: id}, false, _, id), do: :ok

  defp available(_, _, plugin_id, release_id) do
    with {:ok, _} <- Plugins.resolve(plugin_id, release_id), do: :ok
  end

  defp assign(%{desired_release_id: id, enabled: enabled} = current, _, _, id, enabled),
    do: {:ok, current}

  defp assign(current, target, plugin_id, release_id, enabled) do
    changeset =
      Installation.changeset(current || %Installation{}, %{
        target: target,
        plugin_id: plugin_id,
        desired_release_id: release_id,
        enabled: enabled,
        status: "pending"
      })

    if current do
      changeset
      |> Ecto.Changeset.put_change(:generation, current.generation + 1)
      |> Repo.update()
    else
      Repo.insert(changeset)
    end
  end

  def report(id, attrs, target \\ :operator) do
    locked(Installation, id, fn i ->
      with :ok <- authorize(i, target) do
        cond do
          value(attrs, :generation, :legacy) == :legacy ->
            # A legacy observation cannot override a versioned receipt.
            if i.reported_generation == i.generation, do: {:ok, i}, else: record(i, attrs, nil)

          not matches?(i, attrs) ->
            stale()

          true ->
            record(i, attrs, i.generation)
        end
      end
    end)
  end

  defp locked(schema, id, fun) do
    Repo.transact(fn ->
      with {:ok, id} <- Ecto.UUID.cast(id),
           %{} = row <- Repo.one(from row in schema, where: row.id == ^id, lock: "FOR UPDATE") do
        fun.(row)
      else
        _ -> {:error, :not_found}
      end
    end)
  end

  defp authorize(%{target: target}, owner) when owner in [:operator, target], do: :ok
  defp authorize(_, _), do: {:error, :wrong_target}

  defp matches?(row, attrs) do
    value(attrs, :assignment_id) == row.id and value(attrs, :target) == row.target and
      value(attrs, :plugin_id) == row.plugin_id and value(attrs, :generation) === row.generation
  end

  defp stale do
    :telemetry.execute([:backplane, :plugins, :stale_receipt], %{count: 1}, %{})
    {:error, :stale_assignment}
  end

  defp record(i, attrs, generation) do
    actual = value(attrs, :actual_release_id, i.actual_release_id)

    with :ok <- check_actual(i.plugin_id, actual),
         {:ok, confirmed} <- confirmation(i, attrs, generation) do
      # Keep older disables deliverable until the replacement is actually applied.
      # An offline client may still be running the retired incarnation.
      if confirmed && i.confirmed_generation != confirmed do
        from(r in Revocation,
          where: r.target == ^i.target and r.plugin_id == ^i.plugin_id and r.status == "pending"
        )
        |> Repo.update_all(set: [status: "superseded", updated_at: DateTime.utc_now()])
      end

      i
      |> Installation.changeset(%{
        actual_release_id: actual,
        status: value(attrs, :status, "installed"),
        actual_enabled: value(attrs, :actual_enabled, value(attrs, :enabled, i.actual_enabled)),
        components: safe_components(value(attrs, :components, i.components)),
        diagnostics: safe_diagnostics(value(attrs, :diagnostics, i.diagnostics)),
        reported_at: DateTime.utc_now()
      })
      |> Ecto.Changeset.put_change(:reported_generation, generation)
      |> Ecto.Changeset.put_change(:confirmed_generation, confirmed)
      |> Repo.update()
    end
  end

  defp confirmation(_, _, nil), do: {:ok, nil}

  defp confirmation(i, attrs, generation) do
    case {value(attrs, :status), value(attrs, :actual_enabled), value(attrs, :actual_release_id)} do
      {status, true, release}
      when status in ["installed", "enabled"] and i.enabled and release == i.desired_release_id ->
        {:ok, generation}

      {"disabled", false, id} when not i.enabled and is_binary(id) ->
        {:ok, generation}

      {"absent", false, nil} when not i.enabled ->
        if value(attrs, :actual_release_id, :missing) == nil,
          do: {:ok, generation},
          else: {:error, :invalid_report}

      {status, _, _} when status in ["failed", "partial"] ->
        {:ok, nil}

      _ ->
        {:error, :invalid_report}
    end
  end

  @doc "Retire the assignment while preserving the disable request for offline consumers."
  def revoke(id, generation) do
    locked(Installation, id, fn i ->
      if i.generation == generation do
        enqueue([i])
        Repo.delete(i)
      else
        stale()
      end
    end)
  end

  @doc "Call inside the transaction holding the source lock, before cascading deletion."
  def revoke_source(source_id) do
    query =
      from i in Installation,
        join: p in Plugin,
        on: p.id == i.plugin_id,
        where: p.source_id == ^source_id,
        order_by: i.id,
        select: map(i, [:id, :target, :plugin_id, :generation]),
        lock: "FOR UPDATE"

    enqueue(Repo.all(query))
  end

  defp enqueue(rows) do
    now = DateTime.utc_now()

    records =
      Enum.map(rows, fn i ->
        %{
          id: i.id,
          target: i.target,
          plugin_id: i.plugin_id,
          generation: i.generation + 1,
          inserted_at: now,
          updated_at: now
        }
      end)

    records |> Enum.chunk_every(1_000) |> Enum.each(&Repo.insert_all(Revocation, &1))

    Repo.delete_all(
      from r in Revocation,
        where:
          r.inserted_at < ago(180, "day") or
            (r.status != "pending" and r.updated_at < ago(30, "day"))
    )

    :ok
  end

  def pending(target) when is_binary(target), do: Repo.all(pending_query(target))

  defp pending_query(target) do
    from r in Revocation,
      where: r.target == ^target and r.status == "pending" and r.inserted_at >= ago(180, "day"),
      order_by: r.id
  end

  @doc "Page by UUID, so even permanently unacknowledged work cannot starve later requests."
  def pending(target, cursor) when is_binary(target) do
    query = limit(pending_query(target), 101)

    case cursor do
      nil ->
        pending_page(query)

      id when is_binary(id) and byte_size(id) == 36 ->
        case Ecto.UUID.cast(id) do
          {:ok, uuid} -> pending_page(where(query, [r], r.id > ^uuid))
          _ -> {:error, :invalid_cursor}
        end

      _ ->
        {:error, :invalid_cursor}
    end
  end

  defp pending_page(query) do
    {rows, rest} = query |> Repo.all() |> Enum.split(100)
    cursor = if rest != [], do: List.last(rows).id
    :telemetry.execute([:backplane, :plugins, :revocations], %{pending: length(rows)}, %{})
    {:ok, rows, cursor}
  end

  def acknowledge(id, attrs, target) when is_binary(target) do
    locked(Revocation, id, fn r ->
      status = value(attrs, :status)

      with :ok <- authorize(r, target) do
        cond do
          not matches?(r, attrs) or r.status not in ["pending", status] ->
            stale()

          not disabled_result?(status, attrs) ->
            {:error, :invalid_report}

          r.status == status ->
            {:ok, r}

          true ->
            Repo.update(Ecto.Changeset.change(r, status: status))
        end
      end
    end)
  end

  defp disabled_result?(status, attrs) do
    case {status, value(attrs, :actual_enabled), value(attrs, :actual_release_id, :missing)} do
      {"absent", false, nil} -> true
      {"disabled", false, id} -> match?({:ok, _}, Ecto.UUID.cast(id))
      _ -> false
    end
  end

  defp value(map, key, default \\ nil),
    do: Map.get(map, key, Map.get(map, to_string(key), default))

  defp safe_components(components) when is_map(components) do
    Map.new(components, fn {name, report} ->
      status = if is_map(report), do: value(report, :status), else: report

      status =
        if is_binary(status) or is_atom(status),
          do: to_string(status || "unavailable"),
          else: "unavailable"

      status =
        if status in ~w(ready available unavailable pending installed enabled disabled failed authentication_required),
          do: status,
          else: "unavailable"

      {to_string(name), %{"status" => status}}
    end)
  end

  defp safe_components(_), do: %{}

  defp safe_diagnostics(diagnostics) when is_list(diagnostics) do
    Enum.map(diagnostics, fn _ ->
      %{"code" => "consumer_report", "message" => "Consumer reported a component issue"}
    end)
  end

  defp safe_diagnostics(_), do: []

  defp check_actual(_plugin_id, nil), do: :ok

  defp check_actual(plugin_id, release_id) do
    with {:ok, id} <- Ecto.UUID.cast(release_id),
         true <-
           Repo.exists?(
             from r in Release,
               where: r.id == ^id and r.plugin_id == ^plugin_id and not is_nil(r.published_at)
           ) do
      :ok
    else
      _ -> {:error, :not_found}
    end
  end
end
