defmodule Backplane.HostAgent.PluginInstaller.Directories do
  @moduledoc false

  @limit 100

  def browse(directory, home) do
    with {:ok, path} <- resolve(directory || "~/", home),
         {:ok, names} <- File.ls(path) do
      children =
        names
        |> Enum.filter(fn name ->
          valid_path?(name) &&
            match?({:ok, %{type: :directory}}, File.lstat(Path.join(path, name)))
        end)
        |> Enum.sort()

      {:ok,
       %{
         "directory" => path,
         "parent" => if(path != Path.expand(home), do: Path.dirname(path)),
         "directories" => Enum.take(children, @limit),
         "truncated" => length(children) > @limit
       }}
    end
  end

  def resolve(directory, home) when is_binary(directory) do
    root = Path.expand(home)

    with true <- valid_path?(directory) and String.starts_with?(directory, ["/", "~/"]),
         path <- Path.expand(String.replace_prefix(directory, "~/", root <> "/"), root),
         true <- path == root or String.starts_with?(path, root <> "/"),
         :ok <- check_directories(path, root) do
      {:ok, path}
    else
      false -> {:error, :invalid_install_directory}
      error -> error
    end
  end

  def resolve(_directory, _home), do: {:error, :invalid_install_directory}

  defp valid_path?(path) do
    byte_size(path) in 1..4096 and String.valid?(path) and
      not Regex.match?(~r/[[:cntrl:]]/u, path)
  end

  defp check_directories(root, root), do: :ok

  defp check_directories(path, root) do
    with :ok <- check_directories(Path.dirname(path), root) do
      case File.lstat(path) do
        {:ok, %{type: :directory}} -> :ok
        {:error, :enoent} -> :ok
        _other -> {:error, :invalid_install_directory}
      end
    end
  end
end
