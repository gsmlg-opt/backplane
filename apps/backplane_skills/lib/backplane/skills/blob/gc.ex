defmodule Backplane.Skills.Blob.GC do
  @moduledoc """
  A manual, preview-first mark and sweep for one LocalFS store and database.
  See docs/skill-blob-gc.md for the upgrade and recovery procedure.
  """

  import Ecto.Query
  alias Backplane.Repo
  alias Backplane.Skills.{Blob.LocalFS, Publication, WriteLock}

  @quarantine ".quarantine"
  @default_grace 86_400

  def run(opts \\ []) do
    grace = Keyword.get(opts, :grace_seconds, @default_grace)
    blob = Keyword.get(opts, :blob, [])

    with {:ok, root} <- LocalFS.root(blob),
         {:ok, store} <- store_id(root),
         {:ok, pending} <- quarantine_entries(root),
         true <- is_integer(grace) and grace > 0 do
      blocked = blockers(opts, root)
      apply? = opts[:apply] == true and blocked == []
      config = %{root: root, store: store, blob: blob, grace: grace, apply?: apply?}

      report = %{
        root: root,
        mode: if(apply?, do: :apply, else: :preview),
        blocked: blocked,
        candidates: 0,
        bytes: 0,
        marked: 0,
        swept: 0,
        skipped: %{},
        recovery: [],
        errors: []
      }

      report = Enum.reduce(pending, report, &recover(config, &1, &2))

      with {:ok, files} <- File.ls(Path.join(root, "sha256")) do
        {:ok, Enum.reduce(files, report, &scan(config, "sha256/" <> &1, &2))}
      end
    else
      false -> {:error, :invalid_grace}
      {:error, _} = error -> error
    end
  end

  defp blockers(opts, root) do
    if opts[:apply] do
      # A nested sweep could observe an uncommitted deletion, unlink bytes,
      # and then have its parent's rollback restore the DB reference.
      for {false, reason} <- [
            {not Repo.in_transaction?(), :nested_transaction},
            {opts[:confirm_root] == root, :unconfirmed_root},
            {opts[:exclusive_store] == true, :unconfirmed_exclusive_store},
            {opts[:writers_upgraded] == true, :unconfirmed_writers}
          ],
          do: reason
    else
      []
    end
  end

  defp store_id(root) do
    with {:ok, %{type: :directory}} <- File.lstat(root),
         {:ok, %{type: :directory} = stat} <- File.lstat(Path.join(root, "sha256")) do
      instance = {root, stat.major_device, stat.minor_device, stat.inode}
      {:ok, :crypto.hash(:sha256, :erlang.term_to_binary(instance)) |> Base.encode16()}
    else
      {:ok, _} -> {:error, :invalid_store}
      {:error, _} = error -> error
    end
  end

  defp quarantine_entries(root) do
    path = Path.join(root, @quarantine)

    case File.lstat(path) do
      {:ok, %{type: :directory}} -> File.ls(path)
      {:error, :enoent} -> {:ok, []}
      {:ok, _} -> {:error, :invalid_quarantine}
      {:error, _} = error -> error
    end
  end

  defp scan(config, ref, report) do
    if LocalFS.valid_ref?(ref) do
      case locked(config, ref, fn -> check(config, ref) end) do
        {:ok, {:candidate, bytes, outcome}} ->
          report = %{report | candidates: report.candidates + 1, bytes: report.bytes + bytes}
          complete(report, ref, outcome)

        {:ok, reason} ->
          skip(report, reason)

        {:error, reason} ->
          error(report, ref, reason)
      end
    else
      skip(report, :non_blob)
    end
  end

  defp locked(config, ref, callback) do
    Repo.transact(fn ->
      with true <- WriteLock.try_blob(ref),
           {:ok, root} when root == config.root <- LocalFS.root(config.blob),
           {:ok, store} when store == config.store <- store_id(config.root) do
        callback.()
      else
        false -> {:ok, :busy}
        _ -> {:error, :store_changed}
      end
    end)
  rescue
    exception -> {:error, Exception.message(exception)}
  end

  defp check(config, ref) do
    path = Path.join(config.root, ref)

    marks =
      from m in "skill_blob_gc_marks", where: m.store == ^config.store and m.blob_ref == ^ref

    with {:ok, %{type: :regular, size: size}} <- File.lstat(path) do
      if Publication.referenced_blob?(ref) do
        if config.apply?, do: Repo.delete_all(marks)
        {:ok, :referenced}
      else
        with {:ok, action} <- collect(config, marks, path, ref) do
          {:ok, {:candidate, size, action}}
        end
      end
    else
      {:ok, _} -> {:error, :not_regular}
      {:error, :enoent} -> {:ok, :gone}
      {:error, _} = error -> error
    end
  end

  defp collect(config, marks, path, ref) do
    eligible =
      Repo.one(
        from m in marks,
          select:
            fragment(
              "? <= clock_timestamp() - (?::bigint * interval '1 second')",
              m.unreferenced_at,
              ^config.grace
            )
      )

    case {eligible, config.apply?} do
      {nil, false} ->
        {:ok, :would_mark}

      {nil, true} ->
        Repo.insert_all("skill_blob_gc_marks", [%{store: config.store, blob_ref: ref}])
        {:ok, :marked}

      {false, _} ->
        {:ok, :grace_period}

      {true, false} ->
        {:ok, :would_sweep}

      {true, true} ->
        # This filename is also the crash journal. Recovery can identify the
        # original digest even if the following DB delete never commits.
        dir = Path.join(config.root, @quarantine)
        dest = Path.join(dir, Path.basename(ref) <> "." <> Ecto.UUID.generate())

        with :ok <- LocalFS.verify(ref, root: config.root),
             :ok <- File.mkdir_p(dir),
             {:ok, %{type: :directory}} <- File.lstat(dir),
             :ok <- File.rename(path, dest) do
          Repo.delete_all(marks)
          {:ok, {:quarantined, dest}}
        else
          {:ok, _} -> {:error, :invalid_quarantine}
          {:error, _} = error -> error
        end
    end
  end

  # After commit a publisher can immediately recreate the canonical file.
  # Only the unique quarantine path belongs to this sweep.
  defp complete(report, ref, {:quarantined, path}) do
    case File.rm(path) do
      :ok -> %{report | swept: report.swept + 1}
      {:error, reason} -> error(report, ref, reason)
    end
  end

  defp complete(report, _, :marked), do: %{report | marked: report.marked + 1}
  defp complete(report, _, reason), do: skip(report, reason)

  defp recover(config, name, report) do
    with <<file::binary-size(71), ".", uuid::binary-size(36)>> <- name,
         {:ok, ^uuid} <- Ecto.UUID.cast(uuid),
         ref = "sha256/" <> file,
         true <- LocalFS.valid_ref?(ref) do
      path = Path.join([config.root, @quarantine, name])

      case locked(config, ref, fn -> reconcile(config, ref, path) end) do
        {:ok, status} -> %{report | recovery: [{ref, status} | report.recovery]}
        {:error, reason} -> error(report, name, reason)
      end
    else
      _ -> skip(report, :unknown_quarantine_file)
    end
  end

  defp reconcile(config, ref, path) do
    # Restore a missing canonical file regardless of references. The regular
    # scan must still establish eligibility before it can be swept again.
    with {:ok, %{type: :regular}} <- File.lstat(path),
         :ok <- LocalFS.verify_file(path, ref) do
      case File.lstat(Path.join(config.root, ref)) do
        {:error, :enoent} when not config.apply? ->
          {:ok, :would_restore}

        {:error, :enoent} ->
          with :ok <- File.rename(path, Path.join(config.root, ref)), do: {:ok, :restored}

        {:ok, %{type: :regular}} ->
          with :ok <- LocalFS.verify(ref, root: config.root) do
            if config.apply? do
              with :ok <- File.rm(path), do: {:ok, :removed_duplicate}
            else
              {:ok, :would_remove_duplicate}
            end
          end

        {:ok, _} ->
          {:error, :not_regular}

        {:error, _} = error ->
          error
      end
    else
      {:ok, _} -> {:error, :not_regular}
      {:error, _} = error -> error
    end
  end

  defp skip(report, reason),
    do: %{report | skipped: Map.update(report.skipped, reason, 1, &(&1 + 1))}

  defp error(report, ref, reason), do: %{report | errors: [{ref, reason} | report.errors]}
end
