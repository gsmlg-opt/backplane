defmodule Backplane.HostAgent.SkillInventory do
  @moduledoc "Resolves deployment directories and inventories host skill directories."

  alias Backplane.HostAgent.{Installer, LocalStore}
  alias Backplane.SkillProtocol.Parser

  @default_roots ["~/.agents/skills", "~/.codex/skills", "~/.claude/skills"]
  @legacy_max_skills 1000
  @max_skills 1500
  @max_directories 50
  @max_document_bytes 2 * 1024 * 1024

  def deployment_config(config, desired) do
    config =
      case LocalStore.field(desired, :skill_inventory_limit) do
        n when is_integer(n) and n > 0 ->
          Map.put(config, :skill_inventory_limit, min(n, @max_skills))

        _ ->
          config
      end

    case LocalStore.field(desired, :skill_directories, :legacy) do
      :legacy ->
        case LocalStore.field(desired, :skill_directory) do
          nil -> {:ok, config}
          directory -> override_directories(config, [directory])
        end

      directories when is_list(directories) and length(directories) <= @max_directories ->
        override_directories(config, directories)

      _ ->
        {:error, :invalid_skill_directory}
    end
  end

  defp override_directories(config, []) do
    {:ok, Map.merge(config, %{targets: [], skill_directory_override: true})}
  end

  defp override_directories(config, directories) do
    if Enum.all?(directories, &valid_directory?/1) do
      roots = distinct_roots(directories)

      targets =
        for path <- roots,
            do: %{name: "agents", runtime: "agent-skills", enabled: true, path: path}

      named_targets =
        config
        |> LocalStore.field(:targets, [])
        |> Enum.reject(&(LocalStore.field(&1, :name) == "agents"))

      {:ok,
       Map.merge(config, %{targets: targets ++ named_targets, skill_directory_override: true})}
    else
      {:error, :invalid_skill_directory}
    end
  end

  defp valid_directory?(directory) when is_binary(directory) and byte_size(directory) <= 1024 do
    String.valid?(directory) and String.starts_with?(directory, ["/", "~/"]) and
      not String.contains?(directory, ["\0", "\r", "\n"]) and
      ".." not in Path.split(directory) and
      Enum.any?(Path.split(directory), &(&1 not in ["/", "~", "."]))
  end

  defp valid_directory?(_directory), do: false

  # Keep the operator's first spelling, including an active deployment alias.
  # A missing path has no filesystem identity yet and must still be reported.
  defp distinct_roots(paths) do
    paths
    |> Enum.map(&Path.expand/1)
    |> Enum.uniq_by(fn path ->
      case File.stat(path) do
        {:ok, %{type: :directory, inode: inode} = stat} when inode > 0 ->
          {stat.major_device, stat.minor_device, inode}

        _ ->
          path
      end
    end)
  end

  def target_paths(config) do
    by_name = config |> LocalStore.field(:targets, []) |> LocalStore.paths_by_name()

    for {name, [_ | _] = paths} <- by_name, into: %{} do
      # Retain the existing manifest representation for single-directory targets.
      case paths do
        [path] -> {name, path}
        paths -> {name, Enum.sort(paths)}
      end
    end
  end

  def scan(local, effective) do
    active =
      effective
      |> LocalStore.field(:targets, [])
      |> LocalStore.paths_by_name()
      |> Map.get("agents", [])
      |> Enum.filter(&(is_binary(&1) and byte_size(&1) in 1..1024 and String.valid?(&1)))
      |> distinct_roots()

    roots =
      (active ++
         Enum.map(LocalStore.field(local, :targets, []), &LocalStore.field(&1, :path)) ++
         @default_roots)
      |> Enum.filter(&(is_binary(&1) and byte_size(&1) in 1..1024 and String.valid?(&1)))
      |> distinct_roots()

    limit = Map.get(effective, :skill_inventory_limit, @legacy_max_skills)

    {directories, {_remaining, truncated?}} =
      Enum.map_reduce(
        Enum.take(roots, @max_directories),
        {limit, length(roots) > @max_directories},
        fn path, {remaining, truncated?} ->
          {directory, remaining, limited?} =
            scan_directory(path, LocalStore.field(local, :host_id), remaining)

          {directory, {remaining, truncated? or limited?}}
        end
      )

    {directories, _cache} = Enum.map_reduce(directories, %{}, &invocation_metadata/2)

    %{
      "directories" => directories,
      "active_directories" => Enum.take(active, @max_directories),
      "active_directory" => List.first(active),
      "truncated" => truncated?
    }
  end

  # Distinct roots may contain individual links to the same document.
  defp invocation_metadata(directory, cache) do
    {rows, cache} =
      Enum.map_reduce(directory["skills"], cache, fn row, cache ->
        path = Path.join([directory["path"], row["name"], "SKILL.md"])
        {value, cache} = invocation_flag(path, cache)
        row = if is_boolean(value), do: Map.put(row, "disable_model_invocation", value), else: row
        {row, cache}
      end)

    {%{directory | "skills" => rows}, cache}
  end

  defp invocation_flag(path, cache) do
    case File.stat(path, time: :posix) do
      {:ok, %{type: :regular, size: size} = stat} when size in 1..@max_document_bytes ->
        key = {stat.major_device, stat.minor_device, stat.inode, size, stat.ctime, stat.mtime}

        case cache do
          %{^key => value} ->
            {value, cache}

          _ ->
            value = read_invocation_flag(path, size)
            {value, Map.put(cache, key, value)}
        end

      _ ->
        {nil, cache}
    end
  end

  defp read_invocation_flag(path, size) do
    with {:ok, {:ok, bytes}} <- File.open(path, [:read, :binary], &:file.read(&1, size + 1)),
         true <- byte_size(bytes) == size,
         {:ok, document} <- Parser.parse(bytes) do
      Map.get(document.metadata, "disable-model-invocation", false)
    else
      _ -> nil
    end
  end

  defp scan_directory(path, owner, remaining) do
    case File.ls(path) do
      {:ok, entries} ->
        skills =
          entries
          |> Enum.sort()
          |> Stream.filter(fn name ->
            String.valid?(name) and byte_size(name) <= 255 and not String.starts_with?(name, ".") and
              File.regular?(Path.join([path, name, "SKILL.md"]))
          end)
          |> Enum.take(remaining + 1)

        rows =
          Enum.map(Enum.take(skills, remaining), fn name ->
            %{"name" => name, "managed" => Installer.managed?(Path.join(path, name), owner)}
          end)

        {%{"path" => path, "status" => "available", "skills" => rows}, remaining - length(rows),
         length(skills) > remaining}

      {:error, reason} ->
        status = if reason == :enoent, do: "missing", else: "unavailable"
        {%{"path" => path, "status" => status, "skills" => []}, remaining, false}
    end
  end
end
