defmodule Backplane.ShellHistoryPolicy do
  @moduledoc """
  Shared, fail-closed input policy for explicitly opted-in interactive history.
  The host applies this before any durable write. The gateway validates again.
  """

  @id ~r/\A[A-Za-z0-9_.-]{1,96}\z/
  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
  @sensitive ~r"""
  password|passwd|secret|bearer|authorization|credential|cookie|private[_\x20-]?key|api[_\x20-]?key|token|access[_\x20-]?key
  |\.env\b|\.netrc|\.ssh\b|\.gnupg|\.aws\b|\.kube\b|id_rsa|id_ed25519|://[^\s/]*@|[?&][\w.-]+=
  |[A-Za-z0-9+/=]{32,}|(?:sk-|gh[pousr]_|AKIA)[\w-]{12,}
  |(?:^|\s)(?:--?(?:p|u|data|header|proxy-user|config|auth)\b|-p\S+)
  |(?:^|[\s;&|])(?:export|env|printenv|set|auth|login|sshpass|gpg|pass|sudo|security|vault|op|history|backplane-history|base64|eval)(?:\s|$)
  |\b\w+=|<<|[\x00-\x09\x0b-\x1f\x7f]|\p{Cf}
  """iux
  @fields ~w(shell session_id seq source command cwd repo occurred_at duration_ms exit_code)

  def identifier?(s), do: is_binary(s) and String.valid?(s) and Regex.match?(@id, s)
  def uuid?(s), do: is_binary(s) and String.valid?(s) and Regex.match?(@uuid, s)

  def safe?(s) do
    is_binary(s) and byte_size(s) in 1..4096 and String.valid?(s) and
      String.trim_leading(s) == s and not Regex.match?(@sensitive, s)
  end

  def validate(%{"event_id" => id, "revision" => rev} = input) do
    cond do
      not uuid?(id) or not (is_integer(rev) and rev in 1..9_007_199_254_740_991) ->
        {:error, :invalid}

      input["deleted"] == true ->
        {:ok, nil}

      input["deleted"] not in [nil, false] or input["private"] not in [nil, false] ->
        {:error, :private}

      not safe?(input["command"]) or not optional_path?(input["cwd"]) or
          not optional_path?(input["repo"]) ->
        {:error, :filtered}

      not valid_execution?(input, rev) ->
        {:error, :invalid}

      true ->
        {:ok, Map.take(input, @fields)}
    end
  end

  def validate(_), do: {:error, :invalid}

  defp optional_path?(nil), do: true
  defp optional_path?(s), do: safe?(s) and byte_size(s) <= 512 and not String.contains?(s, "\n")

  defp valid_execution?(e, rev) do
    e["shell"] in ~w(bash zsh fish) and identifier?(e["session_id"]) and
      is_integer(e["seq"]) and e["seq"] in 1..9_007_199_254_740_991 and
      optional_int?(e["duration_ms"], 0..9_007_199_254_740_991) and
      optional_int?(e["exit_code"], 0..255) and
      optional_int?(e["occurred_at"], 0..253_402_300_799) and
      valid_source?(e, rev)
  end

  defp valid_source?(%{"source" => "import"} = e, rev),
    do: rev == 1 and is_nil(e["exit_code"])

  defp valid_source?(%{"source" => "live", "occurred_at" => t} = e, rev) when is_integer(t) do
    (rev == 1 and is_nil(e["exit_code"]) and is_nil(e["duration_ms"])) or
      (rev == 2 and is_integer(e["exit_code"]))
  end

  defp valid_source?(_, _), do: false
  defp optional_int?(nil, _), do: true
  defp optional_int?(n, range), do: is_integer(n) and n in range
end
