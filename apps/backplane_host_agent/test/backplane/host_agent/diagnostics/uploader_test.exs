defmodule Backplane.HostAgent.Diagnostics.UploaderTest do
  use ExUnit.Case, async: true

  alias Backplane.DiagnosticsClient.{Envelope, ProducerEpoch, Receipt}
  alias Backplane.HostAgent.Diagnostics.{Operations, Spool, Uploader}

  @moduletag :tmp_dir
  @source %{id: "test-source", application: "test"}

  def push(_channel, "diagnostics_sync", batch, _timeout), do: Process.get(__MODULE__).(batch)

  def push(channel, "diagnostics_seal_epoch", payload, _timeout) do
    send(channel, {:seal_request, payload})
    Process.get({__MODULE__, :seal}).(payload)
  end

  defmodule LegacyGateway do
    def push(_channel, "diagnostics_capabilities", %{}, _timeout) do
      {:error, %{"code" => "unsupported_protocol", "retryable" => false}}
    end
  end

  test "commits only unique matching remote successes from a complete response", %{tmp_dir: dir} do
    {:ok, spool} = Spool.start_link(path: Path.join(dir, "events.db"))
    entries = Enum.map(1..2, &entry/1)

    assert %{"receipts" => [%{"status" => "stored"}, %{"status" => "stored"}]} =
             Spool.ingest(spool, @source, "batch", entries)

    Process.put(__MODULE__, fn %{"batch_id" => batch, "events" => [first, second]} ->
      {:ok,
       Receipt.response(:remote, batch, [
         Receipt.result(first, "stored"),
         Receipt.result(second, "stored"),
         Receipt.result(first, "identity_conflict")
       ])}
    end)

    assert {:ok, :invalid_receipt} =
             Uploader.drain_once(spool, __MODULE__, self(), {100, 524_288})

    assert {:ok, [%{"state" => "confirmed", "bytes" => 0}, %{"state" => "pending", "count" => 1}]} =
             Spool.health(spool)
  end

  test "retains offered events when authorization fails after negotiation", %{tmp_dir: dir} do
    {:ok, spool} = Spool.start_link(path: Path.join(dir, "events.db"))

    assert %{"receipts" => [%{"status" => "stored"}]} =
             Spool.ingest(spool, @source, "batch", [entry(1)])

    Process.put(__MODULE__, fn _batch -> {:error, %{"code" => "unauthorized"}} end)

    assert {:error, :unauthorized} =
             Uploader.drain_once(spool, __MODULE__, self(), {100, 524_288})

    assert {:ok, [%{"state" => "pending", "count" => 1, "bytes" => bytes}]} = Spool.health(spool)
    assert bytes > 0
  end

  test "preserves queued events when a legacy gateway has no diagnostics capability", %{
    tmp_dir: dir
  } do
    {:ok, spool} = Spool.start_link(path: Path.join(dir, "events.db"))
    channel = self()

    assert %{"receipts" => [%{"status" => "stored"}]} =
             Spool.ingest(spool, @source, "batch", [entry(1)])

    uploader =
      start_supervised!(
        {Uploader,
         spool: spool,
         interval_ms: 60_000,
         channel_module: LegacyGateway,
         channel_provider: fn -> channel end}
      )

    send(uploader, :drain)
    assert Uploader.status(uploader) == :unsupported_capability
    assert {:ok, [%{"state" => "pending", "count" => 1}]} = Spool.health(spool)
  end

  test "dead-letters a rejected event and confirms the other member of the same batch", %{
    tmp_dir: dir
  } do
    {:ok, spool} = Spool.start_link(path: Path.join(dir, "events.db"))

    assert %{"receipts" => [%{"status" => "stored"}, %{"status" => "stored"}]} =
             Spool.ingest(spool, @source, "batch", [entry(1), entry(2)])

    Process.put(__MODULE__, fn %{"batch_id" => batch, "events" => [one, two]} ->
      {:ok,
       Receipt.response(:remote, batch, [
         Receipt.result(one, "permanent_rejection", :unauthorized_source),
         Receipt.result(two, "stored")
       ])}
    end)

    assert {:ok, :connected} = Uploader.drain_once(spool, __MODULE__, self(), {100, 524_288})

    assert {:ok, [%{"event_id" => "event-1", "reason" => "unauthorized_source"}]} =
             Spool.dead_letters(spool, @source.id)

    assert {:ok, :ok} = Spool.requeue(spool, @source.id, "event-1")

    assert {:ok, [%{"event_id" => "event-1", "forward_digest" => digest}]} =
             Spool.ready(spool, 10)

    assert digest == entry(1)["digest"]
  end

  test "operator sealing targets one epoch beyond the queue limit and retains its reply contract on retry",
       %{tmp_dir: dir} do
    spool =
      start_supervised!(
        {Spool,
         name: __MODULE__.OperatorSpool, path: Path.join(dir, "events.db"), clock: fn -> 100 end}
      )

    for n <- 1..12 do
      source = %{@source | id: "blocker-#{n}"}
      settled_epoch(spool, source, "boot")
    end

    target = %{@source | id: "z-target"}
    epoch = ProducerEpoch.first()
    settled_epoch(spool, target, epoch)
    assert {:ok, closing} = Spool.closing_epochs(spool)
    assert length(closing) == 10
    refute Enum.any?(closing, &(&1["source_id"] == target.id))

    reply = %{
      "status" => "sealed",
      "source_id" => target.id,
      "producer_epoch" => epoch,
      "detail" => "already_or_newly_sealed"
    }

    Process.put({__MODULE__, :seal}, fn payload ->
      if payload == %{"source_id" => target.id, "producer_epoch" => epoch},
        do: {:ok, reply},
        else: {:error, %{"code" => "unauthorized"}}
    end)

    for _ <- 1..2 do
      assert {:ok, ^reply} =
               Uploader.seal_epoch(__MODULE__.OperatorSpool, __MODULE__, self(), target.id, epoch)

      assert_receive {:seal_request, %{"source_id" => "z-target", "producer_epoch" => ^epoch}}
      refute_receive {:seal_request, _}, 20
    end

    assert {:ok, :ok} = Spool.maintain(spool)

    assert {:ok, %{"compact_ranges" => 1, "retained_credentials" => 0}} =
             Spool.storage_health(spool, target.id)

    assert {:ok, ^reply} =
             Uploader.seal_epoch(__MODULE__.OperatorSpool, __MODULE__, self(), target.id, epoch)

    assert_receive {:seal_request, %{"source_id" => "z-target", "producer_epoch" => ^epoch}}
    refute_receive {:seal_request, _}, 20
    assert {:ok, remaining} = Spool.closing_epochs(spool)
    assert length(remaining) == 10
    assert {:error, :invalid_epoch} = Operations.seal_epoch("", epoch)
  end

  test "targeted sealing preserves pending responsibility and requires a source and epoch bound remote reply",
       %{tmp_dir: dir} do
    spool =
      start_supervised!(
        {Spool, name: __MODULE__.PendingOperatorSpool, path: Path.join(dir, "events.db")}
      )

    item = entry(1)

    assert %{"receipts" => [%{"status" => "stored"}]} =
             Spool.ingest(spool, @source, "batch", [item])

    assert {:error, :delivery_pending} =
             Uploader.seal_epoch(spool, __MODULE__, self(), @source.id, "boot")

    refute_receive {:seal_request, _}, 20

    assert %{"receipts" => [%{"reason" => "epoch_closed"}]} =
             Spool.ingest(spool, @source, "late", [entry(2)])

    assert {:ok, [row]} = Spool.ready(spool, 100)

    assert {:ok, :ok} =
             Spool.settle(spool, @source.id, [
               {row["event_id"], row["forward_digest"], {:ack, "stored"}}
             ])

    assert {:error, :gateway_unavailable} =
             Uploader.seal_epoch(spool, __MODULE__, nil, @source.id, "boot")

    bound = %{"status" => "sealed", "source_id" => @source.id, "producer_epoch" => "boot"}

    for wrong <- [%{bound | "source_id" => "other"}, %{bound | "producer_epoch" => "other"}] do
      Process.put({__MODULE__, :seal}, fn _ -> {:ok, wrong} end)

      assert {:error, :unsupported_capability} =
               Uploader.seal_epoch(spool, __MODULE__, self(), @source.id, "boot")

      assert_receive {:seal_request, %{"source_id" => "test-source", "producer_epoch" => "boot"}}

      assert {:ok, %{"remote_confirmed_epochs" => 0, "retained_credentials" => 1}} =
               Spool.storage_health(spool)

      assert {:ok, :ok} = Spool.maintain(spool)
    end

    Process.put({__MODULE__, :seal}, fn _ -> {:ok, bound} end)
    assert {:ok, ^bound} = Uploader.seal_epoch(spool, __MODULE__, self(), @source.id, "boot")
    assert {:ok, %{"remote_confirmed_epochs" => 1}} = Spool.storage_health(spool)
  end

  test "pre-upgrade frozen bytes survive restart, ETF delivery and durable receipt validation", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "frozen.db")
    {:ok, previous} = Spool.start_link(path: path)

    assert %{"receipts" => [%{"status" => "stored"}]} =
             Spool.ingest(previous, @source, "batch", [entry(1)])

    assert {:ok, [frozen]} = Spool.ready(previous, 100)
    GenServer.stop(previous)
    {:ok, spool} = Spool.start_link(path: path)
    assert {:ok, [^frozen]} = Spool.ready(spool, 100)

    Process.put(__MODULE__, fn batch ->
      envelope = %{
        join_ref: "j",
        ref: "r",
        topic: "host:a",
        event: "diagnostics_sync",
        payload: batch
      }

      assert {:ok, bytes} = Backplane.HostProtocol.encode(envelope)
      assert {:ok, decoded} = Backplane.HostProtocol.decode(:binary, bytes)
      [sent] = decoded.payload["events"]
      assert sent["digest"] == frozen["forward_digest"]
      assert {:ok, _event, canonical, _digest} = Receipt.validate_entry(sent)
      assert canonical == frozen["body"]
      {:ok, Receipt.response(:remote, batch["batch_id"], [Receipt.result(sent, "stored")])}
    end)

    assert {:ok, :connected} =
             Uploader.drain_once(spool, __MODULE__, self(), {100, 524_288}, {"etf_v1", "host:a"})

    assert {:ok, [%{"state" => "confirmed", "bytes" => 0}]} = Spool.health(spool)
  end

  test "final encoding failures retain a recoverable frozen dead letter", %{tmp_dir: dir} do
    {:ok, spool} = Spool.start_link(path: Path.join(dir, "encode-error.db"))

    assert %{"receipts" => [%{"status" => "stored"}]} =
             Spool.ingest(spool, @source, "batch", [entry(1)])

    assert {:ok, [frozen]} = Spool.ready(spool, 100)
    Process.put(__MODULE__, fn _batch -> {:error, :message_too_large} end)

    assert {:ok, :connected} =
             Uploader.drain_once(spool, __MODULE__, self(), {100, 524_288}, {"etf_v1", "host:a"})

    assert {:ok, [%{"reason" => "wire_message_too_large"}]} =
             Spool.dead_letters(spool, @source.id)

    assert {:ok, :connected} = Uploader.drain_once(spool, __MODULE__, self(), {100, 524_288})
    assert {:ok, :ok} = Spool.requeue(spool, @source.id, "event-1")
    assert {:ok, [retried]} = Spool.ready(spool, 100)
    assert retried["body"] == frozen["body"]
    assert retried["forward_digest"] == frozen["forward_digest"]
  end

  defp settled_epoch(spool, source, epoch) do
    item = entry(1, source, epoch)

    assert %{"receipts" => [%{"status" => "stored"}]} =
             Spool.ingest(spool, source, "batch", [item])

    assert {:ok, [row]} = Spool.ready(spool, 100)

    assert {:ok, :ok} =
             Spool.settle(spool, source.id, [
               {row["event_id"], row["forward_digest"], {:ack, "stored"}}
             ])

    assert {:ok, :ok} = Spool.close_epoch(spool, source.id, epoch)
  end

  defp entry(seq, source \\ @source, epoch \\ "boot") do
    event = %{
      "schema_version" => 1,
      "event_type" => "exception",
      "event_id" => "event-#{seq}",
      "source_id" => source.id,
      "application" => source.application,
      "producer_epoch" => epoch,
      "source_sequence" => seq,
      "occurred_at" => "2026-11-28T03:04:05Z",
      "quality" => %{"redaction_policy_version" => 1}
    }

    {:ok, _, digest} = Envelope.seal(event)
    Receipt.entry(event, digest)
  end
end
