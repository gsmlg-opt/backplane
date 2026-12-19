defmodule Backplane.Skills.Blob.GCTest do
  use ExUnit.Case, async: false

  import Backplane.SkillArchiveCase
  import Ecto.Query

  alias Backplane.Repo
  alias Backplane.Skills
  alias Backplane.Skills.{Blob, Blob.GC, Ingest, Publication, Revision, Skill, Sources.Database}
  alias Ecto.Adapters.SQL.Sandbox

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    :ok = Sandbox.checkout(Repo, sandbox: false)
    root = Path.join(tmp, "store")
    slug = "collection-#{Ecto.UUID.generate()}"
    key = "skills.blob.local_root"
    old = :ets.lookup(:backplane_settings, key)
    :ets.insert(:backplane_settings, {key, root})

    on_exit(fn ->
      :ets.delete(:backplane_settings, key)
      :ets.insert(:backplane_settings, old)

      Sandbox.unboxed_run(Repo, fn ->
        Repo.delete_all(from s in Skill, where: s.slug == ^slug)
        Backplane.Skills.Registry.refresh()
      end)
    end)

    path = archive(tmp, slug, "initial")
    register_cleanup(path)

    opts = [
      blob: [root: root],
      apply: true,
      confirm_root: root,
      exclusive_store: true,
      writers_upgraded: true
    ]

    %{slug: slug, root: root, path: path, opts: opts}
  end

  test "preview is read-only, apply needs an upgraded exclusive store and a top-level transaction",
       ctx do
    ref = orphan(ctx)

    assert {:ok, %{mode: :preview, candidates: 1, bytes: bytes, skipped: %{would_mark: 1}}} =
             GC.run()

    assert bytes == File.stat!(ctx.path).size

    assert {:ok, %{mode: :preview, blocked: blocked}} = GC.run(apply: true)
    assert :unconfirmed_root in blocked
    assert :unconfirmed_exclusive_store in blocked
    assert :unconfirmed_writers in blocked
    assert {:error, :invalid_grace} = GC.run(grace_seconds: 0)

    assert {:ok, %{mode: :preview, blocked: [:nested_transaction]}} =
             Repo.transact(fn -> GC.run(ctx.opts) end)

    refute marked?(ref)
    assert Blob.exists?(ref)
  end

  test "grace starts at first observation, and an open reader survives unlink", ctx do
    ref = orphan(ctx)
    File.touch!(Path.join(ctx.root, ref), 1)
    assert {:ok, %{marked: 1, swept: 0}} = GC.run(ctx.opts)
    assert {:ok, %{skipped: %{grace_period: 1}}} = GC.run(ctx.opts)

    age(ref)
    assert {:ok, stream} = Blob.get(ref)
    assert {:ok, %{skipped: %{would_sweep: 1}}} = GC.run()
    assert Blob.exists?(ref)

    assert {:ok, %{swept: 1, errors: []}} = GC.run(ctx.opts)
    refute Blob.exists?(ref)
    assert Enum.into(stream, <<>>) == File.read!(ctx.path)
    assert {:ok, %{swept: 0, candidates: 0}} = GC.run(ctx.opts)
    refute marked?(ref)
  end

  test "a failed outer transaction and a successful publisher serialize on the same digest",
       ctx do
    ref = orphan(ctx)
    assert {:ok, %{marked: 1}} = GC.run(ctx.opts)
    age(ref)
    parent = self()

    losing =
      independent(fn ->
        Repo.transact(fn ->
          assert {:ok, ^ref} = Blob.attach(ctx.path, digest(ctx.path), root: ctx.root)
          send(parent, {:installed, backend()})
          receive do: (:rollback -> Repo.rollback(:abandoned))
        end)
      end)

    assert_receive {:installed, owner}, 5000
    assert {:ok, %{skipped: %{busy: 1}, swept: 0}} = GC.run(ctx.opts)

    winner =
      independent(fn ->
        send(parent, {:started, backend()})
        Ingest.ingest(ctx.path, ctx.opts)
      end)

    assert_receive {:started, pid}, 5000
    assert_waiter(owner, pid)
    send(losing.pid, :rollback)
    assert {:error, :abandoned} = Task.await(losing)
    assert {:ok, skill} = Task.await(winner)
    refute marked?(ref)
    assert {:ok, %{skipped: %{referenced: 1}}} = GC.run(ctx.opts)
    verify_committed(skill)
  end

  test "a different source takes the same slug while an archive waits", ctx do
    parent = self()

    first =
      independent(fn ->
        Repo.transact(fn ->
          assert {:ok, skill} =
                   Database.create(%{
                     slug: ctx.slug,
                     name: ctx.slug,
                     description: "db",
                     content: "body"
                   })

          send(parent, {:created, backend()})
          receive do: (:commit -> {:ok, skill})
        end)
      end)

    assert_receive {:created, owner}, 5000

    archive =
      independent(fn ->
        send(parent, {:started, backend()})
        Ingest.ingest(ctx.path, ctx.opts)
      end)

    assert_receive {:started, pid}, 5000
    assert_waiter(owner, pid)
    send(first.pid, :commit)
    assert {:ok, skill} = Task.await(first)
    assert {:error, {:slug_conflict, slug}} = Task.await(archive)
    assert slug == ctx.slug
    assert Repo.get_by!(Skill, slug: slug).id == skill.id
    verify_committed(skill)
  end

  test "the final deletion and a waiting publisher reuse the same file across commits", ctx do
    assert {:ok, skill} = Ingest.ingest(ctx.path, ctx.opts)
    parent = self()

    deleting =
      independent(fn ->
        Repo.transact(fn ->
          assert {:ok, _} = Skills.delete(skill)
          send(parent, {:deleted, backend()})
          receive do: (:commit -> {:ok, :deleted})
        end)
      end)

    assert_receive {:deleted, owner}, 5000

    reusing =
      independent(fn ->
        send(parent, {:started, backend()})
        Ingest.ingest(ctx.path, ctx.opts)
      end)

    assert_receive {:started, pid}, 5000
    assert_waiter(owner, pid)
    assert {:ok, %{skipped: %{referenced: 1}}} = GC.run(ctx.opts)
    send(deleting.pid, :commit)
    assert {:ok, :deleted} = Task.await(deleting)
    assert {:ok, reused} = Task.await(reusing)
    assert reused.archive_ref == skill.archive_ref
    verify_committed(reused)
  end

  test "an invalid file never sweeps and the next upload repairs it atomically", ctx do
    ref = orphan(ctx)
    assert {:ok, %{marked: 1}} = GC.run(ctx.opts)
    age(ref)

    File.write!(Path.join(ctx.root, ref), "corrupt")
    assert {:ok, %{errors: [{^ref, :integrity_mismatch}], swept: 0}} = GC.run(ctx.opts)
    assert marked?(ref)
    assert {:ok, current} = Ingest.ingest(ctx.path, ctx.opts)
    refute marked?(ref)
    verify_committed(current)
  end

  test "deletion and immediate reuse reset the clock even between scans", ctx do
    {:ok, skill} = Ingest.ingest(ctx.path, ctx.opts)
    assert {:ok, _} = Skills.delete(skill)
    assert Blob.exists?(skill.archive_ref)
    assert {:ok, %{marked: 1}} = GC.run(ctx.opts)
    age(skill.archive_ref)
    {:ok, reused} = independent(fn -> Ingest.ingest(ctx.path, ctx.opts) end) |> Task.await()
    verify_committed(reused)

    assert {:ok, _} = Skills.delete(reused)
    assert {:ok, %{marked: 1, swept: 0}} = GC.run(ctx.opts)
    assert Blob.exists?(skill.archive_ref)
  end

  test "only a historical revision references the old blob and stale backfill cannot undo replacement",
       ctx do
    {:ok, first} = Ingest.ingest(ctx.path, ctx.opts)
    replacement = archive(ctx.tmp_dir, ctx.slug, "second")
    register_cleanup(replacement)
    {:ok, second} = Ingest.ingest(replacement, ctx.opts)
    refute first.archive_ref == second.archive_ref
    assert {:error, %Ecto.Changeset{}} = Publication.publish_existing(first, ctx.path, ctx.opts)
    assert {:error, %Ecto.Changeset{}} = Skills.delete(first)
    assert {:ok, %{candidates: 0, skipped: %{referenced: 2}}} = GC.run(ctx.opts)
    verify_committed(second)
    assert {:ok, _} = Publication.artifact(first.id, first.current_revision, ctx.opts)
  end

  test "an interrupted move and rolled-back mark deletion are recovered on rerun", ctx do
    ref = orphan(ctx)
    {:ok, %{marked: 1}} = GC.run(ctx.opts)
    age(ref)
    dir = Path.join(ctx.root, ".quarantine")
    File.write!(dir, "wrong type")
    assert {:error, :invalid_quarantine} = GC.run(ctx.opts)
    assert Blob.exists?(ref)
    File.rm!(dir)

    assert {:error, :interrupted} =
             Repo.transact(fn ->
               move(ctx.root, ref)
               Repo.delete_all(from m in "skill_blob_gc_marks", where: m.blob_ref == ^ref)
               Repo.rollback(:interrupted)
             end)

    assert marked?(ref)

    assert {:ok, %{recovery: [{^ref, :would_restore}]}} = GC.run()
    refute Blob.exists?(ref)
    assert {:ok, %{recovery: [{^ref, :restored}], swept: 1}} = GC.run(ctx.opts)
    assert {:ok, %{recovery: [], candidates: 0}} = GC.run(ctx.opts)
  end

  test "recovery discards only the quarantined duplicate after reuse", ctx do
    ref = orphan(ctx)
    moved = move(ctx.root, ref)
    {:ok, skill} = Ingest.ingest(ctx.path, ctx.opts)
    assert {:ok, %{recovery: [{^ref, :removed_duplicate}], swept: 0}} = GC.run(ctx.opts)
    refute File.exists?(moved)
    verify_committed(skill)
  end

  defp move(root, ref) do
    dest = Path.join([root, ".quarantine", Path.basename(ref) <> "." <> Ecto.UUID.generate()])
    File.mkdir_p!(Path.dirname(dest))
    File.rename!(Path.join(root, ref), dest)
    dest
  end

  defp verify_committed(skill) do
    assert Repo.get!(Skill, skill.id).current_revision == skill.current_revision
    revisions = Repo.all(from r in Revision, where: r.skill_id == ^skill.id)
    assert revisions != []

    for ref <- [skill.archive_ref | Enum.map(revisions, & &1.blob_ref)] do
      assert {:ok, stream} = Blob.get(ref)
      hash = :crypto.hash(:sha256, Enum.into(stream, <<>>)) |> Base.encode16(case: :lower)
      assert ref == "sha256/#{hash}.tar.gz"
    end

    for revision <- revisions do
      assert {:ok, _} = Publication.artifact(skill.id, revision.revision)
    end
  end

  defp archive(tmp, slug, description) do
    create_archive!(tmp, [{"#{slug}/SKILL.md", skill_md(name: slug, description: description)}],
      name: "#{description}.tar.gz"
    )
  end

  defp digest(path),
    do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, File.read!(path)), case: :lower)

  defp register_cleanup(path) do
    "sha256:" <> hash = digest(path)
    ref = "sha256/#{hash}.tar.gz"

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Repo.delete_all(from m in "skill_blob_gc_marks", where: m.blob_ref == ^ref)
      end)
    end)
  end

  defp orphan(ctx) do
    {:ok, ref} = Blob.put_file(ctx.path, root: ctx.root)
    ref
  end

  defp marked?(ref), do: Repo.exists?(from m in "skill_blob_gc_marks", where: m.blob_ref == ^ref)

  defp age(ref) do
    %{num_rows: 1} =
      Repo.query!(
        "UPDATE skill_blob_gc_marks SET unreferenced_at = clock_timestamp() - interval '2 days' WHERE blob_ref = $1",
        [ref]
      )
  end

  defp independent(fun), do: Task.async(fn -> Sandbox.unboxed_run(Repo, fun) end)

  defp backend do
    %{rows: [[pid]]} = Repo.query!("SELECT pg_backend_pid()")
    pid
  end

  defp assert_waiter(owner, pid) do
    refute owner == pid
    wait_for_lock(owner, pid, System.monotonic_time(:millisecond) + 3000)
  end

  defp wait_for_lock(owner, pid, deadline) do
    %{rows: [[blocked]]} =
      Repo.query!("SELECT $1::integer = ANY(pg_blocking_pids($2))", [owner, pid])

    unless blocked do
      assert System.monotonic_time(:millisecond) < deadline,
             "publisher did not wait for the expected backend"

      wait_for_lock(owner, pid, deadline)
    end
  end
end
