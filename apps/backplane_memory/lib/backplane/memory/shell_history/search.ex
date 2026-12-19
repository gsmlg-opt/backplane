defmodule Backplane.Memory.ShellHistory.Search do
  @moduledoc """
  Literal, case-sensitive lookup. Trusted operators grant a named task a small,
  expiring budget. The agent projection never contains arguments or paths.
  """
  import Ecto.Query
  alias Backplane.Memory.ShellHistory
  alias Backplane.ShellHistoryPolicy, as: Policy

  @tasks "shell_history_tasks"
  @tools ~w(mix git cargo go ruby dart flutter nix npm pnpm yarn bun make cmake docker podman kubectl)

  @doc "Returns a fresh task handle, bound to this device generation and explicit origin devices."
  def authorize(host, account, sources, budget, %DateTime{} = until)
      when is_list(sources) and length(sources) in 1..10 and budget in 1..20 do
    ShellHistory.with_access(host, account, :agent, fn d ->
      expiry = DateTime.to_unix(until)

      if expiry > now() and expiry <= min(d.expires_at, now() + 3600) and
           Enum.all?(sources, &Policy.identifier?/1) and
           Enum.sort(allowed_sources(d, sources)) == Enum.sort(sources) do
        id = Ecto.UUID.generate()

        repo().insert_all(
          @tasks,
          [
            %{
              task_id: id,
              host_id: host,
              generation: d.generation,
              sources: sources,
              remaining: budget,
              expires_at: expiry
            }
          ],
          log: false
        )

        {:ok, id}
      else
        {:error, :forbidden}
      end
    end)
  end

  def authorize(_, _, _, _, _), do: {:error, :forbidden}

  def revoke(task_id) do
    repo().delete_all(from(t in @tasks, where: t.task_id == ^task_id), log: false)
    :ok
  end

  defp allowed_sources(d, hosts) do
    repo().all(
      from(s in "shell_history_devices",
        where:
          s.group_id == ^d.group_id and
            s.host_id in ^hosts and s.expires_at > ^now() and
            fragment("'agent' = ANY(?)", s.permissions),
        select: s.host_id
      ),
      log: false
    )
  end

  @doc false
  def agent(d, %{"task_id" => id, "query" => term} = payload)
      when is_binary(id) and is_binary(term) do
    task =
      from(t in @tasks,
        where:
          t.task_id == ^id and t.host_id == ^d.host_id and
            t.generation == ^d.generation and t.expires_at > ^now() and t.remaining > 0
      )

    with true <- Policy.safe?(term) and byte_size(term) in 2..120,
         %{sources: sources, remaining: n} <-
           repo().one(
             from(t in task,
               lock: "FOR UPDATE",
               select: map(t, [:sources, :remaining])
             ),
             log: false
           ),
         true <- Enum.sort(allowed_sources(d, sources)) == Enum.sort(sources),
         {:ok, %{"events" => rows}} <-
           query(
             d,
             Map.take(payload, ["query", "shell", "host_id"])
             |> Map.put("limit", min(n, 5)),
             sources
           ) do
      repo().update_all(task, inc: [remaining: -max(length(rows), 1)])
      {:ok, %{"untrusted" => true, "results" => Enum.map(rows, &project/1)}}
    else
      _ -> {:error, :forbidden}
    end
  end

  def agent(_, _), do: {:error, :forbidden}

  defp project(e) do
    tool = e["command"] |> String.split(~r/\s/, parts: 2) |> hd()

    e
    |> Map.take(~w(host_id shell occurred_at exit_code))
    |> Map.put("tool", if(tool in @tools, do: tool, else: "other"))
  end

  @doc false
  def search(d, payload), do: query(d, payload, nil)

  defp query(d, p, sources) do
    term = Map.get(p, "query", "")
    n = Map.get(p, "limit", 20)

    if is_binary(term) and byte_size(term) <= 512 and String.valid?(term) and
         not String.contains?(term, <<0>>) and n in 1..50 and valid_filters?(p) do
      base =
        from(e in "shell_history_entries",
          where:
            e.group_id == ^d.group_id and e.expires_at > ^now() and
              fragment("strpos(?->>'command', ?) > 0", e.body, ^term),
          order_by: [
            desc: fragment("coalesce((?->>'occurred_at')::bigint,-1)", e.body),
            asc: fragment(~s(? COLLATE "C"), e.host_id),
            asc: e.event_id
          ],
          limit: ^(n + 1),
          select: {e.host_id, e.event_id, e.revision, e.body}
        )

      base = if sources, do: where(base, [e], e.host_id in ^sources), else: base
      found = base |> filters(p) |> after_cursor(p["cursor"]) |> repo().all(log: false)

      page =
        Enum.take(found, n)
        |> Enum.map(fn {host, id, rev, body} ->
          Map.merge(body, %{"host_id" => host, "event_id" => id, "revision" => rev})
        end)

      cursor =
        if length(found) > n, do: Map.take(List.last(page), ~w(occurred_at host_id event_id))

      {:ok, %{"events" => page, "next_cursor" => cursor}}
    else
      {:error, :invalid_payload}
    end
  end

  defp valid_filters?(p) do
    Enum.all?(~w(shell host_id cwd repo), fn k ->
      is_nil(p[k]) or (is_binary(p[k]) and Policy.safe?(p[k]))
    end) and
      Enum.all?(~w(exit_code since until), fn k ->
        is_nil(p[k]) or (is_integer(p[k]) and p[k] in 0..253_402_300_799)
      end) and cursor?(p["cursor"])
  end

  defp cursor?(nil), do: true

  defp cursor?(%{"host_id" => host, "event_id" => id} = c),
    do:
      Policy.identifier?(host) and Policy.uuid?(id) and
        (is_nil(c["occurred_at"]) or c["occurred_at"] in 0..253_402_300_799)

  defp cursor?(_), do: false

  defp filters(query, p) do
    Enum.reduce(p, query, fn
      {_, nil}, q ->
        q

      {"host_id", v}, q ->
        where(q, [e], e.host_id == ^v)

      {k, v}, q when k in ~w(shell cwd repo) ->
        where(q, [e], fragment("? ->> ?::text = ?", e.body, ^k, ^v))

      {"exit_code", v}, q ->
        where(q, [e], fragment("(?->>'exit_code')::bigint = ?", e.body, ^v))

      {"since", v}, q ->
        where(q, [e], fragment("(?->>'occurred_at')::bigint >= ?", e.body, ^v))

      {"until", v}, q ->
        where(q, [e], fragment("(?->>'occurred_at')::bigint <= ?", e.body, ^v))

      _, q ->
        q
    end)
  end

  defp after_cursor(q, nil), do: q

  defp after_cursor(q, c) do
    time = c["occurred_at"] || -1

    where(
      q,
      [e],
      fragment(
        "(-coalesce((?->>'occurred_at')::bigint,-1),? COLLATE \"C\",?) > (?::bigint,?,?)",
        e.body,
        e.host_id,
        e.event_id,
        ^(-time),
        ^c["host_id"],
        ^c["event_id"]
      )
    )
  end

  defp now, do: System.system_time(:second)
  defp repo, do: Application.fetch_env!(:backplane_memory, :repo)
end
