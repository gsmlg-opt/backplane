defmodule Backplane.HostProtocol.DTO do
  @moduledoc """
  Explicit projection for known outbound DTO values before wire validation.

  At this boundary atom keys and enum values become strings, dates use ISO 8601,
  and Decimal uses its normal decimal string. Unknown structs and key collisions
  fail. Raw binary values pass through byte for byte.
  """

  @spec project(term()) :: {:ok, term()} | {:error, atom()}
  def project(value) do
    project(value, 0)
  rescue
    _error -> {:error, :invalid_dto}
  end

  defp project(_value, depth) when depth > 64, do: {:error, :max_depth}
  defp project(%DateTime{} = value, _depth), do: {:ok, DateTime.to_iso8601(value)}
  defp project(%NaiveDateTime{} = value, _depth), do: {:ok, NaiveDateTime.to_iso8601(value)}
  defp project(%Date{} = value, _depth), do: {:ok, Date.to_iso8601(value)}
  defp project(%Time{} = value, _depth), do: {:ok, Time.to_iso8601(value)}

  defp project(%{__struct__: Decimal} = value, _depth) do
    {:ok, apply(Decimal, :to_string, [value, :normal])}
  rescue
    _error -> {:error, :invalid_dto}
  end

  defp project(%{__struct__: _module}, _depth), do: {:error, :unsupported_struct}

  defp project(value, depth) when is_map(value) do
    Enum.reduce_while(value, {:ok, %{}}, fn {key, entry}, {:ok, projected} ->
      with {:ok, key} <- key(key),
           false <- Map.has_key?(projected, key),
           {:ok, entry} <- project(entry, depth + 1) do
        {:cont, {:ok, Map.put(projected, key, entry)}}
      else
        true -> {:halt, {:error, :duplicate_key}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp project(value, depth) when is_list(value), do: project_list(value, depth, [])

  defp project(value, _depth)
       when is_binary(value) or is_integer(value) or is_float(value) or is_boolean(value) or
              is_nil(value),
       do: {:ok, value}

  defp project(value, _depth) when is_atom(value), do: {:ok, Atom.to_string(value)}
  defp project(_value, _depth), do: {:error, :invalid_dto}

  defp project_list([], _depth, entries), do: {:ok, Enum.reverse(entries)}

  defp project_list([head | tail], depth, entries) do
    with {:ok, entry} <- project(head, depth + 1),
         do: project_list(tail, depth, [entry | entries])
  end

  defp project_list(_improper, _depth, _entries), do: {:error, :invalid_dto}

  defp key(value) when is_binary(value), do: {:ok, value}
  defp key(value) when is_atom(value), do: {:ok, Atom.to_string(value)}
  defp key(_value), do: {:error, :invalid_dto_key}
end
