defmodule Backplane.Memory.ProxyAuthTest do
  use Backplane.Memory.DataCase, async: false

  alias Backplane.Memory.Embedding.Client
  alias Backplane.Memory.LLM.ChatClient

  setup do
    keys = ["memory.proxy_credential", "memory.llm_model"]
    snapshot = Map.new(keys, &{&1, :ets.lookup(:backplane_settings, &1)})

    on_exit(fn ->
      Enum.each(snapshot, fn {key, rows} ->
        :ets.delete(:backplane_settings, key)
        if rows != [], do: :ets.insert(:backplane_settings, rows)
      end)
    end)

    :ets.insert(:backplane_settings, {"memory.llm_model", "synthetic-model"})
    HTTP.Test.verify_on_exit!()
    :ok
  end

  test "a retired gateway credential is ignored by chat and embedding requests" do
    :ets.insert(:backplane_settings, {"memory.proxy_credential", "missing-memory-resource-token"})

    HTTP.Test.stub(__MODULE__, fn request ->
      assert HTTP.Headers.get_all(request.headers, "authorization") == []
      assert HTTP.Headers.get_all(request.headers, "x-backplane-memory-capture") == ["skip"]

      case request.url.path do
        "/v1/embeddings" ->
          HTTP.Test.json(%{"data" => [%{"index" => 0, "embedding" => List.duplicate(0.1, 2560)}]})

        "/v1/responses" ->
          HTTP.Test.response(200, """
          data: {"type":"response.output_text.delta","delta":"ok"}

          data: {"type":"response.completed","response":{"status":"completed","output":[]}}

          """)
      end
    end)

    opts = [model: "synthetic-model", http_options: [adapter: {HTTP.Test, __MODULE__}]]
    assert {:ok, [_]} = Client.embed(["alpha"], :document, opts)
    assert {:ok, %{content: "ok"}} = ChatClient.complete([], [], opts)
  end
end
