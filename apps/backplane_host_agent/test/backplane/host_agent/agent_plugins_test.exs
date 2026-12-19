defmodule Backplane.HostAgent.AgentPluginsTest do
  use ExUnit.Case, async: false
  alias Backplane.HostAgent.AgentPlugins
  alias Backplane.PluginProtocol.Archive
  @moduletag :tmp_dir

  defp archive(marker) do
    {:ok, files} =
      Archive.read_directory(
        Path.expand("../../../../backplane_agent_runtime/examples/plugin", __DIR__)
      )

    files = Map.put(files, "skills/plugin-hello/references/marker.txt", marker)
    {:ok, bytes} = Archive.pack(files)

    {%{
       plugin_id: "plugin-one",
       release_id: "release-" <> marker,
       artifact_digest: Archive.digest(bytes)
     }, bytes}
  end

  test "upgrades preserve old releases/data and rollback selects exact cached content", %{
    tmp_dir: dir
  } do
    {first, one} = archive("one")
    {:ok, installed} = AgentPlugins.install_archive(first, one, root: dir)
    File.write!(Path.join(installed.data_dir, "database"), "keep")
    {:ok, installed} = AgentPlugins.set_enabled(first.plugin_id, true, root: dir)
    assert installed.enabled
    {second, two} = archive("two")
    {:ok, next} = AgentPlugins.install_archive(second, two, root: dir)

    assert File.read!(Path.join(installed.root, "skills/plugin-hello/references/marker.txt")) ==
             "one"

    assert File.read!(Path.join(next.root, "skills/plugin-hello/references/marker.txt")) == "two"
    assert File.read!(Path.join(next.data_dir, "database")) == "keep"
    assert next.enabled
    {:ok, restored} = AgentPlugins.rollback(first.plugin_id, first.release_id, root: dir)
    assert restored.release_id == first.release_id
    assert restored.root == installed.root
    assert restored.data_dir == next.data_dir
  end

  test "failed preparation keeps previous installation and rejects modified caches", %{
    tmp_dir: dir
  } do
    {first, bytes} = archive("one")
    {:ok, installed} = AgentPlugins.install_archive(first, bytes, root: dir)

    assert {:error, :invalid_release_or_digest} =
             AgentPlugins.install_archive(first, bytes <> "broken", root: dir)

    assert {:ok, %{release_id: release_id}} = AgentPlugins.status(first.plugin_id, root: dir)
    assert release_id == first.release_id

    File.write!(
      Path.join(installed.root, "skills/plugin-hello/references/marker.txt"),
      "tampered"
    )

    assert {:error, :cached_release_corrupt} =
             AgentPlugins.install_archive(first, bytes, root: dir)
  end

  test "installer rejects symlink ancestors and exports all content for native Codex", %{
    tmp_dir: dir
  } do
    {descriptor, bytes} = archive("one")
    real = Path.join(dir, "real")
    File.mkdir_p!(real)
    link = Path.join(dir, "link")
    File.ln_s!(real, link)

    assert {:error, :unsafe_install_directory} =
             AgentPlugins.install_archive(descriptor, bytes, root: link)

    {:ok, installed} = AgentPlugins.install_archive(descriptor, bytes, root: real)
    destination = Path.join(dir, "marketplace")

    {:ok, ^destination} =
      AgentPlugins.export_codex(destination, [descriptor.plugin_id], root: real)

    config =
      Formata.JSON.decode!(File.read!(Path.join(destination, ".agents/plugins/marketplace.json")))

    [%{"source" => %{"source" => "local", "path" => path}}] = config["plugins"]

    assert File.read!(Path.join([destination, path, "skills/plugin-hello/references/marker.txt"])) ==
             "one"

    assert File.read!(Path.join([destination, path, "scripts/server.py"])) ==
             File.read!(Path.join(installed.root, "scripts/server.py"))

    assert {:error, :destination_exists} =
             AgentPlugins.export_codex(destination, [descriptor.plugin_id], root: real)

    assert hd(config["plugins"])["name"] == "backplane-example"

    {:ok, _} =
      AgentPlugins.install_archive(%{descriptor | plugin_id: "different-publisher"}, bytes,
        root: real
      )

    assert {:error, :duplicate_codex_plugin_name} =
             AgentPlugins.export_codex(
               Path.join(dir, "duplicates"),
               [descriptor.plugin_id, "different-publisher"],
               root: real
             )

    File.write!(Path.join(installed.root, "scripts/server.py"), "changed")

    assert {:error, :installed_content_changed} =
             AgentPlugins.export_codex(Path.join(dir, "tampered"), [descriptor.plugin_id],
               root: real
             )
  end

  test "cached release ancestors and enable operations reject symlinks", %{tmp_dir: dir} do
    {descriptor, bytes} = archive("one")
    base = Path.join(dir, "base")
    {:ok, installed} = AgentPlugins.install_archive(descriptor, bytes, root: base)
    alias_path = Path.join(dir, "alias")
    File.ln_s!(base, alias_path)

    assert {:error, :unsafe_install_directory} =
             AgentPlugins.set_enabled(descriptor.plugin_id, true, root: alias_path)

    cached = Path.dirname(installed.root)
    moved = Path.join(dir, "moved-release")
    File.rename!(cached, moved)
    File.ln_s!(moved, cached)

    assert {:error, :unsafe_install_directory} =
             AgentPlugins.install_archive(descriptor, bytes, root: base)
  end

  defp assignment(descriptor, id \\ "assignment-1") do
    %{
      "id" => id,
      "assignment_id" => id,
      "target" => "client:test",
      "plugin_id" => descriptor.plugin_id,
      "desired_release_id" => descriptor.release_id,
      "generation" => 1,
      "enabled" => true
    }
  end

  defp managed_client(descriptor, bytes, desired, revocations \\ []) do
    parent = self()

    Backplane.PluginProtocol.Client.new(
      base_url: "https://registry.test",
      transport: fn request ->
        path = URI.parse(request.url).path
        send(parent, {:request, path})

        body =
          case path do
            "/plugin-protocol/v1/installations" ->
              assert {"x-backplane-capabilities", "managed-installations-v1"} in request.headers
              %{"data" => desired, "revocations" => revocations}

            "/plugin-protocol/v1/resolve" ->
              Formata.JSON.encode!(descriptor)

            "/plugin-protocol/v1/artifacts/" <> _ ->
              bytes

            _ ->
              Formata.JSON.decode!(request.body)
          end

        {:ok, %{status: 200, body: body}}
      end
    )
  end

  test "verified local content is reused, failed preparation preserves data and disables never download",
       %{tmp_dir: dir} do
    {one, bytes} = archive("one")
    {two, _} = archive("two")
    item = assignment(one)
    client = managed_client(one, bytes, [item])

    assert {:ok, [{_, {:ok, %{"status" => "installed", "generation" => 1}}}]} =
             AgentPlugins.reconcile(client, root: dir)

    assert_receive {:request, "/plugin-protocol/v1/artifacts/" <> _}

    {:ok, installed} = AgentPlugins.status(one.plugin_id, root: dir)
    File.write!(Path.join(installed.data_dir, "user"), "keep")
    assert {:ok, _} = AgentPlugins.reconcile(client, root: dir)
    refute_received {:request, "/plugin-protocol/v1/artifacts/" <> _}

    upgrade = %{item | "desired_release_id" => two.release_id, "generation" => 2}
    broken = managed_client(two, "bad", [upgrade])

    assert {:ok, [{_, {:ok, %{"status" => "failed"}}}]} =
             AgentPlugins.reconcile(broken, root: dir)

    assert_receive {:request, "/plugin-protocol/v1/artifacts/" <> _}
    assert {:ok, ^installed} = AgentPlugins.status(one.plugin_id, root: dir)
    for _ <- 1..3, do: assert_received({:request, "/plugin-protocol/v1/resolve"})

    disable = managed_client(nil, nil, [%{upgrade | "enabled" => false, "generation" => 3}])

    assert {:ok, [{_, {:ok, %{"status" => "disabled", "actual_release_id" => "release-one"}}}]} =
             AgentPlugins.reconcile(disable, root: dir)

    assert {:ok, [{_, {:ok, %{"status" => "absent", "actual_release_id" => nil}}}]} =
             AgentPlugins.reconcile(disable, root: Path.join(dir, "empty"))

    refute_received {:request, "/plugin-protocol/v1/resolve"}
    refute_received {:request, "/plugin-protocol/v1/artifacts/" <> _}
    assert {:ok, %{enabled: false}} = AgentPlugins.status(one.plugin_id, root: dir)
    assert File.read!(Path.join(installed.data_dir, "user")) == "keep"
  end

  test "revocation must match the current local assignment and authenticated target", %{
    tmp_dir: dir
  } do
    {one, bytes} = archive("one")
    current = assignment(one, "new")
    client = managed_client(one, bytes, [current])

    assert {:error, :invalid_assignment} =
             AgentPlugins.reconcile(client, root: dir, target: "client:other")

    assert {:ok, _} = AgentPlugins.reconcile(client, root: dir, target: "client:test")
    old = %{assignment(one) | "generation" => 3}
    stale = managed_client(nil, nil, [], [old])

    assert {:ok, [{_, {:error, :unrelated_installation}}]} =
             AgentPlugins.reconcile(stale, root: dir)

    assert {:ok, %{enabled: true}} = AgentPlugins.status(one.plugin_id, root: dir)
    refute_received {:request, "/plugin-protocol/v1/revocations/" <> _}
  end

  test "supervised polling requires configuration and retries after disconnection", %{
    tmp_dir: dir
  } do
    token_env = "BACKPLANE_TEST_MANAGED_PLUGIN_TOKEN"
    System.put_env(token_env, "test-only")
    on_exit(fn -> System.delete_env(token_env) end)
    parent = self()
    {one, _} = archive("one")
    item = %{assignment(one) | "enabled" => false}

    transport = fn request ->
      send(parent, {:poll, request})

      cond do
        is_nil(Process.put(:online, true)) -> {:error, :offline}
        request.method == :get -> {:ok, %{status: 200, body: %{"data" => [item]}}}
        true -> {:ok, %{status: 200, body: request.body}}
      end
    end

    pid =
      start_supervised!(
        {Backplane.HostAgent.PluginPoller,
         base_url: "https://registry.test",
         root: dir,
         client_id: "test",
         token_env: token_env,
         transport: transport}
      )

    assert_receive {:poll, %{method: :get, headers: headers}}
    assert {"authorization", "Bearer test-only"} in headers
    send(pid, :poll)
    assert_receive {:poll, %{method: :get}}
    assert_receive {:poll, %{method: :post, body: body}}, 2_000
    assert Formata.JSON.decode!(body)["status"] == "absent"
  end
end
