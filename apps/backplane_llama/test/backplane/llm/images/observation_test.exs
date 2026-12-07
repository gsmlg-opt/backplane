defmodule Backplane.LLM.Images.ObservationTest do
  use Backplane.LLM.ObservabilityCase, async: false
  import Plug.Conn

  alias Backplane.{Clients, Settings}
  alias Backplane.LLM.{Images, LogQuery, Provider, ProviderApi}
  alias Backplane.LLM.Images.{Asset, Operations, Worker}
  alias Backplane.LLM.OpenAI.Service
  alias BackplaneLlama.Test.HTTPServer

  @moduletag tmp_dir: true, observability_v2: true
  @image File.read!(Path.expand("../../../fixtures/images/alpha.png", __DIR__))
  @secret_prompt "a confidential image prompt"
  @private_key "local-secret-fixture-key"
  @correlation "mcp-request-for-image"
  @stop [:backplane, :llm_proxy, :request, :stop]

  setup %{tmp_dir: dir} do
    values = %{
      "services.image.enabled" => true,
      "image.accept_submissions" => true,
      "image.storage_dir" => dir
    }

    original = for {key, _} <- values, do: {key, :ets.lookup(:backplane_settings, key)}

    on_exit(fn ->
      for {key, rows} <- original do
        :ets.delete(:backplane_settings, key)
        :ets.insert(:backplane_settings, rows)
      end
    end)

    :ets.insert(:backplane_settings, Map.to_list(values))
    Logger.metadata(request_id: @correlation)
    handler = "image-observe-#{System.unique_integer([:positive])}"
    :ok = :telemetry.attach(handler, @stop, &__MODULE__.receive_stop/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)
    {:ok, client, _} = Clients.issue_client(%{name: "image-log-fixture", scopes: ["image::*"]})

    %{
      auth: %{
        kind: :client_token,
        subject: nil,
        resource: :mcp,
        client_id: client.id,
        scopes: client.scopes
      }
    }
  end

  def receive_stop(_name, measurements, meta, pid),
    do: send(pid, {:image_event, measurements, meta})

  test "the paid edit has one Images access row, original MCP correlation and no private payload",
       %{auth: auth} do
    usage = %{
      "input_tokens" => 12,
      "output_tokens" => 24,
      "total_tokens" => 36,
      "input_tokens_details" => %{"cached_tokens" => 2}
    }

    service("edits", Base.encode64(@image), usage)
    {:ok, input} = Images.upload(@image, "image/png", auth)
    refs = [%{"role" => "style", "asset_id" => input["asset_id"]}]

    args =
      Map.merge(args(), %{"target_asset_id" => input["asset_id"], "reference_images" => refs})

    {:ok, %{"operation_id" => id}} = Images.call(:edit, args, auth)
    {:ok, %{id: ^id}} = Operations.claim()
    Worker.run(id)
    assert_receive {:image_event, %{duration_ms: duration}, event}
    assert duration >= 0
    assert event.attributes["metadata"]["image"]["cancel_requested"] == "false"

    for _ <- 1..2 do
      assert {:ok, %{"status" => "succeeded", "assets" => [asset]}} =
               Images.call(:get_result, %{"operation_id" => id}, auth)

      assert {:ok, _, @image} = Images.read(asset["asset_id"], :original, auth)

      assert {:ok, %{"status" => "succeeded"}} =
               Images.call(:cancel, %{"operation_id" => id}, auth)

      assert {:ok, %{"operation_id" => ^id}} = Images.call(:edit, args, auth)
      Worker.recover(id)
    end

    refute_received {:image_event, _, _}
    flush_logs!()
    [row] = LogQuery.list(%{category: :images, request_id: @correlation})
    assert row.event_id == id
    assert row.operation == "images/edits"
    assert row.api_surface == "mcp_images"
    assert row.client_id == auth.client_id
    assert row.provider_name == "image-observer" and row.resolved_model == "gpt-image-2"
    assert row.attempt_count == 1 and row.outcome == "success"
    assert row.input_tokens == 12 and row.output_tokens == 24 and row.cached_tokens == 2
    assert row.total_tokens == 36 and row.response_bytes == byte_size(@image)
    assert row.request_bytes > byte_size(@image)
    assert row.provider_request_id == "up-123"
    assert row.metadata["image"]["backend"] == "platform"
    assert row.metadata["image"]["usage_source"] == "upstream"

    stored = Repo.get!(Asset, Operations.get(id).output_id)
    assert stored.descriptor["metadata"]["relations"]["reference_images"] == refs
    assert stored.descriptor["metadata"]["image_metadata"] == %{"width" => 2}

    for private <- [
          @secret_prompt,
          @private_key,
          Base.encode64(@image),
          "private-image-request-key"
        ] do
      refute inspect({event, row, stored.descriptor}, limit: :infinity) =~ private
    end
  end

  test "known usage survives a local image validation failure", %{auth: auth} do
    service("generations", Base.encode64("invalid media"), %{"output_tokens" => 7})
    {:ok, %{"operation_id" => id}} = Images.call(:generate, args(), auth)
    {:ok, _} = Operations.claim()
    Worker.run(id)

    assert {:error, %{"status" => "unknown_outcome", "usage" => %{"output_tokens" => 7}}} =
             Images.call(:get_result, %{"operation_id" => id}, auth)

    flush_logs!()
    [row] = LogQuery.list(%{category: :images, request_id: @correlation})
    assert row.error_code == "invalid_image"
    assert row.metadata["image"]["submission_state"] == "response_received"
    assert row.output_tokens == 7 and is_nil(row.total_tokens)
    assert row.provider_request_id == "up-123" and row.response_bytes == 13
  end

  test "malformed base64 retains only reported numeric usage in the receipt and access log", %{
    auth: auth
  } do
    service("generations", "???", %{
      "output_tokens" => 7,
      "total_tokens" => @secret_prompt,
      "input_tokens_details" => %{"cached_tokens" => 0, "prompt" => @secret_prompt}
    })

    {:ok, %{"operation_id" => id}} = Images.call(:generate, args(), auth)
    {:ok, %{id: ^id}} = Operations.claim()
    Worker.run(id)

    assert {:error,
            %{
              "status" => "unknown_outcome",
              "usage_source" => "upstream",
              "usage" => usage,
              "error" => %{"code" => "invalid_image", "submission_state" => "response_received"}
            }} = Images.call(:get_result, %{"operation_id" => id}, auth)

    assert usage == %{"output_tokens" => 7, "input_tokens_details" => %{"cached_tokens" => 0}}
    flush_logs!()
    [row] = LogQuery.list(%{category: :images, request_id: @correlation})
    assert row.event_id == id and row.provider_request_id == "up-123"

    assert row.error_code == "invalid_image" and
             row.metadata["image"]["usage_source"] == "upstream"

    assert row.output_tokens == 7 and row.cached_tokens == 0
    assert is_nil(row.input_tokens) and is_nil(row.total_tokens) and is_nil(row.response_bytes)
  end

  test "possibly submitted cancellation recovered after worker loss has no invented usage or repeat stop",
       %{auth: auth} do
    configure(1)
    {:ok, %{"operation_id" => id}} = Images.call(:generate, args(), auth)
    {:ok, op} = Operations.claim()
    {:ok, _} = Operations.mark_sending(op, auth)
    {:ok, %{"status" => "cancel_requested"}} = Images.call(:cancel, %{"operation_id" => id}, auth)
    Worker.recover(id)
    Worker.recover(id)
    assert_receive {:image_event, _, _}
    refute_received {:image_event, _, _}
    flush_logs!()
    [row] = LogQuery.list(%{category: :images, request_id: @correlation})
    assert row.input_tokens == nil and row.output_tokens == nil and row.total_tokens == nil
    assert row.response_bytes == nil
    assert row.metadata["image"]["usage_source"] == "unavailable"
    assert row.metadata["image"]["status"] == "unknown_outcome"
    assert row.metadata["image"]["cancel_requested"] == "true"
    assert row.error_code == "unknown_outcome"
  end

  test "a worker deadline after submission keeps cancellation and an unknown billing outcome", %{
    auth: auth
  } do
    owner = self()

    peer =
      HTTPServer.open_any(fn conn ->
        {:ok, _, conn} = read_body(conn)
        send(owner, {:upstream_accepted, self()})

        receive do
          :finish_response -> send_resp(conn, 500, "")
        after
          2500 -> send_resp(conn, 500, "")
        end
      end)

    {:ok, service} = configure(peer.port)
    {:ok, _} = Service.update(service, %{request_timeout_ms: 1000})
    {:ok, %{"operation_id" => id}} = Images.call(:generate, args(), auth)
    start_supervised!({Worker, name: __MODULE__.Worker})
    assert_receive {:upstream_accepted, pid}, 2000

    assert {:ok, %{"status" => "cancel_requested"}} =
             Images.call(:cancel, %{"operation_id" => id}, auth)

    assert_receive {:image_event, _, event}, 2500
    send(pid, :finish_response)
    assert event.attributes["error_code"] == "execution_timeout"
    assert event.attributes["metadata"]["image"]["status"] == "unknown_outcome"
    assert event.attributes["metadata"]["image"]["cancel_requested"] == "true"
    assert event.attributes["attempt_count"] == 1
    refute_received {:upstream_accepted, _}
  end

  defp args,
    do: %{
      "model" => "image-observer/gpt-image-2",
      "prompt" => @secret_prompt,
      "idempotency_key" => "private-image-request-key"
    }

  defp service(path, base64, usage) do
    server =
      HTTPServer.open("POST", "/v1/images/" <> path, fn conn ->
        response = %{
          data: [
            %{b64_json: base64, image_metadata: %{width: 2, prompt: @secret_prompt}}
          ],
          usage: usage
        }

        conn
        |> put_resp_header("x-request-id", "up-123")
        |> put_resp_content_type("application/json")
        |> send_resp(200, Formata.JSON.encode!(response))
      end)

    configure(server.port)
  end

  defp configure(port) do
    {:ok, _} = Settings.Credentials.store("image-log-fixture-key", @private_key, "llm")

    {:ok, provider} =
      Provider.create(%{name: "image-observer", credential: "image-log-fixture-key"})

    {:ok, _} =
      ProviderApi.create(%{
        provider_id: provider.id,
        api_surface: :openai,
        base_url: "http://127.0.0.1:#{port}/v1"
      })

    {:ok, _} =
      Service.create(%{provider_id: provider.id, kind: :images, default_model: "gpt-image-2"})
  end
end
