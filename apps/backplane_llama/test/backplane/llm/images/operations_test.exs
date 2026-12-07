defmodule Backplane.LLM.Images.OperationsTest do
  use BackplaneLlama.DataCase, async: false
  alias Backplane.{Clients, Settings}
  alias Backplane.LLM.{Images, Provider, ProviderApi}
  alias Backplane.LLM.Images.{Asset, Assets, Operation, Operations, Policy, Store, Worker}
  alias Backplane.LLM.OpenAI.Service

  @moduletag :tmp_dir
  @image File.read!(Path.expand("../../../fixtures/images/alpha.png", __DIR__))
  setup %{tmp_dir: dir} do
    fields = %{
      "services.image.enabled" => true,
      "image.accept_submissions" => true,
      "image.storage_dir" => dir,
      "image.queue_limit" => 5,
      "image.owner_concurrency" => 1
    }

    rows = for {key, _} <- fields, do: {key, :ets.lookup(:backplane_settings, key)}

    on_exit(fn ->
      Enum.each(rows, fn {key, v} ->
        :ets.delete(:backplane_settings, key)
        :ets.insert(:backplane_settings, v)
      end)
    end)

    :ets.insert(:backplane_settings, Map.to_list(fields))
    {:ok, client, _} = Clients.issue_client(%{name: "fixture-owner", scopes: ["image::*"]})

    auth = %{
      kind: :client_token,
      subject: nil,
      client_id: client.id,
      resource: :mcp,
      scopes: client.scopes
    }

    {:ok, _} = Settings.Credentials.store("image-lifecycle-test", "offline-fixture", "llm")
    {:ok, provider} = Provider.create(%{name: "local-image", credential: "image-lifecycle-test"})

    {:ok, _} =
      ProviderApi.create(%{
        provider_id: provider.id,
        api_surface: :openai,
        base_url: "http://127.0.0.1:1/v1"
      })

    {:ok, _} =
      Service.create(%{provider_id: provider.id, kind: :images, default_model: "gpt-image-1"})

    %{auth: auth, client: client}
  end

  test "recovery finalizes a captured output without another submission, including a cancellation race",
       %{auth: auth} do
    id = submit(auth, "capture")
    assert {:ok, op} = Operations.claim()
    assert {:ok, _} = Operations.mark_sending(op, auth)

    assert {:ok, %{"status" => "cancel_requested"}} =
             Images.call(:cancel, %{"operation_id" => id}, auth)

    assert {:ok, _descriptor} =
             Store.publish(op.output_id, @image, "image/png", %{
               "source" => "generated",
               "operation_id" => op.id,
               "usage" => %{"total_tokens" => 2},
               "request_id" => "fixture"
             })

    for _ <- 1..2, do: Worker.recover(id)

    assert {:ok,
            %{
              "status" => "succeeded",
              "usage" => %{"total_tokens" => 2},
              "cancellation" => %{"requested" => true},
              "assets" => [asset]
            }} =
             Images.call(:get_result, %{"idempotency_key" => "capture"}, auth)

    assert asset["asset_id"] == op.output_id
    assert {:ok, _, @image} = Images.read(op.output_id, :original, auth)
    assert {:ok, nil} = Operations.claim()
  end

  test "possible submission followed by cancellation and worker loss becomes unknown exactly once",
       %{auth: auth} do
    id = submit(auth, "interrupted")
    assert {:ok, op} = Operations.claim()
    assert {:ok, _} = Operations.mark_sending(op, auth)
    Images.call(:cancel, %{"operation_id" => id}, auth)
    Worker.recover(id)
    Worker.recover(id)

    assert {:error,
            %{
              "status" => "unknown_outcome",
              "submission_state" => "may_have_been_sent",
              "cancellation" => %{"requested" => true, "upstream_confirmed" => false}
            }} =
             Images.call(:generate, args("interrupted"), auth)

    assert {:ok, nil} = Operations.claim()
    assert is_nil(Operations.get(id).payload)
  end

  test "a deferred first attempt revalidates current scopes, admission and provider enablement",
       %{auth: auth, client: client} do
    for cause <- [:scopes, :admission, :provider] do
      id = submit(auth, Atom.to_string(cause))
      {:ok, op} = Operations.claim()
      provider = Provider.get(op.route["provider_id"])

      case cause do
        :scopes -> Clients.update_client(client, %{scopes: ["image::get_result"]})
        :admission -> :ets.insert(:backplane_settings, {"image.accept_submissions", false})
        :provider -> Provider.update(provider, %{enabled: false})
      end

      Worker.run(id)

      assert %Operation{status: "failed", submission_state: "not_attempted", payload: nil} =
               Operations.get(id)

      Clients.update_client(Clients.get_client(client.id), %{scopes: ["image::*"]})
      :ets.insert(:backplane_settings, {"image.accept_submissions", true})
      Provider.update(Provider.get(provider.id), %{enabled: true})
    end
  end

  test "revoking input access during preparation prevents the send transition", %{
    auth: auth,
    client: client
  } do
    assert {:ok, uploaded} = Images.upload(@image, "image/png", auth)
    opts = Map.put(args("prepared-edit"), "target_asset_id", uploaded["asset_id"])
    assert {:ok, _} = Images.call(:edit, opts, auth)
    assert {:ok, op} = Operations.claim()
    assert {:ok, %{target: %{bytes: @image}}} = Assets.inputs(op, auth)

    assert {:ok, _} = Clients.update_client(client, %{scopes: ["image::edit"]})
    assert {:error, :forbidden} = Operations.mark_sending(op, auth)
    assert %{submission_state: "not_attempted"} = Operations.get(op.id)
  end

  test "queue bound, encrypted pending payload, live input lease and cleanup", %{auth: auth} do
    :ets.insert(:backplane_settings, {"image.queue_limit", 1})
    assert {:ok, uploaded} = Images.upload(@image, "image/png", auth)
    input = uploaded["asset_id"]
    opts = args("leased") |> Map.put("target_asset_id", input)
    assert {:ok, receipt} = Images.call(:edit, opts, auth)
    op = Operations.get(receipt["operation_id"])
    refute String.contains?(op.payload, opts["prompt"])

    assert {:error, %{"error" => %{"code" => "queue_full"}}} =
             Images.call(:generate, args("extra"), auth)

    past = DateTime.add(DateTime.utc_now(), -60)
    Repo.update_all(from(a in Asset, where: a.id == ^input), set: [expires_at: past])
    Assets.cleanup(DateTime.utc_now())
    assert {:ok, @image} = Store.read(input, :original)
    assert {:error, :asset_expired} = Images.read(input, :original, auth)

    assert {:ok, %{"status" => "cancelled"}} =
             Images.call(:cancel, %{"operation_id" => op.id}, auth)

    Assets.cleanup(DateTime.utc_now())
    assert {:error, :asset_not_found} = Store.read(input, :original)
    assert {:ok, %{"status" => "cancelled"}} = Images.call(:edit, opts, auth)
    Repo.update_all(from(o in Operation, where: o.id == ^op.id), set: [expires_at: past])
    Operations.clear_expired(DateTime.utc_now())
    assert is_nil(Operations.get(op.id))
  end

  test "empty auth and malformed requests are rejected without durable admission", %{auth: auth} do
    for invalid <- [%{}, %{kind: :open}, Map.delete(auth, :subject)] do
      assert {:error, %{"operation_id" => nil}} = Images.call(:generate, args("refused"), invalid)
    end

    assert {:error, %{"error" => %{"code" => "invalid_arguments"}}} =
             Images.call(
               :generate,
               Map.put(args("invalid"), "url", "https://example.invalid"),
               auth
             )

    assert {:error, :unauthorized} = Policy.authorize(%{}, :read_asset)
    assert Repo.aggregate(Operation, :count) == 0
  end

  defp args(key),
    do: %{
      "idempotency_key" => key,
      "model" => "local-image/gpt-image-1",
      "prompt" => "only the worker needs this prompt"
    }

  defp submit(auth, key) do
    {:ok, %{"operation_id" => id}} = Images.call(:generate, args(key), auth)
    id
  end
end
