defmodule Backplane.Skills.RegistrySyncTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  alias Backplane.Repo
  alias Backplane.Skills.{ProtocolChanges, Registry, Skill}
  alias BackplaneSkills.RegistryPeer
  alias Ecto.Adapters.SQL.Sandbox

  setup do
    :ok = Sandbox.checkout(Repo, sandbox: false)
    prefix = "registry-#{Ecto.UUID.generate()}"
    opts = %{connection: :standard_io, args: [~c"+S", ~c"2:2", ~c"-pa" | :code.get_path()]}
    {:ok, peer, _} = :peer.start(opts)

    on_exit(fn ->
      if Process.alive?(peer), do: :peer.stop(peer)

      Sandbox.unboxed_run(Repo, fn ->
        Repo.delete_all(from s in Skill, where: like(s.id, ^"#{prefix}%"))
        Registry.refresh()
      end)
    end)

    database =
      Keyword.take(Repo.config(), [
        :username,
        :password,
        :database,
        :socket_dir,
        :hostname,
        :port,
        :ssl,
        :ssl_opts,
        :types
      ])

    {:ok, _} = :peer.call(peer, Application, :ensure_all_started, [:elixir])
    :ok = :peer.call(peer, RegistryPeer, :boot, [database], 15_000)
    refute :peer.call(peer, System, :pid, []) == System.pid()
    %{peer: peer, prefix: prefix}
  end

  test "another VM sees committed deltas and catches up after disconnect, including removal", %{
    peer: peer,
    prefix: id
  } do
    {:ok, skill} =
      Repo.transact(fn ->
        skill = Repo.insert!(%Skill{id: id, slug: id, name: id, content: "initial"})
        assert :ok = :peer.call(peer, Registry, :refresh, [])
        assert {:error, :not_found} = fetch(peer, id)
        {:ok, skill}
      end)

    eventually(fn -> match?({:ok, %{content: "initial"}}, fetch(peer, id)) end)

    assert :ok = :peer.call(peer, Supervisor, :terminate_child, [RegistryPeer, ProtocolChanges])
    updated = Repo.update!(Ecto.Changeset.change(skill, content: "updated", description: "new"))

    assert {:ok, _} =
             :peer.call(peer, Supervisor, :restart_child, [RegistryPeer, ProtocolChanges])

    eventually(fn ->
      match?({:ok, %{content: "updated", description: "new"}}, fetch(peer, id))
    end)

    assert {:ok, generation} = ProtocolChanges.current()
    changed = Repo.update!(Ecto.Changeset.change(updated, category: "internal"))
    assert {:ok, ^generation} = ProtocolChanges.current()
    :peer.call(peer, :erlang, :send, [Registry, :reconcile])
    eventually(fn -> match?({:ok, %{category: "internal"}}, fetch(peer, id)) end)

    disabled = Repo.update!(Ecto.Changeset.change(changed, enabled: false))
    eventually(fn -> fetch(peer, id) == {:error, :not_found} end)
    enabled = Repo.update!(Ecto.Changeset.change(disabled, enabled: true))
    eventually(fn -> match?({:ok, %{content: "updated"}}, fetch(peer, id)) end)
    Repo.delete!(enabled)
    eventually(fn -> fetch(peer, id) == {:error, :not_found} end)
  end

  test "an oversized journal change rebuilds the peer and duplicate notifications converge", %{
    peer: peer,
    prefix: prefix
  } do
    assert {:ok, generation} = ProtocolChanges.current()
    now = DateTime.utc_now()

    rows =
      for n <- 1..513 do
        id = "#{prefix}-#{n}"
        %{id: id, slug: id, name: id, content: "body", inserted_at: now, updated_at: now}
      end

    assert {513, _} = Repo.insert_all(Skill, rows)
    assert {:reset, next} = ProtocolChanges.since(generation)
    assert {:reset, ^next} = :peer.call(peer, ProtocolChanges, :since, [Ecto.UUID.generate()])

    for _ <- 1..3, do: :peer.call(peer, :erlang, :send, [Registry, :skill_protocol_changed])

    committed =
      Repo.all(from s in Skill, where: like(s.id, ^"#{prefix}%"), select: s.id) |> Enum.sort()

    eventually(fn ->
      cached =
        for %{id: id} <- :peer.call(peer, Registry, :list, []),
            String.starts_with?(id, prefix),
            do: id

      Enum.sort(cached) == committed
    end)
  end

  defp fetch(peer, id), do: :peer.call(peer, Registry, :fetch, [id])

  defp eventually(fun, remaining \\ 200)
  defp eventually(fun, 0), do: assert(fun.())

  defp eventually(fun, remaining) do
    unless fun.() do
      Process.sleep(25)
      eventually(fun, remaining - 1)
    end
  end
end
