defmodule Backplane.Plugins.Git do
  @moduledoc """
  Fetches one pinned Git snapshot without checking out or executing its content.
  Symlinks and submodules are omitted and never followed.
  """

  def snapshot(url, ref, opts \\ []) do
    with {:ok, commit, files, _modes} <- snapshot_with_metadata(url, ref, opts),
         do: {:ok, commit, files}
  end

  def snapshot_with_metadata(url, ref, opts \\ []) do
    with_snapshot(url, ref, opts, fn directory, commit, tree, env ->
      with :ok <- prefetch_blobs(directory, tree, env, opts),
           {:ok, files, modes} <- read_tree(directory, tree, env, opts),
           do: {:ok, commit, files, modes}
    end)
  end

  @doc "Read multiple package subtrees from one fetched commit, retaining individual errors."
  def snapshots_with_metadata(url, ref, paths, opts \\ []) do
    with_snapshot(url, ref, opts, fn directory, commit, tree, env ->
      paths =
        case opts[:paths_for_commit] do
          nil -> paths
          select -> select.(commit)
        end

      if paths == [] do
        {:ok, commit, %{}}
      else
        with :ok <-
               prefetch_blobs(directory, tree, env, Keyword.put(opts, :path_prefixes, paths)),
             {:ok, snapshots} <- read_packages(directory, tree, env, paths, opts),
             do: {:ok, commit, snapshots}
      end
    end)
  end

  defp with_snapshot(url, ref, opts, callback) do
    with :ok <- validate_url(url, opts), {:ok, env} <- credential_env(url, opts) do
      temporary(
        fn directory ->
          with {:ok, _} <- command(["init", "--quiet", directory], env),
               {:ok, _} <- command(["-C", directory, "config", "remote.origin.url", url], env),
               {:ok, _} <-
                 command(["-C", directory, "config", "remote.origin.promisor", "true"], env),
               {:ok, _} <-
                 command(
                   ["-C", directory, "config", "remote.origin.partialclonefilter", "blob:none"],
                   env
                 ),
               {:ok, _} <-
                 command(
                   [
                     "-C",
                     directory,
                     "fetch",
                     "--quiet",
                     "--filter=blob:none",
                     "--depth=1",
                     "--",
                     "origin",
                     ref
                   ],
                   env
                 ),
               {:ok, commit} <- command(["-C", directory, "rev-parse", "FETCH_HEAD"], env),
               commit <- String.trim(commit),
               {:ok, tree} <- command(["-C", directory, "ls-tree", "-rz", commit], env) do
            callback.(directory, commit, tree, env)
          end
        end,
        opts
      )
    end
  end

  def credential_env(url, opts) do
    proxy_url = Keyword.get(opts, :proxy_url)

    case Keyword.get(opts, :credential_name) do
      name when name in [nil, ""] ->
        {:ok, git_env(proxy_url, [])}

      name ->
        with :ok <- validate_url(url, opts),
             {:ok, headers} <- authenticated_headers(url, name) do
          {:ok, git_env(proxy_url, [{"http.followRedirects", "false"} | headers])}
        end
    end
  end

  @doc """
  Accept an HTTPS Git repository URL for GitHub, GitLab, Gitea, and other hosts.
  Embedded credentials, query strings, and fragments are rejected.
  """
  def validate_url(url, opts) when is_binary(url) do
    cond do
      Keyword.get(opts, :allow_local, false) and Path.type(url) == :absolute ->
        :ok

      https_git_repository?(url) ->
        :ok

      true ->
        {:error, :invalid_git_url}
    end
  end

  def validate_url(_, _), do: {:error, :invalid_git_url}

  @doc "Accept HTTPS publishing targets without embedded credentials, query or fragment."
  def validate_publish_url(url, opts \\ [])

  def validate_publish_url(url, opts) when is_binary(url) do
    if Keyword.get(opts, :allow_local, false) and Path.type(url) == :absolute do
      :ok
    else
      with false <- Regex.match?(~r/[[:space:][:cntrl:]\\]/, url),
           {:ok,
            %URI{
              scheme: "https",
              host: host,
              port: port,
              userinfo: nil,
              query: nil,
              fragment: nil
            }} <-
             URI.new(url),
           true <- valid_host?(host) and is_integer(port) and port in 1..65535 do
        :ok
      else
        _ -> {:error, :invalid_publish_url}
      end
    end
  end

  def validate_publish_url(_, _), do: {:error, :invalid_publish_url}

  @doc """
  Limit HTTP Basic token authentication to this publishing URL and disable redirects.
  Vault metadata `git_username` defaults to `x-access-token`; the token is the password.
  The target server must support this authentication contract. No credentials enter argv.
  """
  def publish_env(url, opts \\ []) do
    with :ok <- validate_publish_url(url, opts),
         {:ok, headers} <- publish_headers(url, Keyword.get(opts, :credential_name)) do
      {:ok, git_env(Keyword.get(opts, :proxy_url), [{"http.followRedirects", "false"} | headers])}
    end
  end

  defp publish_headers(_url, name) when name in [nil, ""], do: {:ok, []}
  defp publish_headers(url, name), do: authenticated_headers(url, name)

  defp authenticated_headers(url, name) do
    with {:ok, token, meta} <- Backplane.Settings.Credentials.fetch_with_meta(name),
         true <- meta.auth_type in [nil, "api_key"],
         username <- Map.get(meta.metadata, "git_username", "x-access-token"),
         true <- is_binary(username) and username != "" and not String.contains?(username, ":") do
      {:ok,
       [
         {"http.#{url}.extraheader",
          "Authorization: Basic " <> Base.encode64(username <> ":" <> token)}
       ]}
    else
      false -> {:error, :unsupported_git_credential}
      error -> error
    end
  end

  defp git_env(proxy_url, settings) do
    # Force libcurl to bypass all proxies for direct connections, including any
    # from Git's own configuration. A selected proxy must never be bypassed.
    {settings, bypass} =
      case proxy_url do
        nil -> {settings, "*"}
        url -> {[{"remote.origin.proxy", url} | settings], nil}
      end

    [
      {"GIT_TERMINAL_PROMPT", "0"},
      {"GIT_CONFIG_NOSYSTEM", "1"},
      {"no_proxy", bypass},
      {"NO_PROXY", bypass},
      {"GIT_CONFIG_COUNT", Integer.to_string(length(settings))}
    ] ++
      Enum.flat_map(Enum.with_index(settings), fn {{key, value}, index} ->
        [{"GIT_CONFIG_KEY_#{index}", key}, {"GIT_CONFIG_VALUE_#{index}", value}]
      end)
  end

  defp https_git_repository?(url) do
    with false <- Regex.match?(~r/[[:space:][:cntrl:]\\]/, url),
         {:ok,
          %URI{
            scheme: "https",
            host: host,
            port: port,
            path: path,
            userinfo: nil,
            query: nil,
            fragment: nil
          }} <- URI.new(url),
         true <- valid_host?(host) and is_integer(port) and port in 1..65535 do
      repository_path?(path)
    else
      _ -> false
    end
  end

  defp repository_path?("/" <> _ = path) do
    case String.split(String.trim_trailing(path, "/"), "/") do
      ["" | segments] when segments != [] ->
        Enum.all?(segments, &(&1 not in ["", ".", ".."]))

      _ ->
        false
    end
  end

  defp repository_path?(_), do: false

  defp valid_host?(host) when is_binary(host) and host != "" do
    Regex.match?(~r/\A[A-Za-z0-9.-]+\z/, host) or
      match?({:ok, _}, :inet.parse_ipv6_address(String.to_charlist(host)))
  end

  defp valid_host?(_), do: false

  def command(args, env \\ [], opts \\ []), do: Backplane.Plugins.GitCommand.run(args, env, opts)

  def temporary(callback, opts \\ []), do: Backplane.Plugins.GitCommand.temporary(callback, opts)

  # Feed object IDs from ls-tree directly to cat-file. Read one bounded batch
  # rather than spawning two processes for every file in a package.
  defp read_tree(directory, tree, env, opts) do
    entries =
      for item <- String.split(tree, <<0>>, trim: true),
          [metadata, path] = String.split(item, "\t", parts: 2),
          included?(path, opts),
          [mode, "blob", oid] <- [String.split(metadata, " ")],
          mode in ["100644", "100755"],
          do: {oid, path, if(mode == "100755", do: 0o755, else: 0o644)}

    count = length(entries)
    limit = Keyword.get(opts, :max_total_bytes, 67_108_864)
    batch = Path.join(directory, "objects")

    with true <- count <= Keyword.get(opts, :max_files, 10_000),
         :ok <- File.write(batch, Enum.map(entries, fn {oid, _, _} -> [oid, "\n"] end)),
         {:ok, data} <-
           command(["-C", directory, "cat-file", "--batch"], env,
             stdin_path: batch,
             max_output_bytes: limit + count * 100
           ) do
      read_blobs(entries, data, limit, %{}, %{})
    else
      false -> {:error, :snapshot_too_large}
      {:error, :git_output_too_large} -> {:error, :snapshot_too_large}
      error -> error
    end
  end

  defp read_blobs([], "", _, files, modes), do: {:ok, files, modes}
  defp read_blobs([], _, _, _, _), do: {:error, :invalid_git_entry}

  defp read_blobs([{oid, path, mode} | rest], data, left, files, modes) do
    with [header, body] <- :binary.split(data, "\n"),
         [^oid, "blob", size] <- :binary.split(header, " ", [:global]),
         {size, ""} <- Integer.parse(size),
         true <- size <= left,
         <<bytes::binary-size(size), "\n", tail::binary>> <- body do
      read_blobs(rest, tail, left - size, Map.put(files, path, bytes), Map.put(modes, path, mode))
    else
      false -> {:error, :snapshot_too_large}
      _ -> {:error, :invalid_git_entry}
    end
  end

  defp read_packages(directory, tree, env, paths, opts) do
    limit = Keyword.get(opts, :max_sync_bytes, 268_435_456)
    max_files = Keyword.get(opts, :max_sync_files, 50_000)

    Enum.reduce_while(paths, {%{}, 0, 0}, fn path, {packages, size, count} ->
      result = read_tree(directory, tree, env, Keyword.put(opts, :path_prefix, path))

      {size, count} =
        case result do
          {:ok, files, _} ->
            bytes = Enum.reduce(files, size, fn {_, bytes}, n -> n + byte_size(bytes) end)
            {bytes, count + map_size(files)}

          _ ->
            {size, count}
        end

      if size > limit or count > max_files,
        do: {:halt, {:error, :sync_too_large}},
        else: {:cont, {Map.put(packages, path, result), size, count}}
    end)
    |> case do
      {packages, _, _} -> {:ok, packages}
      error -> error
    end
  end

  defp prefetch_blobs(directory, tree, env, opts) do
    wanted =
      tree
      |> String.split(<<0>>, trim: true)
      |> Enum.flat_map(fn entry ->
        [metadata, path] = String.split(entry, "\t", parts: 2)

        case String.split(metadata, " ") do
          [mode, "blob", oid] when mode in ["100644", "100755"] ->
            if included?(path, opts), do: [oid], else: []

          _ ->
            []
        end
      end)
      |> Enum.uniq()

    with true <- length(wanted) <= Keyword.get(opts, :max_sync_files, 50_000),
         {:ok, objects} <-
           command(
             ["-C", directory, "cat-file", "--batch-all-objects", "--batch-check=%(objectname)"],
             env
           ) do
      present = objects |> String.split("\n", trim: true) |> MapSet.new()

      wanted
      |> Enum.reject(&MapSet.member?(present, &1))
      |> Enum.chunk_every(1000)
      |> Enum.reduce_while(:ok, fn objects, :ok ->
        case command(
               [
                 "-C",
                 directory,
                 "fetch",
                 "--quiet",
                 "--no-tags",
                 "--no-write-fetch-head",
                 "--recurse-submodules=no",
                 "--",
                 "origin" | objects
               ],
               env
             ) do
          {:ok, _} -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    else
      false -> {:error, :sync_too_large}
      error -> error
    end
  end

  defp included?(path, opts) do
    case Keyword.get(opts, :paths) do
      paths when is_list(paths) ->
        path in paths

      nil ->
        case Keyword.get(opts, :path_prefixes) do
          prefixes when is_list(prefixes) ->
            Enum.any?(prefixes, &(path == &1 or &1 == "" or String.starts_with?(path, &1 <> "/")))

          nil ->
            case Keyword.get(opts, :path_prefix) do
              nil -> true
              "" -> true
              prefix -> path == prefix or String.starts_with?(path, prefix <> "/")
            end
        end
    end
  end
end
