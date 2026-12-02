defmodule Backplane.DiagnosticsClient.ReporterTest do
  use ExUnit.Case, async: false

  alias Backplane.DiagnosticsClient.{Context, Receipt, Reporter}

  @name Backplane.DiagnosticsClient.TestReporter

  test "admission is bounded while transport blocks, and matching local receipts release capacity" do
    parent = self()

    reporter =
      start_supervised!(
        {Reporter,
         [
           name: @name,
           source_id: "source",
           application: "app",
           interval_ms: 60_000,
           max_events: 2,
           send_batch: fn batch ->
             send(parent, {:batch, self(), batch})
             receive do: ({:reply, response} -> response)
           end
         ]}
      )

    attrs = %{
      "event_type" => "exception",
      "evidence" => %{"exception" => %{"message" => "Bearer synthetic-fixture"}}
    }

    assert :enqueued =
             Context.with_context(%{"subject" => %{"run_id" => "run-a"}}, fn ->
               Reporter.report(attrs, @name)
             end)

    assert :enqueued = Reporter.report(attrs, @name)
    assert {:error, :queue_full} = Reporter.report(attrs, @name)
    assert %{pending: 2, dropped: 1} = Reporter.health(@name)
    send(reporter, :flush)

    assert_receive {:batch, sender, %{"batch_id" => batch, "events" => [first, second]}}, 1_000
    assert get_in(first, ["event", "subject", "run_id"]) == "run-a"
    refute Map.has_key?(second["event"], "subject")
    assert get_in(first, ["event", "evidence", "exception", "message"]) == "[REDACTED]"

    response =
      Receipt.response(:local, batch, [
        Receipt.result(first, "stored"),
        Receipt.result(first, "identity_conflict"),
        Receipt.result(second, "stored")
      ])

    send(sender, {:reply, {:ok, response}})

    assert %{pending: 1, transport: :invalid_receipt, last_confirmed_at_ms: time} =
             wait_for_pending(1)

    assert is_integer(time)
  end

  test "keeps immutable event bytes across Host failure and retry" do
    parent = self()

    start_supervised!(
      {Reporter,
       [
         name: @name,
         source_id: "source",
         application: "app",
         interval_ms: 10,
         send_batch: fn batch ->
           send(parent, {:batch, self(), batch})
           receive do: ({:reply, response} -> response)
         end
       ]}
    )

    assert :enqueued = Reporter.report(%{"event_type" => "handled_error"}, @name)
    assert_receive {:batch, sender, %{"batch_id" => original_batch, "events" => [original]}}, 500
    send(sender, {:reply, {:error, :host_unavailable}})
    assert_receive {:batch, retry, %{"batch_id" => retry_batch, "events" => [^original]}}, 2_500
    refute original_batch == retry_batch

    send(
      retry,
      {:reply,
       {:ok, Receipt.response(:local, retry_batch, [Receipt.result(original, "duplicate")])}}
    )

    assert %{pending: 0, pending_bytes: 0, transport: :available} = wait_for_pending(0)
  end

  test "rotation closes only after old admissions finish and exact local receipts release the queue" do
    parent = self()

    reporter =
      start_supervised!(
        {Reporter,
         name: @name,
         source_id: "source",
         application: "app",
         interval_ms: 60_000,
         send_batch: fn batch ->
           send(parent, {:epoch_batch, self(), batch})
           receive do: ({:reply, response} -> response)
         end,
         close_epoch: fn epoch ->
           send(parent, {:epoch_close, self(), epoch})
           receive do: ({:reply, response} -> response)
         end}
      )

    assert :enqueued = Reporter.report(%{"event_type" => "run_started"}, @name)
    assert :ok = Reporter.rotate(@name)
    assert :enqueued = Reporter.report(%{"event_type" => "run_started"}, @name)
    send(reporter, :flush)
    assert_receive {:epoch_batch, sender, %{"batch_id" => batch_id, "events" => [first, second]}}
    old = first["event"]["producer_epoch"]
    refute old == second["event"]["producer_epoch"]
    refute_receive {:epoch_close, _, _}

    send(
      sender,
      {:reply,
       {:ok,
        Receipt.response(
          :local,
          batch_id,
          Enum.map([first, second], &Receipt.result(&1, "stored"))
        )}}
    )

    assert %{pending: 0, pending_epoch_closures: 1} = wait_for_pending(0)
    send(reporter, :flush)
    assert_receive {:epoch_close, closer, ^old}

    send(
      closer,
      {:reply, {:ok, %{"status" => "closed", "source_id" => "source", "producer_epoch" => old}}}
    )

    assert eventually(fn -> Reporter.health(@name).pending_epoch_closures == 0 end)
  end

  for disposition <- ~w(expired dead_letter)a do
    @disposition disposition
    test "closes an epoch after a lost local ACK is followed by #{@disposition}" do
      parent = self()

      reporter =
        start_supervised!(
          {Reporter,
           name: @name,
           source_id: "source",
           application: "app",
           interval_ms: 10,
           send_batch: fn batch ->
             send(parent, {:terminal_batch, self(), batch})
             receive do: ({:reply, response} -> response)
           end,
           close_epoch: fn epoch ->
             send(parent, {:terminal_epoch_closed, epoch})
             {:ok, %{"status" => "closed", "source_id" => "source", "producer_epoch" => epoch}}
           end}
        )

      assert :enqueued = Reporter.report(%{"event_type" => "exception"}, @name)
      assert_receive {:terminal_batch, sender, %{"events" => [original]}}, 1_000
      epoch = original["event"]["producer_epoch"]
      assert :ok = Reporter.rotate(@name)
      send(sender, {:reply, {:error, :host_unavailable}})
      refute_receive {:terminal_epoch_closed, _}, 30

      assert_receive {:terminal_batch, retry, %{"batch_id" => batch_id, "events" => [^original]}},
                     2_500

      send(
        retry,
        {:reply,
         {:ok,
          Receipt.response(:local, batch_id, [
            Receipt.result(original, "permanent_rejection", @disposition)
          ])}}
      )

      assert %{pending: 0, rejected: 1, last_confirmed_at_ms: nil} = wait_for_pending(0)
      send(reporter, :flush)
      assert_receive {:terminal_epoch_closed, ^epoch}, 1_000
      assert eventually(fn -> Reporter.health(@name).pending_epoch_closures == 0 end)
    end
  end

  test "invalid submissions retain their epoch until a stored event fulfills closure" do
    parent = self()

    start_supervised!(
      {Reporter,
       name: @name,
       source_id: "source",
       application: "app",
       interval_ms: 10,
       send_batch: fn %{"batch_id" => id, "events" => [entry]} ->
         send(parent, {:after_invalid, entry["event"]})

         receipt =
           if entry["event"]["event_type"] == "exception",
             do: Receipt.result(entry, "permanent_rejection", :invalid_event),
             else: Receipt.result(entry, "stored")

         {:ok, Receipt.response(:local, id, [receipt])}
       end,
       close_epoch: fn epoch ->
         send(parent, {:after_invalid_epoch_closed, epoch})
         {:ok, %{"status" => "closed", "source_id" => "source", "producer_epoch" => epoch}}
       end}
    )

    assert :enqueued = Reporter.report(%{"event_type" => "exception"}, @name)
    assert_receive {:after_invalid, rejected}, 1_000
    epoch = rejected["producer_epoch"]
    assert %{pending: 0, rejected: 1, last_confirmed_at_ms: nil} = wait_for_pending(0)
    assert :ok = Reporter.rotate(@name)
    refute_receive {:after_invalid_epoch_closed, _}, 50
    assert Reporter.health(@name).pending_epoch_closures == 0

    assert :enqueued = Reporter.report(%{"event_type" => "run_started"}, @name)
    assert_receive {:after_invalid, stored}, 1_000
    assert stored["producer_epoch"] == epoch
    assert stored["source_sequence"] == rejected["source_sequence"] + 1
    assert %{pending: 0, last_confirmed_at_ms: confirmed} = wait_for_pending(0)
    assert is_integer(confirmed)
    assert :ok = Reporter.rotate(@name)
    assert_receive {:after_invalid_epoch_closed, ^epoch}, 1_000
    assert eventually(fn -> Reporter.health(@name).pending_epoch_closures == 0 end)
  end

  test "idle automatic and manual rotation preserve the first producer epoch" do
    parent = self()

    start_supervised!(
      {Reporter,
       name: @name,
       source_id: "source",
       application: "app",
       interval_ms: 5,
       epoch_age_ms: 1,
       send_batch: fn %{"batch_id" => id, "events" => [entry]} ->
         send(parent, {:first_after_idle, entry["event"]})
         {:ok, Receipt.response(:local, id, [Receipt.result(entry, "stored")])}
       end,
       close_epoch: fn epoch ->
         {:ok, %{"status" => "closed", "source_id" => "source", "producer_epoch" => epoch}}
       end}
    )

    refute_receive {:first_after_idle, _}, 30
    for _ <- 1..3, do: assert(:ok = Reporter.rotate(@name))
    assert :enqueued = Reporter.report(%{"event_type" => "run_started"}, @name)
    assert_receive {:first_after_idle, event}, 1_000
    assert {_family, 1} = Backplane.DiagnosticsClient.ProducerEpoch.parse(event["producer_epoch"])
  end

  test "normal traffic rotates its epoch at the configured event budget" do
    parent = self()

    start_supervised!(
      {Reporter,
       name: @name,
       source_id: "source",
       application: "app",
       interval_ms: 10,
       epoch_max_events: 1,
       send_batch: fn %{"batch_id" => id, "events" => entries} ->
         Enum.each(entries, &send(parent, {:observed, &1["event"]}))
         {:ok, Receipt.response(:local, id, Enum.map(entries, &Receipt.result(&1, "stored")))}
       end,
       close_epoch: fn epoch ->
         send(parent, {:closed, epoch})
         {:ok, %{"status" => "closed", "source_id" => "source", "producer_epoch" => epoch}}
       end}
    )

    assert :enqueued = Reporter.report(%{"event_type" => "run_started"}, @name)
    assert_receive {:observed, first}, 1_000
    assert :enqueued = Reporter.report(%{"event_type" => "run_started"}, @name)
    assert_receive {:observed, second}, 1_000
    refute first["producer_epoch"] == second["producer_epoch"]
    old = first["producer_epoch"]
    assert_receive {:closed, ^old}, 1_000
    assert %{pending: 0} = wait_for_pending(0)
  end

  defp eventually(check, attempts \\ 100)
  defp eventually(check, 0), do: check.()

  defp eventually(check, attempts) do
    if check.(),
      do: true,
      else:
        (
          Process.sleep(5)
          eventually(check, attempts - 1)
        )
  end

  defp wait_for_pending(count, attempts \\ 100)

  defp wait_for_pending(count, attempts) do
    case Reporter.health(@name) do
      %{pending: ^count} = health ->
        health

      health when attempts == 0 ->
        health

      _ ->
        Process.sleep(5)
        wait_for_pending(count, attempts - 1)
    end
  end
end
