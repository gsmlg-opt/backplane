defmodule Backplane.Memory.ShellHistory.Distillation.SourceCheck do
  @moduledoc false
  import Ecto.Query

  # Only called under the group lock. Never return the restricted payload to
  # the proposal worker, the operator review API or a Memory event stream.
  def verify(access, refs) do
    case sources(access, refs) do
      {:ok, _} -> :ok
      _ -> {:error, :invalid_evidence}
    end
  end

  def public_text(access, refs, texts) when is_list(texts) do
    with {:ok, commands} <- sources(access, refs),
         true <- Enum.all?(texts, &is_binary/1) do
      public = Enum.map(texts, &normalize/1)

      if Enum.any?(commands, &quoted?(normalize(&1), public)),
        do: {:error, :unsafe_public_text},
        else: :ok
    else
      _ -> {:error, :unsafe_public_text}
    end
  end

  defp sources(d, refs) when is_list(refs) and length(refs) in 1..1000 do
    repo = Application.fetch_env!(:backplane_memory, :repo)
    ids = Enum.map(refs, & &1.event_id)
    now = System.system_time(:second)

    valid =
      from(e in "shell_history_entries",
        join: h in "shell_history_devices",
        on: h.host_id == e.host_id and h.group_id == e.group_id,
        where:
          e.group_id == ^d.group_id and e.event_id in ^ids and
            h.expires_at > ^now and fragment("'distill' = ANY(?)", h.permissions) and
            e.expires_at > ^now and e.revision == 2 and
            fragment("?->>'source' = 'live' AND ?->>'exit_code' IS NOT NULL", e.body, e.body),
        select: {e.host_id, e.event_id, e.revision, fragment("?->>'command'", e.body)}
      )

    lookup =
      repo.all(valid, log: false)
      |> Map.new(fn {host, id, rev, command} -> {{host, id, rev}, command} end)

    commands = Enum.map(refs, &Map.get(lookup, {&1.host_id, &1.event_id, &1.revision}))
    if Enum.all?(commands, &is_binary/1), do: {:ok, commands}, else: :error
  end

  defp sources(_, _), do: :error

  defp normalize(s),
    do: s |> String.normalize(:nfkc) |> String.downcase() |> String.split() |> Enum.join(" ")

  defp quoted?(command, texts) do
    # Reject complete commands, and quoted argument runs even if the executable
    # was removed from a long command.
    parts =
      command
      |> String.split()
      |> Enum.chunk_every(3, 1, :discard)
      |> Enum.map(&Enum.join(&1, " "))

    needles = [command | Enum.filter(parts, &(byte_size(&1) >= 16))]
    Enum.any?(texts, &String.contains?(&1, needles))
  end
end
