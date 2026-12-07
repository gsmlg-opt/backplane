defmodule Backplane.LLM.Images.AdmissionRaceTest do
  use ExUnit.Case, async: false
  import Ecto.Query
  import Plug.Conn
  alias Ecto.Adapters.SQL.Sandbox
  alias Backplane.{Clients, Repo, Settings}
  alias Backplane.LLM.{Images, Provider, ProviderApi}
  alias Backplane.LLM.Images.{Asset, Operation, Operations, Policy, Worker}
  alias Backplane.LLM.OpenAI.Service
  alias BackplaneLlama.Test.HTTPServer

  @moduletag :tmp_dir
  @image File.read!(Path.expand("../../../fixtures/images/alpha.png", __DIR__))

  test "independent database sessions racing on the same paid request make one POST", %{
    tmp_dir: dir
  } do
    server =
      HTTPServer.open("POST", "/v1/images/generations", fn conn ->
        assert {:ok, body, conn} = read_body(conn)
        assert %{"prompt" => "Race test"} = Formata.JSON.decode!(body)

        conn
        |> put_resp_content_type("application/json")
        |> send_resp(200, Formata.JSON.encode!(%{data: [%{b64_json: Base.encode64(@image)}]}))
      end)

    name = "image-race-" <> Ecto.UUID.generate()

    args = %{
      "model" => name <> "/gpt-image-1",
      "prompt" => "Race test",
      "idempotency_key" => name
    }

    settings = [
      {"services.image.enabled", true},
      {"image.accept_submissions", true},
      {"image.storage_dir", dir}
    ]

    previous = for {k, _} <- settings, do: {k, :ets.lookup(:backplane_settings, k)}
    :ets.insert(:backplane_settings, settings)

    on_exit(fn ->
      for {k, old} <- previous do
        :ets.delete(:backplane_settings, k)
        :ets.insert(:backplane_settings, old)
      end
    end)

    auth =
      unboxed(fn ->
        Sandbox.allow(Repo, self(), Process.whereis(Settings.Credentials.Vault))
        {:ok, _} = Settings.Credentials.store(name, "race-test-only", "llm")
        :sys.get_state(Settings.Credentials.Vault)
        {:ok, p} = Provider.create(%{name: name, credential: name})

        {:ok, a} =
          ProviderApi.create(%{
            provider_id: p.id,
            api_surface: :openai,
            base_url: "http://127.0.0.1:#{server.port}/v1"
          })

        {:ok, s} = Service.create(%{kind: :images, provider_id: p.id})
        {:ok, c, _} = Clients.issue_client(%{name: name, scopes: ["image::*"]})

        auth = %{
          kind: :client_token,
          subject: nil,
          client_id: c.id,
          resource: :mcp,
          scopes: c.scopes
        }

        {:ok, owner} = Policy.authorize(auth, :generate)

        on_exit(fn ->
          unboxed(fn ->
            Repo.delete_all(from row in Asset, where: row.owner == ^owner)
            Repo.delete_all(from row in Operation, where: row.owner == ^owner)
            Clients.delete_client(c)
            Repo.delete!(s)
            Repo.delete!(a)
            Repo.delete!(p)
            Sandbox.allow(Repo, self(), Process.whereis(Settings.Credentials.Vault))
            Settings.Credentials.delete(name)
            :sys.get_state(Settings.Credentials.Vault)
          end)
        end)

        auth
      end)

    receipts = race(fn -> Images.call(:generate, args, auth) end)
    assert [{:ok, first}, {:ok, second}] = receipts
    assert id = first["operation_id"]
    assert second["operation_id"] == id

    claims = race(fn -> Operations.claim() end)
    assert Enum.count(claims, &match?({:ok, %Operation{id: ^id}}, &1)) == 1
    assert {:ok, nil} in claims

    unboxed(fn ->
      Worker.run(id)

      assert {:ok, %{"status" => "succeeded", "assets" => [asset]}} =
               Images.call(:get_result, %{"operation_id" => id}, auth)

      assert {:ok, _, @image} = Images.read(asset["asset_id"], :original, auth)
    end)
  end

  defp race(fun) do
    parent = self()

    tasks =
      for _ <- 1..2 do
        Task.async(fn ->
          unboxed(fn ->
            %{rows: [[pid]]} = Repo.query!("SELECT pg_backend_pid()")
            send(parent, {:ready, self(), pid})

            receive do
              :go -> fun.()
            after
              5000 -> flunk("concurrent connection did not reach barrier")
            end
          end)
        end)
      end

    assert_receive {:ready, one, pid1}, 5000
    assert_receive {:ready, two, pid2}, 5000
    assert pid1 != pid2
    for pid <- [one, two], do: send(pid, :go)
    Enum.map(tasks, &Task.await(&1, 10_000))
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
