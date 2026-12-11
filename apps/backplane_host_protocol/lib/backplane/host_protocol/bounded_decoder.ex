defmodule Backplane.HostProtocol.BoundedDecoder do
  @moduledoc false

  alias Backplane.HostProtocol.Limits

  @doc false
  def run(decode) when is_function(decode, 0) do
    owner = self()
    reply_ref = make_ref()

    {worker, monitor} =
      :erlang.spawn_opt(
        fn ->
          {:ok, timer} = :timer.kill_after(Limits.decode_timeout_ms())
          result = decode.()
          :timer.cancel(timer)
          send(owner, {reply_ref, result})
        end,
        [
          :monitor,
          {:max_heap_size, %{size: Limits.decode_heap_words(), kill: true, error_logger: false}}
        ]
      )

    receive do
      {^reply_ref, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^worker, _reason} ->
        {:error, :decode_resource_limit}
    after
      Limits.decode_timeout_ms() ->
        Process.exit(worker, :kill)
        drain_worker(worker, monitor, reply_ref)
        {:error, :decode_timeout}
    end
  end

  defp drain_worker(worker, monitor, reply_ref) do
    receive do
      {:DOWN, ^monitor, :process, ^worker, _reason} -> :ok
    end

    receive do
      {^reply_ref, _result} -> :ok
    after
      0 -> :ok
    end
  end
end
