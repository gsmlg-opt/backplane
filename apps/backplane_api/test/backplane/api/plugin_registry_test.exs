defmodule Backplane.Api.PluginRegistryTest do
  use Backplane.Api.ConnCase, async: false
  alias Backplane.{Clients, Plugins}
  alias Backplane.HostAgent.AgentPlugins
  alias Backplane.PluginProtocol.{Archive, Client}
  @moduletag :tmp_dir

  defp files do
    {:ok, files} =
      Archive.read_directory(
        Path.expand("../../../../backplane_agent_runtime/examples/plugin", __DIR__)
      )

    files
  end

  test "publish, shared client download, installation and old release resolution", %{
    conn: conn,
    tmp_dir: dir
  } do
    {:ok, bytes} = Archive.pack(files())

    candidate =
      conn
      |> post("/plugin-protocol/v1/releases", %{archive_base64: Base.encode64(bytes)})
      |> json_response(201)

    assert candidate["manifest"]["name"] == "backplane-example"

    assert conn
           |> recycle()
           |> get("/plugin-protocol/v1/artifacts/" <> candidate["artifact_digest"])
           |> response(404)

    published =
      conn
      |> recycle()
      |> post("/plugin-protocol/v1/releases/" <> candidate["id"] <> "/publish", %{})
      |> json_response(200)

    assert published["published_at"]
    client = client()
    {:ok, %{"data" => [descriptor]}} = Client.catalog(client)
    assert descriptor["release_id"] == candidate["id"]
    {:ok, download} = Client.download(client, descriptor["artifact_digest"])
    assert download.files == files()
    {:ok, installed} = AgentPlugins.install(client, descriptor["plugin_id"], root: dir)
    assert installed.release_id == candidate["id"]

    assert File.read!(Path.join(installed.root, "skills/plugin-hello/references/marker.txt")) ==
             "BACKPLANE_PLUGIN_V1\n"

    etag = ~s("#{candidate["artifact_digest"]}")

    assert conn
           |> recycle()
           |> put_req_header("if-none-match", etag)
           |> get("/plugin-protocol/v1/artifacts/" <> candidate["artifact_digest"])
           |> response(304)

    next_files =
      Map.put(files(), "skills/plugin-hello/references/marker.txt", "BACKPLANE_PLUGIN_V2\n")

    {:ok, next} = Plugins.import_files(next_files)
    {:ok, _} = Plugins.publish_release(next.id)
    {:ok, latest} = Client.resolve(client, plugin_id: next.plugin_id)
    assert latest["release_id"] == next.id
    {:ok, old} = Client.resolve(client, plugin_id: next.plugin_id, release_id: candidate["id"])
    assert old["artifact_digest"] == candidate["artifact_digest"]
    assert AgentPlugins.status(next.plugin_id, root: dir) == {:ok, installed}
    {:ok, desired} = Plugins.set_desired("local:test", next.plugin_id, next.id, %{enabled: true})
    assert {:ok, [{id, {:ok, report}}]} = AgentPlugins.reconcile(client, root: dir)
    assert id == desired.id
    assert report["actual_release_id"] == next.id
    assert report["actual_enabled"]
    assert report["components"] == %{}
  end

  test "scope enforcement protects management, artifacts and per-client reports", %{conn: conn} do
    {:ok, release} = Plugins.import_files(files())
    {:ok, _} = Plugins.publish_release(release.id)

    {:ok, reader, token} =
      Clients.issue_client(%{name: "plugin-reader", scopes: ["plugin::read"]})

    {:ok, _other_client, other} = Clients.issue_client(%{name: "other", scopes: ["skill::read"]})

    {:ok, installer, install_token} =
      Clients.issue_client(%{name: "installer", scopes: ["plugin::read", "plugin::install"]})

    assert conn |> get("/plugin-protocol/v1/catalog") |> response(401)
    assert auth(conn, token) |> get("/plugin-protocol/v1/catalog") |> response(200)

    assert auth(conn, token)
           |> post("/plugin-protocol/v1/releases/" <> release.id <> "/publish", %{})
           |> response(403)

    assert auth(conn, other)
           |> get("/plugin-protocol/v1/artifacts/" <> release.artifact_digest)
           |> response(403)

    assert auth(conn, token) |> get("/plugin-protocol/v1/sources") |> response(403)

    assert auth(conn, install_token)
           |> post("/plugin-protocol/v1/sources/report/sync", %{})
           |> response(403)

    {:ok, owned} = Plugins.set_desired("client:" <> installer.id, release.plugin_id, release.id)
    {:ok, foreign} = Plugins.set_desired("client:" <> reader.id, release.plugin_id, release.id)

    assert auth(conn, install_token)
           |> get("/plugin-protocol/v1/installations")
           |> json_response(200)
           |> Map.get("data")
           |> Enum.map(& &1["id"]) == [owned.id]

    assert auth(conn, install_token)
           |> post("/plugin-protocol/v1/installations/" <> foreign.id <> "/report", %{
             actual_release_id: release.id,
             status: "installed"
           })
           |> response(403)

    reported =
      auth(conn, install_token)
      |> post(
        "/plugin-protocol/v1/installations/" <> owned.id <> "/report",
        %{actual_release_id: release.id, actual_enabled: true, status: "installed"}
      )
      |> json_response(200)

    assert reported["actual_release_id"] == release.id
    assert reported["actual_enabled"]
  end

  test "marketplace sources expose a single synchronization operation", %{conn: conn} do
    base = "/plugin-protocol/v1/sources"

    source =
      conn
      |> post(base, %{name: "test", kind: "marketplace", url: "invalid", priority: 20})
      |> json_response(201)

    assert source["kind"] == "marketplace"
    assert source["priority"] == 20
    refute Map.has_key?(source, "selected_plugins")
    refute Map.has_key?(source, "credential_name")
    path = base <> "/" <> source["id"]

    assert %{"priority" => 0} =
             conn |> recycle() |> patch(path, %{priority: 0}) |> json_response(200)

    assert conn |> recycle() |> patch(path, %{priority: -1}) |> response(422)

    attrs = %{
      sync_paused: true,
      repository_credentials: %{"https://example.org/org/lib.git" => "public-reference"}
    }

    assert %{"sync_paused" => true, "enabled" => true} =
             paused =
             conn |> recycle() |> patch(path, attrs) |> json_response(200)

    refute Map.has_key?(paused, "repository_credentials")

    assert %{"error" => %{"code" => "source_paused"}} =
             conn |> recycle() |> post(path <> "/sync", %{}) |> json_response(409)

    assert %{"sync_paused" => false} =
             conn |> recycle() |> patch(path, %{sync_paused: false}) |> json_response(200)

    assert conn |> recycle() |> post(path <> "/sync", %{}) |> json_response(422) ==
             %{"error" => %{"code" => "source_sync_failed"}}

    assert conn |> recycle() |> post(path <> "/discover", %{}) |> response(404)
    assert conn |> recycle() |> put(path <> "/selection", %{keys: []}) |> response(404)

    assert conn
           |> recycle()
           |> post(base <> "/" <> Ecto.UUID.generate() <> "/sync", %{})
           |> response(404)
  end

  test "malformed requests and modified client downloads fail without publishing", %{conn: conn} do
    assert conn |> get("/plugin-protocol/v1/resolve?plugin_id[]=bad") |> response(400)

    assert conn
           |> recycle()
           |> get("/plugin-protocol/v1/catalog?channel[]=stable")
           |> response(400)

    assert conn
           |> recycle()
           |> post("/plugin-protocol/v1/releases", %{archive_base64: "invalid"})
           |> response(422)

    {:ok, bytes} = Archive.pack(files())

    assert conn
           |> recycle()
           |> post("/plugin-protocol/v1/releases", %{
             archive_base64: Base.encode64(bytes),
             publisher: %{bad: true}
           })
           |> response(422)

    assert conn
           |> recycle()
           |> post("/plugin-protocol/v1/compose", %{manifest: %{}, skills: ["invalid"]})
           |> response(422)

    bad =
      Client.new(
        base_url: "http://registry.test",
        transport: fn _ -> {:ok, %{status: 200, body: "tampered"}} end
      )

    assert {:error, :digest_mismatch} = Client.download(bad, String.duplicate("a", 64))
    assert Plugins.list_plugins() == []
  end

  test "composition API snapshots MCP and resources and exposes candidate history", %{conn: conn} do
    source_files = files()
    manifest = Formata.JSON.decode!(source_files["plugin.json"])

    files =
      source_files
      |> Map.delete("plugin.json")
      |> Map.new(fn {path, bytes} -> {path, Base.encode64(bytes)} end)

    release =
      conn
      |> post("/plugin-protocol/v1/compose", %{
        manifest: manifest,
        skills: [],
        files_base64: files
      })
      |> json_response(201)

    history =
      conn
      |> recycle()
      |> get("/plugin-protocol/v1/plugins/" <> release["plugin_id"] <> "/releases")
      |> json_response(200)

    assert [%{"id" => id}] = history["data"]
    assert id == release["id"]

    assert [%{"name" => "backplane-example"}] =
             conn
             |> recycle()
             |> get("/plugin-protocol/v1/plugins")
             |> json_response(200)
             |> Map.get("data")

    assert {:ok, _} = Plugins.publish_release(id)
    {:ok, download} = Client.download(client(), release["artifact_digest"])
    assert download.package.mcp_servers["echo"]
    assert download.files["scripts/server.py"] == source_files["scripts/server.py"]
  end

  test "offline revocation is capability gated, independently scoped and acknowledged after deletion",
       %{conn: conn, tmp_dir: dir} do
    {:ok, source} = Plugins.create_source(%{name: "upstream", url: "https://example.org/plugins"})

    {:ok, release} =
      Plugins.import_files(files(), %{
        source_id: source.id,
        identity: "source:#{source.id}/managed"
      })

    {:ok, _} = Plugins.publish_release(release.id)
    scopes = ["plugin::read", "plugin::install"]
    {:ok, owner, token} = Clients.issue_client(%{name: "owner", scopes: scopes})
    {:ok, _, other} = Clients.issue_client(%{name: "other", scopes: scopes})
    {:ok, _, reader} = Clients.issue_client(%{name: "reader", scopes: ["plugin::read"]})
    target = "client:" <> owner.id
    {:ok, assignment} = Plugins.set_desired(target, release.plugin_id, release.id)

    endpoint =
      start_supervised!(
        {Gaoxy.HTTP, plug: {Backplane.Api.Endpoint, []}, ip: {127, 0, 0, 1}, port: 0}
      )

    %{local: {:ok, {_, port}}} = Gaoxy.info(endpoint, :http)

    client =
      Client.new(
        base_url: "http://127.0.0.1:#{port}",
        auth: token,
        transport: &Backplane.HostAgent.PluginPoller.fetch/1
      )

    assert {:ok, [{_, {:ok, %{"confirmed_generation" => 1}}}]} =
             AgentPlugins.reconcile(client, root: dir, target: target)

    {:ok, _, manager} = Clients.issue_client(%{name: "manager", scopes: ["plugin::manage"]})
    path = "/sources/" <> source.id
    assert {:error, {:http_status, 403}} = Client.request(client, :delete, path, %{revoke: true})
    assert {:ok, _} = Client.request(%{client | auth: manager}, :delete, path, %{revoke: true})
    refute Plugins.get_installation(assignment.id)
    assert {:error, {:http_status, 404}} = Client.download(client, release.artifact_digest)
    assert {:ok, legacy} = Client.request(client, :get, "/installations")
    refute Map.has_key?(legacy, "revocations")
    assert {:ok, %{"revocations" => []}} = Client.managed_installations(%{client | auth: other})

    assert {:ok, %{"data" => [], "revocations" => [retired]}} =
             Client.managed_installations(client)

    assert {:ok, %{"revocations" => [^retired]}} = Client.managed_installations(client)
    assert retired["assignment_id"] == assignment.id
    path = "/plugin-protocol/v1/revocations/#{assignment.id}/report"

    attrs =
      Map.merge(retired, %{
        "status" => "disabled",
        "actual_enabled" => false,
        "actual_release_id" => release.id
      })

    assert auth(conn, reader) |> post(path, attrs) |> response(403)
    assert auth(conn, other) |> post(path, attrs) |> response(403)
    assert auth(conn, token) |> post(path, %{attrs | "generation" => 1}) |> response(409)
    assert auth(conn, token) |> post(path, %{attrs | "actual_enabled" => true}) |> response(422)
    assert auth(conn, token) |> post("/marketplaces/team" <> path, attrs) |> response(404)

    guarded = %{
      client
      | transport: fn request ->
          refute request.url =~ "/resolve"
          refute request.url =~ "/artifacts/"
          client.transport.(request)
        end
    }

    assert {:ok, [{_, {:ok, %{"status" => "disabled"}}}]} =
             AgentPlugins.reconcile(guarded, root: dir, target: target)

    assert {:ok, %{enabled: false}} = AgentPlugins.status(release.plugin_id, root: dir)
    assert {:ok, %{"revocations" => []}} = Client.managed_installations(client)
    assert auth(conn, token) |> post(path, attrs) |> response(200)
  end

  test "old pending revocations cannot starve later pages and cursors retain target scope", %{
    conn: conn
  } do
    {:ok, owner, token} = Clients.issue_client(%{name: "paged", scopes: ["plugin::read"]})
    target = "client:" <> owner.id
    now = DateTime.utc_now()

    records =
      for _ <- 1..101 do
        %{
          id: Ecto.UUID.generate(),
          plugin_id: Ecto.UUID.generate(),
          generation: 2,
          target: target,
          inserted_at: now,
          updated_at: now
        }
      end

    foreign = %{hd(records) | id: Ecto.UUID.generate(), target: "client:other"}
    Backplane.Repo.insert_all(Plugins.Revocation, [foreign | records])
    client = %{client() | auth: token}
    path = "/plugin-protocol/v1/installations"

    page =
      auth(conn, token)
      |> put_req_header("x-backplane-capabilities", "managed-installations-v1")
      |> get(path)
      |> json_response(200)

    assert length(page["revocations"]) == 100
    assert is_binary(page["next_revocation_cursor"])
    assert {:ok, %{"revocations" => received}} = Client.managed_installations(client)
    assert Enum.map(received, & &1["id"]) == Enum.sort(Enum.map(records, & &1.id))
    assert length(Plugins.Installations.pending(target)) == 101

    assert auth(conn, token)
           |> put_req_header("x-backplane-capabilities", "managed-installations-v1")
           |> put_req_header("x-backplane-revocation-cursor", "invalid")
           |> get(path)
           |> response(400)
  end

  test "offline retirement followed by a disabled replacement disables the old local copy first",
       %{tmp_dir: dir} do
    {:ok, owner, token} =
      Clients.issue_client(%{name: "returning", scopes: ["plugin::read", "plugin::install"]})

    target = "client:" <> owner.id
    client = %{client() | auth: token}
    {:ok, r} = Plugins.import_files(files())
    {:ok, _} = Plugins.publish_release(r.id)
    {:ok, original} = Plugins.set_desired(target, r.plugin_id, r.id)
    assert {:ok, _} = AgentPlugins.reconcile(client, root: dir, target: target)
    assert {:ok, %{enabled: true}} = AgentPlugins.status(r.plugin_id, root: dir)
    {:ok, _} = Plugins.Installations.revoke(original.id, original.generation)
    {:ok, replacement} = Plugins.set_desired(target, r.plugin_id, r.id, %{enabled: false})
    refute replacement.id == original.id

    guarded = %{
      client
      | transport: fn request ->
          refute request.url =~ "/resolve"
          refute request.url =~ "/artifacts/"
          client.transport.(request)
        end
    }

    assert {:ok,
            [
              {old, {:ok, %{"status" => "disabled"}}},
              {new, {:ok, %{"confirmed_generation" => 1}}}
            ]} =
             AgentPlugins.reconcile(guarded, root: dir, target: target)

    assert old == original.id
    assert new == replacement.id

    assert {:ok, %{enabled: false, assignment: %{"assignment_id" => ^new}}} =
             AgentPlugins.status(r.plugin_id, root: dir)

    assert [] = Plugins.Installations.pending(target)
  end

  defp client do
    Client.new(
      base_url: "http://registry.test",
      transport: fn request ->
        uri = URI.parse(request.url)
        path = uri.path <> if(uri.query, do: "?" <> uri.query, else: "")
        conn = Plug.Test.conn(request.method, path, request.body || "")

        conn =
          Enum.reduce(request.headers, conn, fn {key, value}, acc ->
            Plug.Conn.put_req_header(acc, key, value)
          end)

        conn = Backplane.Api.Endpoint.call(conn, Backplane.Api.Endpoint.init([]))
        {:ok, %{status: conn.status, body: conn.resp_body}}
      end
    )
  end

  defp auth(conn, token),
    do: conn |> recycle() |> put_req_header("authorization", "Bearer " <> token)
end
