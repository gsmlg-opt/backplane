defmodule Backplane.HostAgent.WireBatchTest do
  use ExUnit.Case, async: true

  alias Backplane.HostAgent.WireBatch
  alias Backplane.HostProtocol

  test "a JSON business batch fits after ETF selection shrinks the unsent prefix" do
    rows = List.duplicate(%{"values" => List.duplicate("abcd", 36_500)}, 2)
    payload = &%{"events" => &1}
    context = {"etf_v1", "host:fixture"}
    complete = payload.(rows)

    assert byte_size(Formata.JSON.encode!(complete)) < 512 * 1024
    assert {:error, :message_too_large} = WireBatch.check(context, "memory_events", complete)

    assert {:ok, [first], selected} =
             WireBatch.select(rows, "memory_events", payload, context, 512 * 1024)

    assert first == hd(rows)
    assert :ok = WireBatch.check(context, "memory_events", selected, 512 * 1024)

    assert :ok =
             WireBatch.check({"json_v2", "host:fixture"}, "memory_events", complete, 512 * 1024)
  end

  test "first unframeable item is returned unchanged with an explicit reason" do
    oversized = %{"values" => List.duplicate("abcd", 73_000)}

    assert {:blocked, ^oversized, :message_too_large} =
             WireBatch.select([oversized], "memory_events", &%{"events" => &1}, {"etf_v1", nil})

    assert WireBatch.encoding_error?(:message_too_large)
    refute WireBatch.encoding_error?(:disconnected)
  end

  test "reserved metadata is conservative and keys remain part of validation" do
    assert :ok = WireBatch.check({"etf_v1", nil}, "memory_events", %{"events" => []})

    assert {:error, :invalid_payload_key} =
             WireBatch.check({"etf_v1", "host:a"}, "memory_events", %{events: []})

    assert {:error, :business_limit} =
             WireBatch.check({"etf_v1", "host:a"}, "memory_events", %{"events" => []}, 1)
  end

  test "transport encoding preserves canonical bytes and event identity" do
    event = %{
      "event_id" => "frozen",
      "payload_hash" => "sha256:stable",
      "payload" => %{"text" => "内容", "values" => [true, false, nil, 12]}
    }

    canonical = Backplane.HostAgent.Memory.EventEnvelope.payload_hash(event["payload"])
    payload = %{"events" => [event]}

    envelope = %{
      join_ref: "j",
      ref: "r",
      topic: "host:a",
      event: "memory_events",
      payload: payload
    }

    assert {:ok, bytes} = HostProtocol.encode(envelope)
    assert {:ok, decoded} = HostProtocol.decode(:binary, bytes)
    assert Formata.JSON.decode!(Formata.JSON.encode!(payload)) == decoded.payload

    assert canonical ==
             Backplane.HostAgent.Memory.EventEnvelope.payload_hash(
               hd(decoded.payload["events"])["payload"]
             )
  end
end
