defmodule Backplane.HostAgent.ShellHistory.Import do
  @moduledoc """
  Pure, bounded parsing of a history file explicitly selected by its owner.

  `preview/3` seals an approved byte prefix and returns counts, never command
  bodies. `source_id` and `generation` are caller-supplied opaque ASCII strings
  (1..128 characters from `A-Za-z0-9_.:-`), not file paths. The caller obtains a
  stable file snapshot and keeps the selected file generation with the preview.

  `plan/3` verifies that prefix and emits a page with deterministic execution
  identities. Persist the policy-filtered events and the returned manifest in
  one transaction, including pages whose events are all rejected. The position
  counts source records, not accepted commands. No filesystem, clock, database,
  environment, model, or network access occurs in this module.

  Timestamped Bash records and Zsh escaped continuations preserve multiline
  commands. Unmarked Bash history has no reliable general multiline boundary;
  only explicit backslash continuations can be grouped. Reject Bash here-doc
  markers and private-mode switches before interpreting record boundaries.
  Fish's native history may have collapsed repeated executions.
  """

  import Bitwise

  @max_bytes 64 * 1024 * 1024
  @max_records 1_000_000
  @max_page 1_000
  @uuid_namespace <<0x6BA7B811::32, 0x9DAD::16, 0x11D1::16, 0x80B4::16, 0x00C04FD430C8::48>>
  @identity ~r/\A[A-Za-z0-9_.:-]{1,128}\z/

  @type format :: :bash | :zsh | :fish
  @type manifest :: %{String.t() => term()}

  @doc "Seals an explicitly approved prefix; opts require :source_id and :generation."
  @spec preview(binary(), format(), keyword()) :: {:ok, map()} | {:error, atom()}
  def preview(bytes, format, opts \\ [])

  def preview(bytes, format, opts) when is_binary(bytes) and is_list(opts) do
    source_id = Keyword.get(opts, :source_id)
    generation = Keyword.get(opts, :generation)
    boundary = Keyword.get(opts, :boundary_bytes, byte_size(bytes))

    with :ok <- identities(source_id, generation),
         :ok <- format_valid(format),
         {:ok, prefix} <- prefix(bytes, boundary, opts),
         {:ok, records, warnings} <- parse(prefix, format, opts) do
      manifest = %{
        "version" => 1,
        "source_id" => source_id,
        "generation" => generation,
        "shell" => Atom.to_string(format),
        "position" => 0,
        "record_count" => length(records),
        "boundary_bytes" => boundary,
        "boundary_sha256" => digest(prefix)
      }

      {:ok,
       %{
         manifest: manifest,
         summary: %{
           record_count: length(records),
           unknown_timestamps: Enum.count(records, &is_nil(&1.occurred_at)),
           multiline_commands: Enum.count(records, &String.contains?(&1.command, "\n")),
           approved_bytes: boundary
         },
         warnings: warnings
       }}
    end
  end

  def preview(_, _, _), do: {:error, :invalid_input}

  @doc "Plans at most :limit records without changing the approved import boundary."
  @spec plan(binary(), manifest(), keyword()) :: {:ok, map()} | {:error, atom()}
  def plan(bytes, manifest, opts \\ [])

  def plan(bytes, manifest, opts) do
    with {:ok, pages} <- pages(bytes, manifest, opts) do
      {:ok, Enum.at(pages, 0)}
    end
  end

  @doc "Validates and parses once, then lazily yields pages suitable for atomic commits."
  @spec pages(binary(), manifest(), keyword()) :: {:ok, Enumerable.t()} | {:error, atom()}
  def pages(bytes, manifest, opts \\ [])

  def pages(bytes, manifest, opts)
      when is_binary(bytes) and is_map(manifest) and is_list(opts) do
    limit = Keyword.get(opts, :limit, 100)

    with :ok <- manifest_valid(manifest),
         true <- is_integer(limit) and limit in 1..@max_page,
         {:ok, prefix} <- prefix(bytes, manifest["boundary_bytes"], opts),
         true <- digest(prefix) == manifest["boundary_sha256"],
         {:ok, records, _warnings} <- parse(prefix, format(manifest["shell"]), opts),
         true <- length(records) == manifest["record_count"],
         true <- manifest["position"] <= length(records) do
      position = manifest["position"]
      remaining = Enum.drop(records, position)

      stream =
        Stream.unfold({remaining, position}, fn
          :done ->
            nil

          {records, position} ->
            {page, rest} = Enum.split(records, limit)
            next_position = position + length(page)

            events =
              page
              |> Enum.with_index(position + 1)
              |> Enum.map(fn {record, ordinal} -> event(record, manifest, ordinal) end)

            result = %{
              events: events,
              manifest: Map.put(manifest, "position", next_position),
              done?: rest == []
            }

            next = if rest == [], do: :done, else: {rest, next_position}
            {result, next}
        end)

      {:ok, stream}
    else
      false -> {:error, :invalid_or_changed_manifest}
      {:error, _} = error -> error
    end
  end

  def pages(_, _, _), do: {:error, :invalid_input}

  defp identities(source_id, generation) do
    if is_binary(source_id) and is_binary(generation) and
         Regex.match?(@identity, source_id) and Regex.match?(@identity, generation),
       do: :ok,
       else: {:error, :invalid_identity}
  end

  defp format_valid(value) when value in [:bash, :zsh, :fish], do: :ok
  defp format_valid(_), do: {:error, :unsupported_format}

  defp format("bash"), do: :bash
  defp format("zsh"), do: :zsh
  defp format("fish"), do: :fish

  defp manifest_valid(manifest) do
    with :ok <- identities(manifest["source_id"], manifest["generation"]),
         true <- manifest["version"] == 1,
         true <- manifest["shell"] in ["bash", "zsh", "fish"],
         true <- is_integer(manifest["position"]) and manifest["position"] >= 0,
         true <- is_integer(manifest["record_count"]) and manifest["record_count"] >= 0,
         true <- is_binary(manifest["boundary_sha256"]),
         true <- Regex.match?(~r/\A[0-9a-f]{64}\z/, manifest["boundary_sha256"]) do
      :ok
    else
      _ -> {:error, :invalid_manifest}
    end
  end

  defp prefix(bytes, boundary, opts) do
    max_bytes = Keyword.get(opts, :max_bytes, @max_bytes)

    cond do
      not is_integer(max_bytes) or max_bytes < 0 ->
        {:error, :invalid_limit}

      not is_integer(boundary) or boundary < 0 ->
        {:error, :invalid_boundary}

      boundary > byte_size(bytes) ->
        {:error, :source_truncated}

      boundary > max_bytes ->
        {:error, :source_too_large}

      true ->
        selected = binary_part(bytes, 0, boundary)

        cond do
          :binary.match(selected, <<0>>) != :nomatch ->
            {:error, :nul_in_history}

          selected != "" and not String.ends_with?(selected, "\n") ->
            {:error, :unterminated_record_boundary}

          true ->
            {:ok, selected}
        end
    end
  end

  defp parse(bytes, shell, opts) do
    max_records = Keyword.get(opts, :max_records, @max_records)

    with true <- is_integer(max_records) and max_records >= 0,
         {:ok, text} <- decode(bytes, shell),
         :ok <- check_boundaries(text, shell),
         lines = text |> String.split("\n") |> Enum.drop(-1),
         {:ok, records, warnings} <- parse_lines(lines, shell),
         true <- length(records) <= max_records do
      {:ok, records, warnings}
    else
      false -> {:error, :record_limit_exceeded}
      {:error, _} = error -> error
    end
  end

  # Native files can interleave sessions. Even a timestamp-looking line might
  # be here-doc input. Never guess where a private span ends or resume inside it.
  defp check_boundaries(text, shell) do
    cond do
      shell == :bash and Regex.match?(~r/<(?:\\\n)*</, text) ->
        {:error, :ambiguous_bash_heredoc}

      String.contains?(text, "BACKPLANE_HISTORY_PRIVATE") ->
        {:error, :private_history}

      shell == :fish and String.contains?(text, "fish_private_mode") ->
        {:error, :private_history}

      shell == :zsh and
          Regex.match?(~r/\b(?:HISTSIZE=["']?(?:-\d+|0+|1)|unset\s+HISTSIZE)\b/, text) ->
        {:error, :private_history}

      true ->
        :ok
    end
  end

  defp parse_lines(lines, :bash) do
    # Timestamps are the only native unambiguous delimiter for lithist records.
    if Enum.any?(lines, &Regex.match?(~r/\A#[0-9]+\z/, &1)) do
      {records, pending, timestamp, prelude} =
        Enum.reduce(lines, {[], [], nil, []}, fn line, {records, pending, time, prelude} ->
          case Regex.run(~r/\A#([0-9]+)\z/, line) do
            [_, seconds] ->
              records = append_bash(records, pending, time)
              {records, [], integer(seconds), prelude}

            _ when is_nil(time) ->
              {records, pending, time, [line | prelude]}

            _ ->
              {records, [line | pending], time, prelude}
          end
        end)

      with true <- pending != [],
           {:ok, first} <- plain_bash(Enum.reverse(prelude)) do
        records = first ++ Enum.reverse(append_bash(records, pending, timestamp))
        warnings = if prelude == [], do: [], else: [:bash_unmarked_boundaries]
        {:ok, records, warnings}
      else
        false -> {:error, :unfinished_bash_record}
        {:error, _} = error -> error
      end
    else
      with {:ok, records} <- plain_bash(lines) do
        warnings = if lines == [], do: [], else: [:bash_unmarked_boundaries]
        {:ok, records, warnings}
      end
    end
  end

  defp parse_lines(lines, :zsh) do
    with {:ok, commands} <- join_continuations(lines, :zsh) do
      records =
        Enum.map(commands, fn %{command: command} ->
          case Regex.run(~r/\A: ([0-9]+):([0-9]+);([\s\S]*)\z/, command) do
            [_, "0", _duration, text] ->
              # Zsh assigns time 0 when loading records without timestamps.
              record(text, nil)

            [_, seconds, "0", text] ->
              record(text, integer(seconds))

            [_, seconds, duration, text] ->
              record(text, integer(seconds), integer(duration) * 1000)

            _ ->
              record(String.replace_prefix(command, "\\:", ":"), nil)
          end
        end)

      {:ok, records, []}
    end
  end

  defp parse_lines(lines, :fish) do
    Enum.reduce_while(lines, {:ok, [], nil}, fn line, {:ok, records, current} ->
      cond do
        String.starts_with?(line, "- cmd: ") ->
          case unescape_fish(binary_part(line, 7, byte_size(line) - 7), []) do
            {:ok, command} ->
              records = if current, do: [current | records], else: records
              {:cont, {:ok, records, record(command, nil)}}

            error ->
              {:halt, error}
          end

        current && String.starts_with?(line, "  when: ") ->
          case Integer.parse(binary_part(line, 8, byte_size(line) - 8)) do
            {seconds, ""} when seconds >= 0 ->
              if current.occurred_at == nil do
                {:cont, {:ok, records, %{current | occurred_at: seconds}}}
              else
                {:halt, {:error, :duplicate_fish_timestamp}}
              end

            _ ->
              {:halt, {:error, :invalid_fish_timestamp}}
          end

        line == "" ->
          {:cont, {:ok, records, current}}

        current &&
            (line == "  paths:" or String.starts_with?(line, "    - ") or
               Regex.match?(~r/\A  added_when: [0-9]+\z/, line)) ->
          # Native required paths are not an execution cwd; do not import them.
          {:cont, {:ok, records, current}}

        true ->
          {:halt, {:error, :invalid_fish_history}}
      end
    end)
    |> case do
      {:ok, records, nil} ->
        {:ok, Enum.reverse(records), []}

      {:ok, records, current} ->
        {:ok, Enum.reverse([current | records]), [:fish_native_deduplication]}

      error ->
        error
    end
  end

  defp append_bash(records, [], _), do: records

  defp append_bash(records, pending, timestamp),
    do: [record(pending |> Enum.reverse() |> Enum.join("\n"), timestamp) | records]

  defp plain_bash(lines) do
    # Backslash-newline is part of Bash source text and must remain in it.
    join_continuations(lines, :bash)
  end

  defp join_continuations(lines, shell) do
    {records, pending} =
      Enum.reduce(lines, {[], []}, fn line, {records, pending} ->
        if continued?(line, shell) do
          part = if shell == :zsh, do: binary_part(line, 0, byte_size(line) - 1), else: line
          {records, [part | pending]}
        else
          # Zsh adds one padding space to a record ending in backslashes, with
          # optional existing spaces, so that it cannot look like continuation.
          line =
            if shell == :zsh and Regex.match?(~r/\\ +\z/, line),
              do: binary_part(line, 0, byte_size(line) - 1),
              else: line

          command = [line | pending] |> Enum.reverse() |> Enum.join("\n")
          {[record(command, nil) | records], []}
        end
      end)

    if pending == [], do: {:ok, Enum.reverse(records)}, else: {:error, :unfinished_continuation}
  end

  defp continued?(line, :zsh), do: String.ends_with?(line, "\\")

  defp continued?(line, :bash) do
    tail = byte_size(line) - byte_size(String.trim_trailing(line, "\\"))
    rem(tail, 2) == 1
  end

  defp decode(bytes, :zsh) do
    # Zsh writes its native Meta byte (0x83) followed by byte XOR 0x20 even
    # inside UTF-8. Decode before validating text; hash the original file bytes.
    with {:ok, text} <- unmetafy(bytes, []) do
      valid_text(text)
    end
  end

  defp decode(bytes, _), do: valid_text(bytes)

  defp valid_text(bytes) do
    cond do
      not String.valid?(bytes) ->
        {:error, :invalid_utf8}

      :binary.match(bytes, <<0>>) != :nomatch ->
        {:error, :nul_in_history}

      bytes != "" and not String.ends_with?(bytes, "\n") ->
        {:error, :unterminated_record_boundary}

      true ->
        {:ok, bytes}
    end
  end

  defp unmetafy(bytes, acc) do
    case :binary.match(bytes, <<0x83>>) do
      :nomatch ->
        {:ok, [bytes | acc] |> Enum.reverse() |> IO.iodata_to_binary()}

      {offset, 1} ->
        case bytes do
          <<head::binary-size(offset), 0x83, byte, rest::binary>> ->
            unmetafy(rest, [<<bxor(byte, 0x20)>>, head | acc])

          _ ->
            {:error, :invalid_zsh_meta}
        end
    end
  end

  # Fish escapes only a literal backslash and newline; it is not general YAML.
  defp unescape_fish(bytes, acc) do
    case :binary.match(bytes, "\\") do
      :nomatch ->
        {:ok, [bytes | acc] |> Enum.reverse() |> IO.iodata_to_binary()}

      {offset, 1} ->
        case bytes do
          <<head::binary-size(offset), "\\n", rest::binary>> ->
            unescape_fish(rest, ["\n", head | acc])

          <<head::binary-size(offset), "\\\\", rest::binary>> ->
            unescape_fish(rest, ["\\", head | acc])

          _ ->
            {:error, :invalid_fish_escape}
        end
    end
  end

  defp record(command, timestamp, duration \\ nil),
    do: %{command: command, occurred_at: timestamp, duration_ms: duration}

  defp integer(value), do: String.to_integer(value)
  defp digest(value), do: :crypto.hash(:sha256, value) |> Base.encode16(case: :lower)

  defp event(record, manifest, ordinal) do
    identity =
      Enum.join(
        [
          "backplane-shell-import-v1",
          manifest["source_id"],
          manifest["generation"],
          manifest["shell"]
        ],
        "\0"
      )

    %{
      "event_id" => uuid(identity <> "\0" <> Integer.to_string(ordinal)),
      "shell" => manifest["shell"],
      "session_id" => "import-" <> digest(identity),
      "seq" => ordinal,
      "command" => record.command,
      "cwd" => nil,
      "occurred_at" => record.occurred_at,
      "duration_ms" => record.duration_ms,
      "exit_code" => nil,
      "source" => "import",
      "revision" => 1
    }
  end

  defp uuid(name) do
    <<a::32, b::16, c::16, d::16, e::48, _::binary>> = :crypto.hash(:sha, @uuid_namespace <> name)

    <<a::32, b::16, bor(band(c, 0x0FFF), 0x5000)::16, bor(band(d, 0x3FFF), 0x8000)::16, e::48>>
    |> Base.encode16(case: :lower)
    |> then(fn <<a::binary-size(8), b::binary-size(4), c::binary-size(4), d::binary-size(4),
                 e::binary-size(12)>> ->
      Enum.join([a, b, c, d, e], "-")
    end)
  end
end
