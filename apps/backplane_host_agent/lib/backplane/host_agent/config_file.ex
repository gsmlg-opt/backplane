defmodule Backplane.HostAgent.ConfigFile do
  @moduledoc """
  Reads and edits the connected agent's local config. The source is captured
  locally when the channel joins. Its path and connection identity are never
  taken from a remote request. Saving changes the file for the next startup.
  """

  alias Backplane.HostAgent.Config
  alias Backplane.HostAgent.Memory.PrivacyFilter

  @max_bytes 65_536
  @token_marker "__BACKPLANE_HOST_TOKEN__"

  def read(%{path: path} = source) do
    with {:ok, target} <- resolve(path),
         {:ok, bytes} <- read_file(target),
         {:ok, document} <- decode(bytes, path),
         :ok <- same_connection(document, source),
         {:ok, content} <- hide_token(document, bytes, path) do
      {:ok, snapshot(path, target, bytes, content)}
    end
  end

  def write(%{path: path} = source, revision, content)
      when is_binary(revision) and is_binary(content) and byte_size(content) <= @max_bytes do
    with {:ok, target} <- resolve(path) do
      :global.trans(
        {{__MODULE__, target}, self()},
        fn -> save(source, target, revision, content) end,
        [node()]
      )
    end
  end

  def write(_source, _revision, content)
      when is_binary(content) and byte_size(content) > @max_bytes,
      do: {:error, :too_large}

  def write(_source, _revision, _content), do: {:error, :invalid_config}

  defp save(%{path: path} = source, target, revision, content) do
    with {:ok, current} <- read_file(target),
         :ok <- check_revision(revision, target, current),
         {:ok, original} <- decode(current, path),
         :ok <- same_connection(original, source),
         {:ok, _visible} <- hide_token(original, current, path),
         {:ok, draft} <- decode(content, path),
         :ok <- same_connection(draft, source),
         :ok <- public_document(draft, content),
         {:ok, bytes, document} <- restore_token(original, draft, content, path),
         :ok <- validate_wire_edit(original, document),
         :ok <- validate(document, path),
         :ok <- replace_file(path, target, current, bytes) do
      {:ok, snapshot(path, target, bytes, content)}
    end
  end

  defp snapshot(path, target, bytes, content) do
    %{
      "path" => path,
      "format" => Atom.to_string(Config.format(path)),
      "revision" => revision(target, bytes),
      "content" => content
    }
  end

  defp revision(path, bytes),
    do: :crypto.hash(:sha256, [path, 0, bytes]) |> Base.encode16(case: :lower)

  defp check_revision(expected, path, bytes) do
    if expected == revision(path, bytes), do: :ok, else: {:error, :conflict}
  end

  defp decode(bytes, path) do
    case Formata.decode(bytes, Config.format(path)) do
      {:ok, %{"agent" => agent} = document} when is_map(agent) -> {:ok, document}
      _ -> {:error, :invalid_config}
    end
  end

  defp same_connection(%{"agent" => agent}, %{host_id: host_id, hub_url: hub_url}) do
    if agent["host_id"] == host_id and is_binary(agent["hub_url"]) and
         String.trim_trailing(agent["hub_url"], "/") == hub_url and
         match?(%URI{userinfo: nil, query: nil, fragment: nil}, URI.parse(hub_url)),
       do: :ok,
       else: {:error, :protected_settings}
  end

  # Preserve comments, unknown fields and spelling. Verify the substitution
  # against the full parsed document so aliases cannot copy the token elsewhere.
  defp hide_token(%{"agent" => %{"token" => token}} = document, bytes, path)
       when is_binary(token) and byte_size(token) > 0 do
    expected = put_in(document, ["agent", "token"], @token_marker)

    with false <- String.contains?(bytes, @token_marker),
         {:ok, content} <- substitute(bytes, token, @token_marker),
         {:ok, ^expected} <- decode(content, path),
         false <- token_in?(expected, token),
         :ok <- public_document(expected, content) do
      {:ok, content}
    else
      {:error, :too_large} = error -> error
      _ -> {:error, :protected_settings}
    end
  end

  defp hide_token(_document, _bytes, _path), do: {:error, :protected_settings}

  # Keep unknown settings intact. Configs with additional credential fields or
  # recognizable secrets in comments need a local edit before being displayed.
  defp public_document(document, content) do
    {:ok, fields} =
      document
      |> update_in(["agent"], &Map.delete(&1, "token"))
      |> Formata.Transform.temporal_to_iso8601()

    comments = Regex.scan(~r/#[^\r\n]*/, content) |> List.flatten()
    {_filtered, metadata} = PrivacyFilter.filter(%{"fields" => fields, "comments" => comments})

    if metadata["redaction_count"] == 0 and metadata["private_blocks_removed"] == 0 and
         not Regex.match?(~r/\bbha_[A-Za-z0-9_-]{43}\b/, content),
       do: :ok,
       else: {:error, :protected_settings}
  end

  defp token_in?(text, token) when is_binary(text), do: String.contains?(text, token)
  defp token_in?(%_struct{}, _token), do: false

  defp token_in?(map, token) when is_map(map),
    do: Enum.any?(map, fn {key, value} -> token_in?(key, token) or token_in?(value, token) end)

  defp token_in?(list, token) when is_list(list), do: Enum.any?(list, &token_in?(&1, token))
  defp token_in?(_value, _token), do: false

  defp restore_token(original, %{"agent" => %{"token" => @token_marker}} = draft, content, path) do
    token = original["agent"]["token"]
    expected = put_in(draft, ["agent", "token"], token)

    with false <- String.contains?(content, token) or token_in?(draft, token),
         {:ok, bytes} <- substitute(content, @token_marker, token),
         {:ok, ^expected} <- decode(bytes, path) do
      {:ok, bytes, expected}
    else
      {:error, :too_large} = error -> error
      _ -> {:error, :protected_settings}
    end
  end

  defp restore_token(_original, _draft, _content, _path), do: {:error, :protected_settings}

  defp substitute(bytes, from, to) do
    case :binary.matches(bytes, from) do
      [_match] when byte_size(bytes) - byte_size(from) + byte_size(to) <= @max_bytes ->
        {:ok, :binary.replace(bytes, from, to)}

      [_match] ->
        {:error, :too_large}

      _ ->
        {:error, :protected_settings}
    end
  end

  defp validate_wire_edit(%{"agent" => %{"wire_format" => _}}, %{"agent" => agent})
       when not is_map_key(agent, "wire_format"),
       do: {:error, :invalid_config}

  defp validate_wire_edit(_original, _document), do: :ok

  defp validate(document, path) do
    agent = document["agent"]

    with true <- text?(agent["manifest_path"]),
         true <- is_nil(agent["work_dir"]) or text?(agent["work_dir"]),
         true <- valid_targets?(document["targets"]),
         {:ok, config} <- Config.from_document(document, path),
         true <- text?(config.machine_name) and is_binary(config.socket_url),
         true <- is_binary(config.http_bind) and config.http_port in 0..65_535,
         true <- is_integer(config.interval_ms) and config.interval_ms > 0 do
      :ok
    else
      _ -> {:error, :invalid_config}
    end
  rescue
    # Config parsing errors can include the parsed document. Return a safe code.
    _ -> {:error, :invalid_config}
  end

  defp text?(value),
    do: is_binary(value) and String.trim(value) != "" and not String.contains?(value, "\0")

  defp valid_targets?(nil), do: true

  defp valid_targets?(targets) when is_list(targets) do
    Enum.all?(targets, fn
      %{"enabled" => false} -> true
      %{"name" => name, "path" => path} -> text?(name) and text?(path)
      _ -> false
    end)
  end

  defp valid_targets?(_targets), do: false

  defp resolve(path, remaining \\ 32) do
    case File.read_link(path) do
      {:ok, dest} when remaining > 0 ->
        resolve(Path.expand(dest, Path.dirname(path)), remaining - 1)

      {:error, :einval} ->
        {:ok, path}

      _ ->
        {:error, :unavailable}
    end
  end

  defp read_file(path) do
    case File.lstat(path) do
      {:ok, %{type: :regular, size: size}} when size <= @max_bytes ->
        case File.open(path, [:raw, :binary, :read], &:file.read(&1, @max_bytes + 1)) do
          {:ok, {:ok, bytes}} when byte_size(bytes) <= @max_bytes -> {:ok, bytes}
          {:ok, {:ok, _bytes}} -> {:error, :too_large}
          {:ok, :eof} -> {:error, :invalid_config}
          _ -> {:error, :unavailable}
        end

      {:ok, %{type: :regular}} ->
        {:error, :too_large}

      {:ok, %{type: :symlink}} ->
        {:error, :read_only}

      _ ->
        {:error, :unavailable}
    end
  end

  defp replace_file(_path, _target, bytes, bytes), do: :ok

  defp replace_file(path, target, original, bytes) do
    directory =
      target <> ".tmp-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

    tmp = Path.join(directory, "config")

    with :ok <- File.mkdir(directory) do
      try do
        # The staging directory keeps the contents private until the rename,
        # even while restoring the operator's group and access permissions.
        with :ok <- File.chmod(directory, 0o700),
             :ok <- File.write(tmp, bytes, [:binary, :exclusive, :sync]),
             {:ok, ^target} <- resolve(path),
             {:ok, ^original} <- read_file(target),
             :ok <- preserve_access(target, tmp),
             :ok <- File.rename(tmp, target) do
          :ok
        else
          {:ok, _changed} ->
            {:error, :conflict}

          {:error, reason} when reason in [:read_only, :eacces, :eperm, :erofs] ->
            {:error, :read_only}

          _ ->
            {:error, :unavailable}
        end
      after
        File.rm(tmp)
        File.rmdir(directory)
      end
    else
      {:error, reason} when reason in [:eacces, :eperm, :erofs] -> {:error, :read_only}
      _ -> {:error, :unavailable}
    end
  end

  defp preserve_access(target, tmp) do
    with {:ok, %{type: :regular, access: :read_write, mode: mode} = original}
         when Bitwise.band(mode, 0o222) != 0 <- File.lstat(target),
         {:ok, staged} <- File.stat(tmp),
         :ok <- preserve_owner(tmp, original, staged) do
      File.chmod(tmp, Bitwise.band(mode, 0o7777))
    else
      _ -> {:error, :read_only}
    end
  end

  defp preserve_owner(_path, %{uid: uid, gid: gid}, %{uid: uid, gid: gid}), do: :ok

  defp preserve_owner(path, %{uid: uid, gid: gid}, _staged),
    do: :file.change_owner(path, uid, gid)
end
