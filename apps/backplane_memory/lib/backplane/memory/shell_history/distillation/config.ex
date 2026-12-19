defmodule Backplane.Memory.ShellHistory.Distillation.Config do
  @moduledoc "Independent, opt-in policy for explicitly authorized History distillation."

  @prefix "shell_history.distillation."

  def enabled?, do: value(:enabled, false) == true

  def model do
    case value(:model, nil) do
      model when is_binary(model) and byte_size(model) in 1..256 ->
        if Regex.match?(~r/\s|[\x00-\x1f]/u, model), do: nil, else: model

      _ ->
        nil
    end
  end

  def max_summaries, do: bounded(:max_summaries, 20, 1, 50)
  def max_candidates, do: bounded(:max_candidates, 3, 1, 10)
  def max_calls, do: bounded(:max_calls, 2, 1, 5)
  def max_age_seconds, do: bounded(:max_age_seconds, 86_400, 60, 604_800)
  def timeout_ms, do: bounded(:timeout_ms, 60_000, 100, 120_000)
  def max_summary_bytes, do: 1_024
  def max_candidate_bytes, do: 4_096
  def max_response_bytes, do: 65_536

  def adapter do
    Application.get_env(
      :backplane_memory,
      :shell_history_distillation_model_adapter,
      Backplane.Memory.ShellHistory.Distillation.Model
    )
  end

  defp bounded(key, default, minimum, maximum) do
    case value(key, default) do
      n when is_integer(n) and n >= minimum and n <= maximum -> n
      _ -> default
    end
  end

  defp value(key, default) do
    overrides = Application.get_env(:backplane_memory, :shell_history_distillation, [])

    case Keyword.fetch(overrides, key) do
      {:ok, value} -> value
      :error -> Backplane.Settings.get(@prefix <> Atom.to_string(key)) || default
    end
  end
end
