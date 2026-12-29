defmodule Backplane.Memory.Embedding.CircuitBreakerTest do
  use ExUnit.Case, async: false

  alias Backplane.Memory.Embedding.CircuitBreaker

  setup do
    CircuitBreaker.reset()
    :ok
  end

  test "starts closed" do
    assert CircuitBreaker.state() == :closed
    assert CircuitBreaker.allow_request?() == true
  end

  test "opens after 5 consecutive failures" do
    for _ <- 1..5, do: CircuitBreaker.record_failure()
    assert CircuitBreaker.state() == :open
    assert CircuitBreaker.allow_request?() == false
  end

  test "reset returns to closed" do
    for _ <- 1..5, do: CircuitBreaker.record_failure()
    CircuitBreaker.reset()
    assert CircuitBreaker.state() == :closed
    assert CircuitBreaker.allow_request?() == true
  end

  test "4 failures stays closed" do
    for _ <- 1..4, do: CircuitBreaker.record_failure()
    assert CircuitBreaker.state() == :closed
  end

  test "concurrent failures survive all submitting processes exiting" do
    1..5
    |> Task.async_stream(fn _ -> CircuitBreaker.record_failure(nil) end)
    |> Enum.each(fn result -> assert {:ok, :ok} = result end)

    assert CircuitBreaker.state(nil) == :open
  end

  test "a success clears the consecutive failure count" do
    for _ <- 1..4, do: CircuitBreaker.record_failure()
    CircuitBreaker.record_success()
    for _ <- 1..4, do: CircuitBreaker.record_failure()
    assert CircuitBreaker.state() == :closed
  end

  test "half-open recovery is exclusive and closes after two successful calls" do
    half_open()
    assert CircuitBreaker.allow_request?()
    refute Task.async(fn -> CircuitBreaker.allow_request?(nil) end) |> Task.await()
    CircuitBreaker.record_success()
    assert CircuitBreaker.state() == :half_open
    assert CircuitBreaker.allow_request?()
    CircuitBreaker.record_success()
    assert CircuitBreaker.state() == :closed
  end

  test "a dead probe owner releases its slot, then a failed probe restarts the cooldown" do
    half_open()
    probe = Task.async(fn -> CircuitBreaker.allow_request?(nil) end)
    ref = Process.monitor(probe.pid)
    assert Task.await(probe)
    assert_receive {:DOWN, ^ref, :process, _, _}
    assert CircuitBreaker.allow_request?()
    CircuitBreaker.record_failure()
    assert CircuitBreaker.state() == :open
    refute CircuitBreaker.allow_request?()
  end

  test "a replacement model or override is isolated from late results" do
    first = %{key: "first", override: nil}
    second = %{key: "second", override: nil}
    assert CircuitBreaker.allow_request?(first)
    for _ <- 1..5, do: CircuitBreaker.record_failure(first)
    assert CircuitBreaker.state(first) == :open

    assert CircuitBreaker.allow_request?(second)
    for _ <- 1..4, do: CircuitBreaker.record_failure(second)
    CircuitBreaker.record_failure(first)
    assert CircuitBreaker.state(second) == :closed
    CircuitBreaker.record_failure(second)
    assert CircuitBreaker.state(second) == :open
    assert CircuitBreaker.allow_request?(%{second | override: 256})
  end

  defp half_open do
    for _ <- 1..5, do: CircuitBreaker.record_failure()
    :sys.replace_state(CircuitBreaker, &%{&1 | opened_at: &1.opened_at - 30_000})
    assert CircuitBreaker.state() == :half_open
  end
end
