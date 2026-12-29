defmodule Backplane.HostAgent.Memory.CapturePolicy do
  @moduledoc """
  Negotiates numeric capture limits for the currently running host. Never
  changes capture enablement, paths, encryption or collector configuration.
  """

  @doc "Apply the reply to a successful config report. An older gateway restores local settings."
  def apply_reply(%{host_id: host_id} = config, reply) when is_binary(host_id) do
    case Application.get_env(:backplane_host_agent, :capture_runtime) do
      %{host_id: ^host_id, config: local} = runtime ->
        limits = negotiate(reply, local, Map.get(config, :capture_spool_overrides, []))

        if limits != Map.get(runtime, :limits, %{}) do
          Application.put_env(
            :backplane_host_agent,
            :capture_runtime,
            Map.put(runtime, :limits, limits)
          )
        end

      _ ->
        :ok
    end

    :ok
  end

  def apply_reply(_, _), do: :ok

  def limits(host_id) when is_binary(host_id) do
    case Application.get_env(:backplane_host_agent, :capture_runtime) do
      %{host_id: ^host_id, limits: limits} -> limits
      _ -> %{}
    end
  end

  def limits(_), do: %{}

  defp negotiate(
         %{
           "capture_policy" => %{
             "protocol" => "capture_policy.v1",
             "batch_size" => size,
             "batch_bytes" => bytes,
             "spool_max_bytes" => capacity,
             "spool_max_age_days" => days
           }
         },
         local,
         overrides
       )
       when size in 1..100 and bytes in 1..524_288 and capacity in 1..1_073_741_824 and
              days in 1..3_660 do
    %{
      batch_size: min(size, local.batch_size),
      batch_bytes: min(bytes, local.batch_bytes),
      spool_max_bytes: capacity,
      spool_max_age_days: days
    }
    |> Map.drop(overrides)
  end

  defp negotiate(_, _, _), do: %{}
end
