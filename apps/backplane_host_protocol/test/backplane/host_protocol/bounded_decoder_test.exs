defmodule Backplane.HostProtocol.BoundedDecoderTest do
  use ExUnit.Case, async: false

  alias Backplane.HostProtocol.{BoundedDecoder, Limits}

  test "heap allocation is bounded inside the parser process and the caller survives" do
    owner = self()

    assert {:error, :decode_resource_limit} =
             BoundedDecoder.run(fn ->
               send(owner, {:decoder, self()})
               Enum.reduce(1..2_000_000, [], fn value, entries -> [value | entries] end)
             end)

    assert_receive {:decoder, worker}
    refute Process.alive?(worker)
    assert {:ok, :available} = BoundedDecoder.run(fn -> {:ok, :available} end)
    refute_receive {:DOWN, _monitor, :process, _worker, _reason}
  end

  test "timeout kills and drains the parser and later work remains usable" do
    owner = self()
    started = System.monotonic_time(:millisecond)

    assert {:error, reason} =
             BoundedDecoder.run(fn ->
               send(owner, {:decoder, self()})

               receive do
                 :never_sent -> :ok
               end
             end)

    assert reason in [:decode_timeout, :decode_resource_limit]
    assert System.monotonic_time(:millisecond) - started < Limits.decode_timeout_ms() + 1000
    assert_receive {:decoder, worker}
    refute Process.alive?(worker)
    assert {:ok, :available} = BoundedDecoder.run(fn -> {:ok, :available} end)
  end

  test "independent timer terminates parser work after its connection owner dies" do
    test_process = self()

    owner =
      spawn(fn ->
        BoundedDecoder.run(fn ->
          send(test_process, {:decoder, self()})

          receive do
            :never_sent -> :ok
          end
        end)
      end)

    assert_receive {:decoder, worker}
    monitor = Process.monitor(worker)
    Process.exit(owner, :kill)

    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed},
                   Limits.decode_timeout_ms() + 1000
  end
end
