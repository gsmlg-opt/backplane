defmodule Backplane.Memory.Records.SearchTest do
  use Backplane.Memory.DataCase, async: false

  import ExUnit.CaptureLog

  require Logger

  alias Backplane.Embedding
  alias Backplane.Memory.Embedding.{CircuitBreaker, Profile}
  alias Backplane.Memory.{EmbeddingStub, Record, Records}
  alias Backplane.Memory.Workers.EmbedRecordsWorker

  setup do
    CircuitBreaker.reset()
    HTTP.Test.verify_on_exit!()

    on_exit(fn ->
      Application.delete_env(:backplane_memory, :embed_model)
      Application.delete_env(:backplane_memory, :embedding_http_options)
      CircuitBreaker.reset()
    end)
  end

  defp configure(fixture) do
    HTTP.Test.stub(EmbeddingStub, fixture)
    Application.put_env(:backplane_memory, :embed_model, "test-embed")

    Application.put_env(:backplane_memory, :embedding_http_options,
      adapter: {HTTP.Test, EmbeddingStub}
    )
  end

  defp remember!(content, extra \\ %{}) do
    {:ok, r} = Records.remember(Map.merge(%{"content" => content, "writer" => "agent"}, extra))
    r
  end

  defp legacy_collector!(content, extra \\ %{}) do
    host = "legacy-host-#{System.unique_integer([:positive])}"

    attrs =
      Map.merge(
        %{
          kind: "fact",
          content: content,
          writer: "host_collector",
          integration: "host_collector",
          host_id: host,
          subjects: [%{"type" => "host", "key" => host}],
          subject_keys: ["host:" <> host],
          property: "host_snapshot",
          observed_at: DateTime.utc_now()
        },
        extra
      )

    # Historical rows predate the write ban; never create them through remember/1.
    repo().insert!(struct!(Record, attrs))
  end

  defp ids(records), do: Enum.map(records, & &1.id)

  defp register!(provider, model) do
    {:ok, _} = Backplane.Settings.Credentials.store(provider, "synthetic", "llm")

    {:ok, registered} =
      Embedding.create_provider_with_model(%{
        "name" => provider,
        "credential" => provider,
        "enabled" => true,
        "base_url" => "http://example.invalid/v1",
        "model" => model,
        "model_enabled" => true
      })

    %{registered.model | provider: registered.provider}
  end

  defp select_model(model) do
    Application.put_env(:backplane_memory, :embed_model, Embedding.model_id(model))
    Profile.current()
  end

  defp stored(record) do
    repo().one!(
      from(r in Record,
        where: r.id == ^record.id,
        select: {r.embedding_key, fragment("vector_dims(?)", r.embedding)}
      )
    )
  end

  test "vector-only neighbour is returned when configured, not when unconfigured" do
    far = remember!("completely unrelated words axis:7")
    near = remember!("nothing in common here axis:0")

    configure(&EmbeddingStub.plug/1)
    :ok = EmbedRecordsWorker.perform(%Styx.Job{args: %{}})

    # query text "axis:0" has no keyword overlap with `near` beyond the axis token; use a
    # query whose only link is the vector.
    # Both are embedded; the nearest vector ranks first, so limit 1 keeps only `near`.
    assert [near.id] == ids(Records.search("zzqq", %{"limit" => 1}))
    assert far.id in ids(Records.search("zzqq", %{}))

    Application.delete_env(:backplane_memory, :embed_model)
    Application.delete_env(:backplane_memory, :embedding_http_options)
    assert Records.search("zzqq", %{}) == []
  end

  describe "historical host collectors" do
    test "full-text recall excludes collectors before applying its limit" do
      memory =
        remember!("durable service memory", %{
          "observed_at" => DateTime.add(DateTime.utc_now(), -3600, :second)
        })

      collector = legacy_collector!("durable service snapshot")

      assert [memory.id] == ids(Records.search("durable service", %{"limit" => 1}))
      assert repo().get!(Record, collector.id).status == "active"
    end

    test "page totals and offsets exclude collectors before pagination" do
      older =
        remember!("service knowledge", %{
          "observed_at" => DateTime.add(DateTime.utc_now(), -7200, :second)
        })

      remember!("service knowledge", %{
        "observed_at" => DateTime.add(DateTime.utc_now(), -3600, :second)
      })

      for n <- 1..3, do: legacy_collector!("service snapshot #{n}")

      for query <- ["", "service"] do
        assert %{records: [record], page: 2, total: 2} = Records.page(query, %{}, 2, 1, [])
        assert record.id == older.id
      end
    end

    test "explicit management filters preserve access and existing status semantics" do
      memory = remember!("service knowledge")
      collector = legacy_collector!("service snapshot")

      forgotten =
        legacy_collector!("service history", %{
          status: "forgotten",
          forgotten_reason: "kept for audit",
          forgotten_at: DateTime.utc_now()
        })

      cases = [
        {%{}, [memory.id]},
        {%{"include_inactive" => false}, [memory.id]},
        {%{"status" => nil}, [memory.id]},
        {%{"writer" => "agent"}, [memory.id]},
        {%{"writer" => "host_collector"}, [collector.id]},
        {%{"writer" => ["agent", "host_collector"]}, [memory.id, collector.id]},
        {%{"status" => "active"}, [memory.id, collector.id]},
        {%{"status" => ["active"]}, [memory.id, collector.id]},
        {%{"include_inactive" => true}, [memory.id, collector.id, forgotten.id]},
        {%{"writer" => "host_collector", "status" => "forgotten"}, []},
        {%{"include_inactive" => true, "writer" => "host_collector", "status" => "forgotten"},
         [forgotten.id]}
      ]

      for {filters, expected} <- cases do
        assert Enum.sort(ids(Records.search("service", filters))) == Enum.sort(expected)

        assert %{records: records, total: total} = Records.page("service", filters, 1, 20, [])
        assert Enum.sort(ids(records)) == Enum.sort(expected)
        assert total == length(expected)
      end
    end

    test "neither hybrid leg lets collectors fill its candidate window" do
      semantic = remember!("semantic knowledge axis:7")
      configure(&EmbeddingStub.plug/1)
      assert :ok = EmbedRecordsWorker.perform(%Styx.Job{})

      Application.delete_env(:backplane_memory, :embed_model)

      textual =
        remember!("durable knowledge", %{
          "observed_at" => DateTime.add(DateTime.utc_now(), -3600, :second)
        })

      configure(&EmbeddingStub.plug/1)
      profile = Profile.current()

      # Both legs take 50 candidates. These newer exact text matches are also
      # nearer to the query vector than the eligible semantic-only record.
      for n <- 1..51 do
        legacy_collector!("durable host snapshot #{n}", %{
          embedding: Pgvector.new(EmbeddingStub.vector(0)),
          embedding_key: profile.key
        })
      end

      assert [semantic.id] == ids(Records.search("zzqq", %{"limit" => 1}))
      assert [textual.id] == ids(Records.search("durable", %{"limit" => 1}))

      assert [%Record{writer: "host_collector"}] =
               Records.search("zzqq", %{"writer" => "host_collector", "limit" => 1})
    end

    test "pending collectors neither consume the embedding batch nor call the provider" do
      earlier = DateTime.add(DateTime.utc_now(), -3600, :second)

      for n <- 1..51 do
        legacy_collector!("old snapshot #{n}", %{inserted_at: earlier})
      end

      memory = remember!("knowledge to embed")

      configure(fn request ->
        params = Formata.JSON.decode!(IO.iodata_to_binary(request.body))
        assert params["input"] == ["knowledge to embed"]
        EmbeddingStub.plug(request)
      end)

      assert :ok = EmbedRecordsWorker.perform(%Styx.Job{})
      assert {Profile.current().key, 2560} == stored(memory)

      assert repo().aggregate(
               from(r in Record, where: r.writer == "host_collector" and not is_nil(r.embedding)),
               :count,
               :id
             ) == 0

      owner = self()

      HTTP.Test.stub(EmbeddingStub, fn request ->
        send(owner, :collector_embedding_request)
        EmbeddingStub.plug(request)
      end)

      assert :ok = EmbedRecordsWorker.perform(%Styx.Job{})
      refute_received :collector_embedding_request
    end

    test "an in-flight response cannot update a record that is now a host collector" do
      memory = remember!("in-flight knowledge")

      repo().update_all(from(r in Record, where: r.id == ^memory.id),
        set: [embedding_key: "legacy-profile", embedding: Pgvector.new([1.0, 0.5])]
      )

      configure(fn request ->
        repo().update_all(from(r in Record, where: r.id == ^memory.id),
          set: [writer: "host_collector", integration: "host_collector"]
        )

        EmbeddingStub.plug(request)
      end)

      assert :ok = EmbedRecordsWorker.perform(%Styx.Job{})
      assert {"legacy-profile", 2} == stored(memory)
      assert repo().get!(Record, memory.id).writer == "host_collector"
    end
  end

  describe "ranking" do
    test "a fresh exact match outranks older embedded weak matches before it is embedded" do
      configure(&EmbeddingStub.plug/1)

      older =
        for n <- 1..12 do
          remember!("launchd job job#{n} is loaded on p4 listening port #{n} axis:0", %{
            "subjects" => [%{"type" => "service", "key" => "job#{n}"}]
          })
        end

      :ok = EmbedRecordsWorker.perform(%Styx.Job{args: %{}})

      # Stored while embeddings are unavailable, so it has no vector yet.
      Application.delete_env(:backplane_memory, :embed_model)
      fresh = remember!("Acceptance: the billing service on host acc-A listens on port 8443.")
      configure(&EmbeddingStub.plug/1)

      assert is_nil(repo().one(from(r in Record, where: r.id == ^fresh.id, select: r.embedding)))
      assert Enum.all?(older, &(&1.id != fresh.id))

      assert [first | _] = Records.search("billing service port axis:0", %{})
      assert first.id == fresh.id
    end

    test "query terms do not match a subject's type prefix" do
      typed =
        remember!("alpha runs nightly", %{
          "subjects" => [%{"type" => "service", "key" => "alpha"}]
        })

      keyed =
        remember!("runs nightly", %{"subjects" => [%{"type" => "service", "key" => "billing"}]})

      refute typed.id in ids(Records.search("service", %{}))
      assert keyed.id in ids(Records.search("billing", %{}))
    end

    test "full-text fallback ranks records matching more query terms first" do
      newer = remember!("only the service word here")

      older =
        remember!("billing and port are both here", %{
          "observed_at" => DateTime.add(DateTime.utc_now(), -86_400, :second)
        })

      assert [first | rest] = Records.search("billing service port", %{})
      assert first.id == older.id
      assert newer.id in ids(rest)
    end
  end

  test "proxy 500 on query embedding falls back to full-text" do
    r = remember!("zebra crossing notes")
    configure(&EmbeddingStub.error_plug/1)

    previous = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: previous) end)

    log =
      capture_log([level: :debug], fn ->
        assert [r.id] == ids(Records.search("zebra", %{}))
      end)

    assert log =~ "embedding"
  end

  test "open breaker skips embedding and uses full-text" do
    r = remember!("giraffe notes")
    configure(fn _request -> flunk("breaker open; proxy must not be called") end)
    for _ <- 1..5, do: CircuitBreaker.record_failure()
    assert [r.id] == ids(Records.search("giraffe", %{}))
  end

  test "a blank query never calls the proxy and does not count as a breaker failure" do
    configure(fn _request -> flunk("blank query must not be embedded") end)

    for _ <- 1..10, do: assert(Records.search("   ", %{}) == [])

    assert CircuitBreaker.allow_request?()
  end

  test "records loaded through the schema do not carry the embedding vector" do
    a = remember!("alpha axis:3")
    configure(&EmbeddingStub.plug/1)
    assert :ok = EmbedRecordsWorker.perform(%Styx.Job{args: %{}})

    assert %{rows: [[true]]} =
             repo().query!("SELECT embedding IS NOT NULL FROM memory_records WHERE id = $1", [
               Ecto.UUID.dump!(a.id)
             ])

    assert %Record{embedding: nil} = repo().get!(Record, a.id)
    assert [%Record{embedding: nil}] = Records.search("alpha", %{})
  end

  test "worker fills embeddings for active records" do
    a = remember!("alpha axis:3", %{"title" => "T"})
    gone = remember!("beta axis:4")
    {:ok, _} = Records.forget(gone.id, "x")
    configure(&EmbeddingStub.plug/1)

    assert :ok = EmbedRecordsWorker.perform(%Styx.Job{args: %{}})

    assert %{rows: [[true]]} =
             repo().query!("SELECT embedding IS NOT NULL FROM memory_records WHERE id = $1", [
               Ecto.UUID.dump!(a.id)
             ])

    assert %{rows: [[false]]} =
             repo().query!("SELECT embedding IS NOT NULL FROM memory_records WHERE id = $1", [
               Ecto.UUID.dump!(gone.id)
             ])
  end

  test "worker leaves embedding null and warns on wrong-dimension vectors" do
    a = remember!("alpha")
    configure(&EmbeddingStub.short_plug/1)
    model = register!("explicit", "long")
    :ok = Embedding.set_dimensions(model, 2560, 2560)
    select_model(model)

    log = capture_log(fn -> assert :ok = EmbedRecordsWorker.perform(%Styx.Job{args: %{}}) end)

    assert log =~ "embedding"
    assert log =~ "embedding_dimensions_mismatch"

    assert %{rows: [[false]]} =
             repo().query!("SELECT embedding IS NOT NULL FROM memory_records WHERE id = $1", [
               Ecto.UUID.dump!(a.id)
             ])

    assert %Record{} = repo().get!(Record, a.id)
  end

  test "unknown 2560-dimensional data is preserved for retry, then replaced by native vectors" do
    row = remember!("project atlas")
    old = Pgvector.new(EmbeddingStub.vector(0))
    repo().update_all(Record, set: [embedding: old])
    model = register!("ollama", "embeddinggemma-2:latest")
    configure(&EmbeddingStub.error_plug/1)
    profile = select_model(model)
    capture_log(fn -> EmbedRecordsWorker.perform(%Styx.Job{}) end)
    assert stored(row) == {nil, 2560}

    owner = self()

    HTTP.Test.stub(EmbeddingStub, fn request ->
      params = Formata.JSON.decode!(IO.iodata_to_binary(request.body))
      send(owner, {:request, params})
      EmbeddingStub.plug(request, 768)
    end)

    assert Records.search("zzqq") == []
    assert [row.id] == ids(Records.search("atlas"))
    assert :ok = EmbedRecordsWorker.perform(%Styx.Job{})
    assert {profile.key, 768} == stored(row)
    assert [row.id] == ids(Records.search("zzqq"))
    assert Embedding.get_model(model.id).native_dimensions == 768

    for _ <- 1..4 do
      assert_received {:request, %{"model" => "ollama/embeddinggemma-2:latest"} = params}
      refute Map.has_key?(params, "dimensions")
    end

    assert :ok = EmbedRecordsWorker.perform(%Styx.Job{})
    refute_received {:request, _}
  end

  test "even the selected 2560-dimensional model must backfill untagged vectors" do
    row = remember!("legacy")
    repo().update_all(Record, set: [embedding: Pgvector.new(EmbeddingStub.vector(1))])
    configure(&EmbeddingStub.plug/1)
    profile = select_model(register!("qwen", "embed"))
    assert Records.search("zzqq") == []
    assert [row.id] == ids(Records.search("legacy"))
    assert :ok = EmbedRecordsWorker.perform(%Styx.Job{})
    assert {profile.key, 2560} == stored(row)
    assert [row.id] == ids(Records.search("zzqq"))
  end

  test "model changes isolate equal lengths, and size overrides affect both retrieval legs" do
    row = remember!("launch alpha")
    a = register!("first", "embed")
    b = register!("second", "embed")
    owner = self()

    configure(fn request ->
      params = Formata.JSON.decode!(IO.iodata_to_binary(request.body))
      send(owner, {params["model"], params["dimensions"], params["input"]})
      EmbeddingStub.plug(request, params["dimensions"] || 768)
    end)

    first = select_model(a)
    assert :ok = EmbedRecordsWorker.perform(%Styx.Job{})
    assert {first.key, 768} == stored(row)

    second = select_model(b)
    assert Records.search("zzqq") == []
    assert [row.id] == ids(Records.search("alpha"))
    assert :ok = EmbedRecordsWorker.perform(%Styx.Job{})
    assert {second.key, 768} == stored(row)
    assert [row.id] == ids(Records.search("zzqq"))

    assert :ok = Profile.verify_and_save(Profile.current(), 256)
    assert Records.search("zzqq") == []
    assert [row.id] == ids(Records.search("alpha"))
    assert :ok = EmbedRecordsWorker.perform(%Styx.Job{})
    assert {second.key, 256} == stored(row)
    assert [row.id] == ids(Records.search("zzqq"))
    assert_received {"second/embed", 256, ["launch alpha"]}
    assert_received {"second/embed", 256, ["Instruct:" <> _]}

    assert %{override: nil, dimensions: 768} = select_model(a)
    assert %{override: 256, dimensions: 256} = select_model(b)
    assert :ok = Profile.verify_and_save(Profile.current(), nil)
    assert Records.search("zzqq") == []
    assert :ok = EmbedRecordsWorker.perform(%Styx.Job{})
    assert {second.key, 768} == stored(row)
  end

  test "replacement of a native service under the same provider and model requires fresh vectors" do
    alias Backplane.LLM.{OpenAI.Service, Provider, ProviderApi}

    row = remember!("native service")
    configure(&EmbeddingStub.plug(&1, 768))
    {:ok, _} = Backplane.Settings.Credentials.store("test-native", "synthetic", "llm")
    {:ok, provider} = Provider.create(%{name: "vectors", credential: "test-native"})

    {:ok, _} =
      ProviderApi.create(%{
        provider_id: provider.id,
        api_surface: :openai,
        base_url: "https://example.invalid/v1"
      })

    attrs = %{kind: :embeddings, provider_id: provider.id, models: ["org/model"]}
    {:ok, service} = Service.create(attrs)
    Application.put_env(:backplane_memory, :embed_model, "vectors/org/model")
    assert :ok = EmbedRecordsWorker.perform(%Styx.Job{})
    assert %{key: first, dimensions: 768} = Profile.current()
    assert {first, 768} == stored(row)
    assert [row.id] == ids(Records.search("zzqq"))

    {:ok, _} = Service.delete(service)
    assert [row.id] == ids(Records.search("native"))
    {:ok, _} = Service.create(attrs)
    assert %{key: replacement, dimensions: nil} = Profile.current()
    refute replacement == first
    assert :ok = Profile.check(Profile.current())
    assert %{dimensions: 768} = Profile.current()
    assert Records.search("zzqq") == []
    assert [row.id] == ids(Records.search("native"))
    assert :ok = EmbedRecordsWorker.perform(%Styx.Job{})
    assert {replacement, 768} == stored(row)
    assert [row.id] == ids(Records.search("zzqq"))
  end

  test "a new native length reported by a query schedules compatible re-embedding" do
    row = remember!("old size")
    configure(&EmbeddingStub.plug/1)
    profile = select_model(register!("changed", "versioned:latest"))
    assert :ok = EmbedRecordsWorker.perform(%Styx.Job{})
    assert {profile.key, 2560} == stored(row)
    HTTP.Test.stub(EmbeddingStub, &EmbeddingStub.plug(&1, 768))
    assert Records.search("zzqq") == []
    assert [row.id] == ids(Records.search("old"))
    assert :ok = EmbedRecordsWorker.perform(%Styx.Job{})
    assert {profile.key, 768} == stored(row)
    assert [row.id] == ids(Records.search("zzqq"))
  end

  test "an in-flight response is discarded when the selected model changes" do
    row = remember!("late response")

    configure(fn request ->
      Application.put_env(:backplane_memory, :embed_model, "replacement")
      EmbeddingStub.plug(request, 768)
    end)

    assert :ok = EmbedRecordsWorker.perform(%Styx.Job{})
    assert {nil, nil} == stored(row)
    assert CircuitBreaker.state() == :closed
  end

  test "a late batch cannot overwrite a vector replaced by another worker" do
    row = remember!("parallel embedding")

    configure(fn request ->
      repo().update_all(Record,
        set: [embedding_key: "new-model", embedding: Pgvector.new([1.0, 0.5])]
      )

      EmbeddingStub.plug(request, 768)
    end)

    assert :ok = EmbedRecordsWorker.perform(%Styx.Job{})
    assert {"new-model", 2} == stored(row)
  end

  test "worker does nothing when unconfigured" do
    remember!("alpha")
    assert :ok = EmbedRecordsWorker.perform(%Styx.Job{args: %{}})
  end
end
