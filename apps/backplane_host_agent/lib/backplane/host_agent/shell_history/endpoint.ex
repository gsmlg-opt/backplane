defmodule Backplane.HostAgent.ShellHistory.Endpoint do
  @moduledoc """
  Length-prefixed JSON on an owner-only local socket. Never expose history via
  the unauthenticated HTTP capture listener or write an unfiltered fallback file.
  """
  alias Backplane.HostAgent.ShellHistory.{Import, Local, Runtime}
  alias Backplane.ShellHistoryPolicy, as: Policy

  @formats %{"bash" => :bash, "zsh" => :zsh, "fish" => :fish}
  @max_bytes 8 * 1024 * 1024
  @max_frame 12 * 1024 * 1024
  @reasons [:filtered, :private, :invalid, :capacity, :unavailable]

  def listen(opts) do
    Process.flag(:sensitive, true)
    path = Path.join(opts[:dir], "history.sock")
    if match?({:ok, %{type: :other}}, File.lstat(path)), do: File.rm!(path)

    {:ok, socket} =
      :gen_tcp.listen(0, [
        :binary,
        ifaddr: {:local, path},
        active: false,
        packet: 4,
        packet_size: @max_frame,
        send_timeout: 2000,
        backlog: 32
      ])

    File.chmod!(path, 0o600)
    accept(socket, Keyword.put(opts, :counters, :counters.new(length(@reasons), [])))
  end

  defp accept(socket, opts) do
    {:ok, client} = :gen_tcp.accept(socket)

    result =
      Task.Supervisor.start_child(Runtime.Tasks, fn ->
        Process.flag(:sensitive, true)

        receive do
          :ready -> serve(client, opts)
        after
          1000 -> :gen_tcp.close(client)
        end
      end)

    with {:ok, pid} <- result,
         :ok <- :gen_tcp.controlling_process(client, pid) do
      send(pid, :ready)
    else
      _ -> :gen_tcp.close(client)
    end

    accept(socket, opts)
  end

  defp serve(client, opts) do
    with {:ok, data} <- :gen_tcp.recv(client, 0, 2000),
         {:ok, input} <- Formata.JSON.decode(data) do
      response =
        case dispatch(input, opts) do
          {:ok, payload} ->
            %{"ok" => true, "result" => payload}

          {:error, reason} ->
            count(opts, reason)

            %{
              "ok" => false,
              "error" => if(is_atom(reason), do: Atom.to_string(reason), else: "unavailable")
            }
        end

      :gen_tcp.send(client, Formata.JSON.encode!(response))
    end
  rescue
    _ -> count(opts, :unavailable)
  catch
    :exit, _ -> count(opts, :unavailable)
  after
    :gen_tcp.close(client)
  end

  defp count(opts, reason) do
    index = Enum.find_index(@reasons, &(&1 == reason)) || length(@reasons) - 1
    :counters.add(opts[:counters], index + 1, 1)
  end

  def dispatch(%{"op" => "record", "session_id" => session, "seq" => seq, "cwd" => cwd} = p, opts)
      when is_binary(session) and is_integer(seq) and is_binary(cwd) do
    id = id_for(opts[:host_id], session, seq)

    event =
      p
      |> Map.take(~w(session_id seq command shell occurred_at exit_code duration_ms private))
      |> Map.merge(%{
        "event_id" => id,
        "source" => "live",
        "revision" => if(is_nil(p["exit_code"]), do: 1, else: 2),
        "cwd" => Path.basename(cwd),
        "repo" => repo_name(cwd, 12)
      })

    with :ok <- allowed(event, cwd, opts),
         {:ok, _} <- Local.record(opts[:store], event, opts) do
      {:ok, %{"event_id" => id}}
    end
  end

  def dispatch(%{"op" => "search", "query" => term} = p, opts)
      when is_binary(term) and byte_size(term) <= 512 do
    Local.search(
      opts[:store],
      term,
      Map.take(p, ~w(host_id shell cwd repo exit_code since until limit cursor)),
      opts
    )
  end

  def dispatch(%{"op" => "delete", "event_id" => id}, opts) do
    with true <- Policy.uuid?(id),
         {:ok, _} <- Local.delete(opts[:store], id, opts) do
      {:ok, %{"event_id" => id}}
    else
      false -> {:error, :invalid}
      error -> error
    end
  end

  def dispatch(%{"op" => "status"}, opts) do
    counters =
      @reasons
      |> Enum.with_index(1)
      |> Map.new(fn {reason, i} ->
        {Atom.to_string(reason), :counters.get(opts[:counters], i)}
      end)

    with {:ok, page} <- Local.status(opts[:store], opts) do
      {:ok,
       Map.merge(
         Map.take(
           page,
           ~w(cursor last_synced_at lease_expires_at mirror_expires_at mirror_ready entries pending sync_rejected)
         ),
         %{
           "rejections" => counters,
           "sync" => opts[:sync]
         }
       )}
    end
  end

  def dispatch(%{"op" => "agent", "task_id" => task, "query" => q}, opts) do
    with true <-
           opts[:sync] == true and opts[:agent_search] == true and Policy.uuid?(task) and
             Policy.safe?(q),
         {:ok, hello} <- Runtime.request("shell_history_hello", %{"account" => opts[:account]}) do
      payload =
        Map.merge(Map.take(hello, ~w(generation group_id)), %{
          "account" => opts[:account],
          "query" => q,
          "task_id" => task
        })

      Runtime.request("shell_history_agent_search", payload)
    else
      _ -> {:error, :forbidden}
    end
  end

  def dispatch(
        %{
          "op" => op,
          "bytes" => data,
          "source_id" => source,
          "generation" => gen,
          "shell" => shell
        } = p,
        opts
      )
      when op in ["import-preview", "import"] and is_binary(data) do
    with {:ok, format} <- Map.fetch(@formats, shell),
         {:ok, bytes} <- Base.decode64(data),
         true <- byte_size(bytes) <= @max_bytes,
         {:ok, preview} <-
           Import.preview(bytes, format,
             source_id: source,
             generation: gen,
             boundary_bytes: Map.get(p, "boundary_bytes", byte_size(bytes))
           ) do
      approved =
        :crypto.hash(:sha256, :erlang.term_to_binary(preview.manifest, [:deterministic]))
        |> Base.encode16(case: :lower)

      cond do
        op == "import-preview" ->
          {:ok,
           %{
             "preview_id" => approved,
             "summary" => preview.summary,
             "warnings" => preview.warnings
           }}

        approved != p["preview_id"] ->
          {:error, :preview_mismatch}

        true ->
          import_selected(bytes, preview.manifest, opts)
      end
    else
      _ -> {:error, :invalid_preview}
    end
  end

  def dispatch(_, _), do: {:error, :invalid}

  defp import_selected(bytes, manifest, opts) do
    case Local.manifest(opts[:store], manifest["source_id"], manifest["generation"]) do
      {:error, :not_found} ->
        pages(bytes, manifest, opts, 0, 0)

      {:ok, old} ->
        cond do
          Map.drop(old, ["position"]) != Map.drop(manifest, ["position"]) ->
            {:error, :changed_source}

          old["position"] == old["record_count"] ->
            {:ok, %{"accepted" => 0, "skipped" => 0, "position" => old["position"]}}

          true ->
            pages(bytes, old, opts, 0, 0)
        end

      _ ->
        {:error, :unavailable}
    end
  end

  defp pages(bytes, manifest, opts, accepted, skipped) do
    with {:ok, stream} <- Import.pages(bytes, manifest, limit: 100) do
      initial = %{
        "accepted" => accepted,
        "skipped" => skipped,
        "position" => manifest["position"]
      }

      Enum.reduce_while(stream, {:ok, initial}, fn page, {:ok, stats} ->
        safe = Enum.filter(page.events, &(allowed(&1, nil, opts) == :ok))

        case Local.import_page(opts[:store], page.manifest, safe, opts) do
          {:error, _} = error ->
            {:halt, error}

          {:ok, result} ->
            total = stats["accepted"] + result["inserted"]
            rejected = stats["skipped"] + length(page.events) - length(safe)

            {:cont,
             {:ok,
              %{
                "accepted" => total,
                "skipped" => rejected,
                "position" => page.manifest["position"]
              }}}
        end
      end)
    end
  end

  defp allowed(event, cwd, opts) do
    command = event["command"]

    with {:ok, body} when is_map(body) <- Policy.validate(event) do
      if Enum.any?(opts[:exclude_commands] || [], &String.starts_with?(command, &1)) or
           Enum.any?(opts[:exclude_dirs] || [], &excluded?(cwd, &1)) do
        {:error, :private}
      else
        :ok
      end
    end
  end

  defp excluded?(nil, _), do: true

  defp excluded?(cwd, path),
    do: path == "/" or cwd == path or String.starts_with?(cwd, path <> "/")

  defp repo_name(_, 0), do: nil

  defp repo_name(dir, n) do
    parent = Path.dirname(dir)

    cond do
      parent == dir -> nil
      File.exists?(Path.join(dir, ".git")) -> Path.basename(dir)
      true -> repo_name(parent, n - 1)
    end
  end

  defp id_for(host, session, seq) do
    <<a::48, _::4, b::12, _::2, c::62, _::binary>> =
      :crypto.hash(:sha256, :erlang.term_to_binary({host, session, seq}))

    <<a::48, 8::4, b::12, 2::2, c::62>>
    |> Base.encode16(case: :lower)
    |> then(fn <<a::binary-size(8), b::binary-size(4), c::binary-size(4), d::binary-size(4),
                 e::binary>> ->
      Enum.join([a, b, c, d, e], "-")
    end)
  end
end
