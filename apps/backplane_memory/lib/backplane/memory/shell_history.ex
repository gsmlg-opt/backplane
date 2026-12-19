defmodule Backplane.Memory.ShellHistory do
  @moduledoc """
  Private, per-account command history. Only an authenticated host channel can
  invoke request/3. Grants, deletion previews and task approvals are operator
  functions. No memory permission implicitly authorizes any history operation.
  """
  import Ecto.Query
  alias Backplane.ShellHistoryPolicy, as: Policy
  alias Backplane.Memory.ShellHistory.Search

  @permissions [:push, :pull, :agent, :distill]
  @devices "shell_history_devices"
  @groups "shell_history_groups"
  @entries "shell_history_entries"
  @device_fields [:host_id, :account, :group_id, :generation, :permissions, :expires_at]
  @entry_fields [:host_id, :event_id, :revision, :body, :position, :expires_at]
  @events %{
    "shell_history_hello" => :hello,
    "shell_history_push" => :push,
    "shell_history_pull" => :pull,
    "shell_history_search" => :pull,
    "shell_history_agent_search" => :agent
  }

  @doc "Operator only. Reissuing a grant rotates its generation and invalidates pending work."
  def grant(%{
        group_id: group,
        host_id: host,
        account: account,
        permissions: rights,
        expires_at: %DateTime{} = until
      })
      when is_list(rights) do
    expiry = DateTime.to_unix(until)

    if Enum.all?([group, host, account], &Policy.identifier?/1) and expiry > now() and
         rights != [] and Enum.all?(rights, &(&1 in @permissions)) do
      transaction(fn ->
        repo().insert_all(@groups, [%{group_id: group}], on_conflict: :nothing)
        lock_group(group)

        attrs = %{
          host_id: host,
          account: account,
          group_id: group,
          generation: 1,
          permissions: Enum.map(Enum.uniq(rights), &Atom.to_string/1),
          expires_at: expiry
        }

        case device(host, true) do
          nil ->
            case repo().insert_all(@devices, [attrs], on_conflict: :nothing) do
              {1, _} -> {:ok, attrs}
              _ -> {:error, :conflict}
            end

          %{account: ^account, group_id: ^group, generation: previous} ->
            revoke_tasks!(group, host)

            changes = [
              permissions: attrs.permissions,
              expires_at: expiry,
              generation: previous + 1,
              ack_cursor: 0
            ]

            repo().update_all(from(d in @devices, where: d.host_id == ^host), set: changes)
            {:ok, %{attrs | generation: previous + 1}}

          _ ->
            {:error, :conflict}
        end
      end)
    else
      {:error, :invalid_grant}
    end
  end

  def grant(_), do: {:error, :invalid_grant}

  @doc "Extend a live operator grant without rotating it or invalidating existing evidence."
  def renew(host, account, generation, %DateTime{} = until) when is_integer(generation) do
    expiry = DateTime.to_unix(until)

    with_access(host, account, :hello, fn device ->
      if device.generation == generation and expiry >= device.expires_at do
        repo().update_all(from(d in @devices, where: d.host_id == ^host),
          set: [expires_at: expiry]
        )

        {:ok, %{device | expires_at: expiry}}
      else
        {:error, :invalid_grant}
      end
    end)
  end

  def renew(_, _, _, _), do: {:error, :invalid_grant}

  def revoke(host, account) do
    case device(host) do
      %{group_id: group, account: ^account} ->
        transaction(fn ->
          lock_group(group)
          revoke_tasks!(group, host)

          repo().update_all(from(d in @devices, where: d.host_id == ^host),
            set: [expires_at: 0, permissions: []],
            inc: [generation: 1]
          )

          :ok
        end)

      _ ->
        {:error, :forbidden}
    end
  end

  def request(host, event, %{"account" => account} = payload)
      when is_binary(host) and is_binary(account) do
    with permission when is_atom(permission) and not is_nil(permission) <- @events[event],
         true <-
           event in ~w(shell_history_search shell_history_agent_search) or
             Map.get(payload, "host_id", host) == host do
      with_access(host, account, permission, fn access ->
        if permission == :hello or
             (payload["generation"] == access.generation and
                payload["group_id"] == access.group_id) do
          dispatch(event, access, payload)
        else
          {:error, :forbidden}
        end
      end)
    else
      _ -> {:error, :forbidden}
    end
  end

  def request(_, _, _), do: {:error, :forbidden}

  # Membership is immutable. All writes in a group acquire this lock before
  # assigning positions. A reader can never advance past an uncommitted write.
  def with_access(host, account, permission, fun) when is_binary(host) and is_binary(account) do
    case device(host) do
      %{group_id: group, account: ^account} ->
        transaction(fn ->
          lock_group(group)
          d = device(host, true)

          if d.expires_at > now() and
               (permission == :hello or Atom.to_string(permission) in d.permissions) do
            fun.(d)
          else
            {:error, :forbidden}
          end
        end)

      _ ->
        {:error, :forbidden}
    end
  end

  def with_access(_, _, _, _), do: {:error, :forbidden}

  defp dispatch("shell_history_hello", d, _) do
    expire_locked(d.group_id)

    {:ok,
     %{
       "group_id" => d.group_id,
       "generation" => d.generation,
       "push" => "push" in d.permissions,
       "pull" => "pull" in d.permissions,
       "lease_seconds" => max(0, min(900, d.expires_at - now()))
     }}
  end

  defp dispatch("shell_history_push", d, %{"events" => events})
       when is_list(events) and length(events) in 1..50 do
    {:ok, %{"results" => Enum.map(events, &put(d, &1))}}
  end

  defp dispatch("shell_history_pull", d, p) do
    cursor = Map.get(p, "cursor", 0)
    limit = Map.get(p, "limit", 50)
    group = d.group_id

    if is_integer(cursor) and cursor >= 0 and is_integer(limit) and limit in 1..50 and
         cursor <=
           repo().one(from(g in @groups, where: g.group_id == ^group, select: g.watermark)) do
      expire_locked(group)
      # The cursor in this request acknowledges only the previously applied page.
      repo().update_all(
        from(s in @devices, where: s.host_id == ^d.host_id and s.ack_cursor < ^cursor),
        set: [ack_cursor: cursor]
      )

      page =
        repo().all(
          from(e in @entries,
            where: e.group_id == ^group and e.position > ^cursor,
            order_by: e.position,
            limit: ^(limit + 1),
            select: map(e, ^@entry_fields)
          ),
          log: false
        )

      rows = Enum.take(page, limit)

      next =
        case List.last(rows) do
          nil -> cursor
          row -> row.position
        end

      {:ok,
       %{"events" => Enum.map(rows, &wire/1), "cursor" => next, "more" => length(page) > limit}}
    else
      {:error, :invalid_cursor}
    end
  end

  defp dispatch("shell_history_search", access, payload), do: Search.search(access, payload)
  defp dispatch("shell_history_agent_search", access, payload), do: Search.agent(access, payload)
  defp dispatch(_, _, _), do: {:error, :invalid_payload}

  defp put(d, %{"event_id" => id, "revision" => rev} = input) do
    with true <- Map.get(input, "host_id", d.host_id) == d.host_id,
         {:ok, body} <- Policy.validate(input) do
      old =
        repo().one(
          from(e in @entries,
            where: e.group_id == ^d.group_id and e.host_id == ^d.host_id and e.event_id == ^id,
            select: map(e, ^@entry_fields)
          ),
          log: false
        )

      status =
        cond do
          old && is_nil(old.body) ->
            "deleted"

          old && old.expires_at <= now() ->
            # Expiry wins even when the periodic sweep has not reached this row.
            save(d.group_id, d.host_id, id, old.revision + 1, nil)
            "deleted"

          is_nil(body) ->
            save(d.group_id, d.host_id, id, max(rev, (old && old.revision + 1) || 1), nil)
            "accepted"

          old && old.revision > rev ->
            "stale"

          old && old.revision == rev ->
            if old.body == body, do: "duplicate", else: "rejected"

          old &&
              Map.drop(old.body, ["exit_code", "duration_ms"]) !=
                Map.drop(body, ["exit_code", "duration_ms"]) ->
            "rejected"

          true ->
            save(d.group_id, d.host_id, id, rev, body)
            "accepted"
        end

      %{"event_id" => id, "revision" => rev, "status" => status}
    else
      _ -> rejected(id, rev)
    end
  end

  defp put(_, _), do: rejected(nil, nil)

  defp rejected(id, rev) do
    %{
      "event_id" => if(Policy.uuid?(id), do: id),
      "revision" => if(is_integer(rev), do: rev),
      "status" => "rejected"
    }
  end

  defp save(group, host, id, rev, body) do
    {1, [pos]} =
      repo().update_all(
        from(g in @groups,
          where: g.group_id == ^group,
          select: g.watermark
        ),
        inc: [watermark: 1]
      )

    ttl = Application.get_env(:backplane_memory, :shell_history_retention_days, 90)

    row = %{
      group_id: group,
      host_id: host,
      event_id: id,
      revision: rev,
      position: pos,
      body: body,
      expires_at: if(body, do: now() + ttl * 86_400)
    }

    repo().insert_all(@entries, [row],
      conflict_target: [:group_id, :host_id, :event_id],
      on_conflict: {:replace, [:body, :revision, :position, :expires_at]},
      log: false
    )

    if is_nil(body), do: invalidate!(group, host, [id])
    :ok
  end

  defp wire(r) do
    body = if r.expires_at && r.expires_at > now(), do: r.body, else: %{"deleted" => true}

    Map.merge(
      body,
      %{"event_id" => r.event_id, "host_id" => r.host_id, "revision" => r.revision}
    )
  end

  @doc "Operator preview. A nil lower bound includes imports with unknown execution time."
  def preview_delete(host, from_time, until_time)
      when is_binary(host) and (is_integer(from_time) or is_nil(from_time)) and
             (is_integer(until_time) or is_nil(until_time)) do
    base = from(e in @entries, where: e.host_id == ^host and not is_nil(e.body))

    base =
      if is_integer(from_time),
        do: where(base, [e], fragment("(?->>'occurred_at')::bigint >= ?", e.body, ^from_time)),
        else: base

    base =
      if is_integer(until_time),
        do: where(base, [e], fragment("(?->>'occurred_at')::bigint < ?", e.body, ^until_time)),
        else: base

    repo().all(
      from(e in base,
        order_by: e.position,
        limit: 100,
        select: map(e, [:host_id, :group_id, :event_id, :revision, :position])
      )
    )
  end

  def delete_selected(group, rows) when is_list(rows) and length(rows) <= 100 do
    transaction(fn ->
      lock_group(group)

      changed =
        Enum.count(rows, fn row ->
          matches =
            from(e in @entries,
              where:
                e.group_id == ^group and e.host_id == ^row.host_id and
                  e.event_id == ^row.event_id and e.position == ^row.position and
                  e.revision == ^row.revision and not is_nil(e.body)
            )

          if repo().exists?(matches) do
            save(group, row.host_id, row.event_id, row.revision + 1, nil)
            true
          else
            false
          end
        end)

      {:ok, changed}
    end)
  end

  def expire(group) do
    transaction(fn ->
      lock_group(group)
      {:ok, expire_locked(group)}
    end)
  end

  defp expire_locked(group) do
    expired =
      repo().all(
        from(e in @entries,
          where: e.group_id == ^group and e.expires_at <= ^now(),
          order_by: e.position,
          limit: 100,
          select: map(e, [:host_id, :event_id, :revision])
        )
      )

    for r <- expired, do: save(group, r.host_id, r.event_id, r.revision + 1, nil)
    length(expired)
  end

  defp revoke_tasks!(group, host) do
    repo().delete_all(
      from(t in "shell_history_tasks",
        where:
          t.host_id == ^host or
            fragment("? = ANY(?)", ^host, t.sources)
      ),
      log: false
    )

    invalidate!(group, host, :all)
  end

  defp invalidate!(group, host, ids) do
    case Backplane.Memory.ShellHistory.Distillation.invalidate(group, host, ids) do
      :ok -> :ok
      {:error, reason} -> repo().rollback(reason)
    end
  end

  @doc false
  defdelegate verify_evidence(access, refs),
    to: Backplane.Memory.ShellHistory.Distillation.SourceCheck,
    as: :verify

  @doc false
  defdelegate verify_public_text(access, refs, texts),
    to: Backplane.Memory.ShellHistory.Distillation.SourceCheck,
    as: :public_text

  defp lock_group(group) do
    repo().one!(
      from(g in @groups, where: g.group_id == ^group, select: g.watermark, lock: "FOR UPDATE")
    )
  end

  defp device(host, lock \\ false) do
    q = from(d in @devices, where: d.host_id == ^host, select: map(d, ^@device_fields))
    repo().one(if(lock, do: lock(q, "FOR UPDATE"), else: q), log: false)
  end

  defp transaction(fun) do
    case repo().transaction(
           fn ->
             case fun.() do
               {:error, reason} -> repo().rollback(reason)
               other -> other
             end
           end,
           log: false
         ) do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  defp now, do: System.system_time(:second)
  defp repo, do: Application.fetch_env!(:backplane_memory, :repo)
end
