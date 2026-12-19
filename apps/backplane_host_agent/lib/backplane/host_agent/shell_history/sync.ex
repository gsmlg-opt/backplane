defmodule Backplane.HostAgent.ShellHistory.Sync do
  @moduledoc """
  A bounded history synchronization pass over an injected channel call function.

  The transport receives only `shell_history_*` messages. A pass obtains an
  authorization lease, catches up on deletions before sending its local outbox,
  and commits each pulled page before requesting the next cursor. Missing
  capability leaves local history usable without falling back to Memory.
  """

  alias Backplane.HostAgent.ShellHistory.Local

  @doc "Runs one bounded pass with `call.(message, payload)`."
  def run(store, call, opts \\ []) when is_function(call, 2) do
    with {:ok, state} <- Local.status(store, opts) do
      case call(call, "shell_history_hello", %{"account" => state["account"]}) do
        {:ok, grant} -> sync(store, call, grant, opts)
        {:error, reason} -> failed(store, reason, state, opts)
      end
    end
  end

  defp sync(store, call, grant, opts) do
    with {:ok, context} <- Local.authorize(store, grant, opts),
         {:ok, context, pulled, caught_up?, pages_left} <-
           pull(store, call, context, budget(opts, :max_pages), 0, opts) do
      if caught_up? do
        with {:ok, pushed} <- push(store, call, context, budget(opts, :max_batches), 0, opts) do
          if pushed == 0 do
            result(store, context, 0, pulled, false, opts)
          else
            with {:ok, context, pulled, caught_up?, _pages_left} <-
                   pull(store, call, context, pages_left, pulled, opts) do
              result(store, context, pushed, pulled, not caught_up?, opts)
            end
          end
        end
      else
        result(store, context, 0, pulled, true, opts)
      end
    end
  end

  defp pull(_store, _call, %{"pull" => false} = context, remaining, count, _opts),
    do: {:ok, context, count, true, remaining}

  defp pull(_store, _call, context, 0, count, _opts),
    do: {:ok, context, count, false, 0}

  defp pull(store, call, context, remaining, count, opts) do
    payload = request(context) |> Map.merge(%{"cursor" => context["cursor"], "limit" => 50})

    case call(call, "shell_history_pull", payload) do
      {:ok, page} ->
        with {:ok, next} <- Local.apply_page(store, page, context, opts) do
          count = count + length(page["events"])

          if page["more"],
            do: pull(store, call, next, remaining - 1, count, opts),
            else: {:ok, next, count, true, remaining - 1}
        end

      {:error, reason} ->
        failed(store, reason, context, opts)
    end
  end

  defp push(_store, _call, %{"push" => false}, _remaining, count, _opts), do: {:ok, count}
  defp push(_store, _call, _context, 0, count, _opts), do: {:ok, count}

  defp push(store, call, context, remaining, count, opts) do
    with {:ok, events} <- Local.pending(store, context, 50, opts) do
      if events == [] do
        {:ok, count}
      else
        payload = Map.put(request(context), "events", events)

        case call(call, "shell_history_push", payload) do
          {:ok, %{"results" => results}} ->
            with {:ok, acknowledged} <- Local.acknowledge(store, results, events, context, opts) do
              if acknowledged == 0,
                do: {:ok, count},
                else: push(store, call, context, remaining - 1, count + acknowledged, opts)
            end

          {:ok, _} ->
            {:error, :invalid_ack}

          {:error, reason} ->
            failed(store, reason, context, opts)
        end
      end
    end
  end

  defp result(store, context, pushed, pulled, more, opts) do
    with {:ok, state} <- Local.status(store, opts) do
      {:ok,
       %{
         "pushed" => pushed,
         "pulled" => pulled,
         "cursor" => context["cursor"],
         "pending" => state["pending"],
         "more" => more or state["pending"] > 0
       }}
    end
  end

  defp failed(store, reason, context, opts) when reason in [:forbidden, :unsupported] do
    case Local.revoke(store, Keyword.put(opts, :generation, context["generation"])) do
      :ok -> {:error, reason}
      {:error, _} = error -> error
    end
  end

  defp failed(store, reason, _context, opts) do
    case Local.expire(store, opts) do
      :ok -> {:error, reason}
      {:error, _} = error -> error
    end
  end

  defp request(context), do: Map.take(context, ~w(account generation group_id))

  defp call(fun, message, payload) do
    case fun.(message, payload) do
      {:ok, response} when is_map(response) -> {:ok, response}
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :invalid_response}
    end
  rescue
    _ -> {:error, :transport_error}
  catch
    _, _ -> {:error, :transport_error}
  end

  defp budget(opts, key) do
    case Keyword.get(opts, key, 10) do
      value when is_integer(value) and value > 0 -> min(value, 100)
      _ -> 10
    end
  end
end
