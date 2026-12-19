defmodule Backplane.Skills.Blob do
  @moduledoc """
  Facade for skill archive blob storage.
  """

  import Ecto.Query
  alias Backplane.Repo
  alias Backplane.Skills.Blob.LocalFS
  alias Backplane.Skills.WriteLock

  @type blob_ref :: String.t()

  @spec put(binary(), keyword()) :: {:ok, blob_ref()} | {:error, term()}
  def put(bytes, opts \\ []) do
    Repo.transact(fn ->
      hash = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
      ref = "sha256/#{hash}.tar.gz"

      with :ok <- WriteLock.blob(ref),
           {:ok, ^ref} <- LocalFS.put(bytes, opts),
           :ok <- verify_locked(ref, opts) do
        {:ok, ref}
      end
    end)
  end

  @spec put_file(String.t(), keyword()) :: {:ok, blob_ref()} | {:error, term()}
  def put_file(path, opts \\ []) do
    Repo.transact(fn -> install(path, nil, opts) end)
  end

  @doc """
  Install verified bytes within the same transaction that publishes their
  reference. The transaction lock is visible even before the DB row exists.
  """
  def attach(path, "sha256:" <> hash, opts \\ []) do
    install(path, "sha256/#{hash}.tar.gz", opts)
  end

  defp install(path, expected, opts) do
    reserve = fn ref ->
      if is_nil(expected) or ref == expected,
        do: WriteLock.blob(ref),
        else: {:error, :integrity_mismatch}
    end

    with {:ok, root} <- LocalFS.root(opts),
         {:ok, ref} <- LocalFS.put_file(path, [root: root], reserve),
         {:ok, ^root} <- LocalFS.root(opts),
         :ok <- verify_locked(ref, root: root) do
      {:ok, ref}
    else
      {:ok, _} -> {:error, :blob_store_changed}
      {:error, _} = error -> error
    end
  end

  @doc "Protect an existing digest until the outer transaction commits."
  def reuse(ref, opts \\ []) do
    WriteLock.blob(ref)
    verify_locked(ref, opts)
  end

  defp verify_locked(ref, opts) do
    with :ok <- LocalFS.verify(ref, opts) do
      # Cancel the age even if this reference is removed before the next scan.
      Repo.delete_all(from mark in "skill_blob_gc_marks", where: mark.blob_ref == ^ref)
      :ok
    end
  end

  @spec get(blob_ref(), keyword()) :: {:ok, Enumerable.t()} | {:error, term()}
  def get(ref, opts \\ []), do: LocalFS.get(ref, opts)

  def read_chunk(ref, index, size), do: LocalFS.read_chunk(ref, index, size)

  @spec exists?(blob_ref(), keyword()) :: boolean()
  def exists?(ref, opts \\ []), do: LocalFS.exists?(ref, opts)

  @spec delete(blob_ref(), keyword()) :: :ok | {:error, term()}
  def delete(ref, opts \\ []), do: LocalFS.delete(ref, opts)
end
