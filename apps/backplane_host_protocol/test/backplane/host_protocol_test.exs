defmodule Backplane.HostProtocolTest do
  use ExUnit.Case, async: false

  alias Backplane.HostProtocol
  alias Backplane.HostProtocol.{DTO, Limits}

  defp envelope(overrides) do
    Map.merge(
      %{
        join_ref: "opaque-join",
        ref: "opaque-ref",
        topic: "host:abc",
        event: "status",
        payload: %{}
      },
      overrides
    )
  end

  defp wire(payload),
    do: :erlang.term_to_binary({"bph", 1, nil, "1", "host:a", "status", payload})

  test "ETF V1 round trips metadata, plain maps, proper lists and scalar types" do
    message = envelope(%{payload: %{"values" => [nil, true, false, 123, -1, 1.25, "文字", %{}]}})
    assert {:ok, bytes} = HostProtocol.encode(message)
    assert <<131, _rest::binary>> = bytes

    assert {"bph", 1, "opaque-join", "opaque-ref", "host:abc", "status", _payload} =
             :erlang.binary_to_term(bytes)

    assert {:ok, ^message} = HostProtocol.decode(:binary, bytes)
    assert {:ok, size} = HostProtocol.wire_size(message)
    assert size == byte_size(bytes)
  end

  test "metadata limits admit the boundary and reject one byte above it" do
    for {field, limit} <- [
          join_ref: Limits.max_ref_bytes(),
          ref: Limits.max_ref_bytes(),
          topic: Limits.max_topic_bytes(),
          event: Limits.max_event_bytes()
        ] do
      assert {:ok, bytes} =
               HostProtocol.encode(envelope(%{field => String.duplicate("a", limit)}))

      assert {:ok, _message} = HostProtocol.decode(:binary, bytes)

      assert {:error, :invalid_metadata} =
               HostProtocol.encode(envelope(%{field => String.duplicate("a", limit + 1)}))

      assert {:error, :invalid_metadata} = HostProtocol.encode(envelope(%{field => <<255>>}))
    end

    assert {:ok, _bytes} = HostProtocol.encode(envelope(%{join_ref: nil, ref: nil}))
  end

  test "rejects wrong opcode, magic, version, envelope arity and metadata types" do
    assert {:error, :invalid_opcode} = HostProtocol.decode(:text, "[]")

    for {term, reason} <- [
          {{"bad", 1, nil, nil, "h", "e", %{}}, :invalid_magic},
          {{"bph", 2, nil, nil, "h", "e", %{}}, :unsupported_version},
          {{"bph", 1, nil, nil, "h", "e"}, :invalid_envelope},
          {{"bph", 1, 12, nil, "h", "e", %{}}, :invalid_metadata},
          {{"bph", 1, nil, nil, "h", "e", []}, :invalid_envelope}
        ] do
      assert {:error, ^reason} = HostProtocol.decode(:binary, :erlang.term_to_binary(term))
    end
  end

  test "rejects truncation, garbage, trailing bytes and concatenated terms" do
    bytes = wire(%{"ok" => true})
    assert {:error, :invalid_etf} = HostProtocol.decode(:binary, <<>>)
    assert {:error, :invalid_etf} = HostProtocol.decode(:binary, "garbage")
    assert {:error, :invalid_etf} = HostProtocol.decode(:binary, <<131, 255>>)

    for length <- 1..(byte_size(bytes) - 1) do
      assert {:error, :invalid_etf} = HostProtocol.decode(:binary, binary_part(bytes, 0, length))
    end

    assert {:error, :trailing_bytes} = HostProtocol.decode(:binary, bytes <> <<0>>)
    assert {:error, :trailing_bytes} = HostProtocol.decode(:binary, bytes <> bytes)
  end

  test "unknown atoms are rejected without adding atoms after decoder warmup" do
    assert {:ok, _message} = HostProtocol.decode(:binary, wire(%{}))
    assert {:error, :invalid_etf} = HostProtocol.decode(:binary, <<131, 255>>)
    name = "bph_untrusted_atom_" <> Integer.to_string(System.unique_integer([:positive]))
    bytes = <<131, 119, byte_size(name), name::binary>>
    before_count = :erlang.system_info(:atom_count)

    assert {:error, :invalid_etf} = HostProtocol.decode(:binary, bytes)
    assert before_count == :erlang.system_info(:atom_count)
  end

  test "existing atoms, structs, tuples, pid, reference, port, fun and bitstring are forbidden" do
    forbidden = [
      :existing_atom,
      %{__struct__: Date},
      {1, 2},
      self(),
      make_ref(),
      &self/0,
      <<1::1>>
    ]

    forbidden = Port.list() ++ forbidden

    for value <- forbidden do
      assert {:error, reason} = HostProtocol.decode(:binary, wire(%{"bad" => value}))
      assert reason in [:invalid_payload_type, :invalid_etf]
    end

    assert {:error, :invalid_payload_type} =
             HostProtocol.decode(:binary, wire(%{"bad" => [1 | 2]}))

    assert {:error, :invalid_payload_key} = HostProtocol.decode(:binary, wire(%{key: "value"}))
  end

  test "plain text and keys require UTF-8 even when a different raw field is allowed" do
    assert {:error, :invalid_payload_text} =
             HostProtocol.decode(:binary, wire(%{"value" => <<255>>}))

    assert {:error, :invalid_payload_key} =
             HostProtocol.decode(:binary, wire(%{<<255>> => "value"}))

    message =
      envelope(%{
        event: "api_request",
        payload: %{"protocol" => "host_api.v2", "body" => <<255>>, "other" => <<255>>}
      })

    assert {:error, :invalid_payload_text} = HostProtocol.encode(message)

    for payload <- [%{"body" => <<255>>}, %{"protocol" => "host_api.v1", "body" => <<255>>}] do
      assert {:error, :invalid_payload_text} =
               HostProtocol.encode(envelope(%{event: "api_request", payload: payload}))
    end
  end

  test "only the explicit v2 request, response and bundle fields carry arbitrary bytes" do
    raw = <<0, 255, 131, 80, "YWJj", 0>>

    messages = [
      envelope(%{event: "api_request", payload: %{"protocol" => "host_api.v2", "body" => raw}}),
      envelope(%{
        event: "api_response",
        payload: %{"protocol" => "host_api.v2", "type" => "chunk", "data" => raw}
      }),
      envelope(%{
        event: "phx_reply",
        payload: %{
          "status" => "ok",
          "response" => %{
            "ok" => true,
            "result" => %{"protocol" => "skill_bundle.v2", "encoding" => "binary", "data" => raw}
          }
        }
      })
    ]

    for message <- messages do
      assert {:ok, bytes} = HostProtocol.encode(message)
      assert {:ok, ^message} = HostProtocol.decode(:binary, bytes)
    end

    assert {:error, :invalid_payload_text} =
             HostProtocol.encode(
               envelope(%{event: "other", payload: %{"protocol" => "host_api.v2", "body" => raw}})
             )
  end

  test "top-level compressed and nested malformed compressed ETF are rejected" do
    compressed =
      :erlang.term_to_binary(
        {"bph", 1, nil, nil, "h", "e", %{"text" => String.duplicate("x", 1000)}},
        compressed: 9
      )

    assert <<131, 80, _rest::binary>> = compressed
    assert {:error, :compressed_etf} = HostProtocol.decode(:binary, compressed)

    # COMPRESSED is only a valid top-level ETF tag. Place it where a map value is expected.
    <<131, tuple::binary>> = wire(%{"bad" => nil})
    malformed = <<131>> <> binary_part(tuple, 0, byte_size(tuple) - 5) <> <<80, 0, 0, 0, 0>>
    assert {:error, :invalid_etf} = HostProtocol.decode(:binary, malformed)
  end

  test "depth and node budgets reject costly input and subsequent decodes stay available" do
    depth_boundary = Enum.reduce(1..63, 0, fn _index, nested -> [nested] end)
    assert {:ok, _message} = HostProtocol.decode(:binary, wire(%{"nested" => depth_boundary}))

    assert {:error, :max_depth} =
             HostProtocol.decode(:binary, wire(%{"nested" => [depth_boundary]}))

    assert {:error, :max_nodes} =
             HostProtocol.decode(:binary, wire(%{"nodes" => List.duplicate(0, 100_000)}))

    assert {:error, :invalid_etf} =
             HostProtocol.decode(:binary, <<131, 108, 255, 255, 255, 255, 106>>)

    assert {:ok, _message} = HostProtocol.decode(:binary, wire(%{"still" => "available"}))
  end

  test "wire size includes the whole envelope and final encode enforces the limit" do
    message = envelope(%{payload: %{"value" => ""}})
    assert {:ok, overhead} = HostProtocol.wire_size(message)

    at_limit =
      put_in(
        message.payload["value"],
        String.duplicate("a", Limits.max_message_bytes() - overhead)
      )

    assert {:ok, bytes} = HostProtocol.encode(at_limit)
    assert byte_size(bytes) == Limits.max_message_bytes()
    assert {:ok, ^at_limit} = HostProtocol.decode(:binary, bytes)

    oversized = update_in(at_limit.payload["value"], &(&1 <> "a"))
    assert {:ok, size} = HostProtocol.wire_size(oversized)
    assert size == Limits.max_message_bytes() + 1
    assert {:error, :message_too_large} = HostProtocol.encode(oversized)
    assert {:error, :message_too_large} = HostProtocol.decode(:binary, bytes <> <<0>>)

    assert {:error, :message_too_large} =
             HostProtocol.budget(message.topic, message.event, at_limit.payload)

    refute HostProtocol.fits?(message.topic, message.event, at_limit.payload)
    assert HostProtocol.fits?(message.topic, message.event, message.payload)
  end

  test "DTO projection handles known values and detects atom/string key collisions" do
    raw = <<0, 255>>

    assert {:ok, %{"kind" => "ready", "body" => ^raw, "at" => "2026-12-11T00:00:00Z"}} =
             DTO.project(%{kind: :ready, body: raw, at: ~U[2026-12-11 00:00:00Z]})

    assert {:error, :duplicate_key} = DTO.project(%{:kind => 1, "kind" => 2})
    assert {:error, :unsupported_struct} = DTO.project(%URI{})
    assert {:error, :invalid_dto} = DTO.project(%{bad: self()})
    assert {:error, :invalid_dto} = DTO.project([1 | 2])
    assert {:error, :invalid_dto_key} = DTO.project(%{1 => "bad"})
    assert {:error, :invalid_dto} = DTO.project(%{__struct__: DateTime})
  end
end
