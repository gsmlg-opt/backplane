defmodule Backplane.HostAgent.InstallerTest do
  use ExUnit.Case, async: true

  alias Backplane.HostAgent.Installer

  @tag :tmp_dir
  test "installs validated extracted skill into existing target root", %{tmp_dir: tmp_dir} do
    source = skill_source(tmp_dir, "repo-review", "# Repo Review")
    target = Path.join(tmp_dir, "target")
    File.mkdir_p!(target)

    skill = %{"slug" => "repo-review", "targets" => ["agents"]}
    targets = [%{name: "agents", path: target, enabled: true}]

    assert {:ok, ["agents"]} = Installer.install_extracted(source, skill, targets)
    assert File.read!(Path.join([target, "repo-review", "SKILL.md"])) == "# Repo Review"
  end

  @tag :tmp_dir
  test "fetches bundle chunks, verifies, extracts and installs assigned archive", %{
    tmp_dir: tmp_dir
  } do
    archive = skill_archive(tmp_dir, "repo-review", "# Repo Review")
    checksum = "sha256:" <> sha256_file(archive)
    target = Path.join(tmp_dir, "target")
    work_dir = Path.join(tmp_dir, "work")
    File.mkdir_p!(target)

    skill = %{
      "slug" => "repo-review",
      "checksum" => checksum,
      "targets" => ["agents"],
      "bundle" => %{"transport" => "websocket", "event" => "get_skill_bundle"}
    }

    config = %{
      work_dir: work_dir,
      targets: [%{name: "agents", path: target, enabled: true}],
      bundle_fun: bundle_fun_for(archive),
      bundle_chunk_size: 8
    }

    assert {:ok, ["agents"]} = Installer.install(skill, config)
    assert File.read!(Path.join([target, "repo-review", "SKILL.md"])) == "# Repo Review"
    assert File.ls!(work_dir) == []
  end

  @tag :tmp_dir
  test "v2 validates every raw archive chunk before replacing a skill", %{tmp_dir: tmp_dir} do
    bytes = <<0, 255, 131, 80>> <> :crypto.strong_rand_bytes(70_000)

    archive =
      skill_archive_from_entries(tmp_dir, "raw", [
        {"repo-review/SKILL.md", "# Raw"},
        {"repo-review/asset", bytes}
      ])

    archive_bytes = File.read!(archive)
    target = Path.join(tmp_dir, "target")
    skill = archive_skill(archive)
    chunks = chunk_binary(archive_bytes, 49_152)
    assert [first, _last] = chunks
    assert byte_size(first) == 49_152

    config =
      Map.merge(archive_config(tmp_dir, target, archive), %{
        skill_bundle_protocol: "skill_bundle.v2"
      })

    download = fn _skill, _bundle, index, size ->
      {:ok,
       %{
         "chunk_index" => index,
         "chunk_count" => length(chunks),
         "chunk_size" => size,
         "checksum" => skill["checksum"],
         "protocol" => "skill_bundle.v2",
         "encoding" => "binary",
         "data" => Enum.fetch!(chunks, index)
       }}
    end

    assert {:ok, ["agents"]} = Installer.install(skill, %{config | bundle_fun: download})
    installed = Path.join([target, "repo-review", "asset"])
    assert File.read!(installed) == bytes
    File.write!(installed, "already installed")

    for {change, reason} <- [
          {%{"protocol" => "skill_bundle.v1"}, :invalid_bundle_chunk},
          {%{"encoding" => "base64"}, :invalid_bundle_chunk},
          {%{"chunk_index" => 0}, :invalid_bundle_chunk},
          {%{"chunk_count" => 7}, :invalid_bundle_chunk},
          {%{"chunk_size" => 49_153}, :invalid_bundle_chunk},
          {%{"checksum" => "another revision"}, :invalid_bundle_chunk},
          {%{"data" => ""}, :invalid_bundle_chunk},
          {%{"data" => :binary.copy("x", 49_153)}, :invalid_bundle_chunk},
          {%{"data" => <<0, 255>>}, :checksum_mismatch}
        ] do
      bad = fn skill, bundle, index, size ->
        {:ok, chunk} = download.(skill, bundle, index, size)
        {:ok, if(index == 1, do: Map.merge(chunk, change), else: chunk)}
      end

      assert {:error, ^reason} = Installer.install(skill, %{config | bundle_fun: bad})
      assert File.read!(installed) == "already installed"
    end

    config = Map.put(config, :bundle_chunk_size, 49_153)

    assert {:error, :invalid_bundle_chunk} =
             Installer.install(skill, %{
               config
               | bundle_fun: fn _, _, _, _ -> flunk("read oversized chunk") end
             })
  end

  @tag :tmp_dir
  test "creates the deployment root and preserves a manual skill at the same path", %{
    tmp_dir: tmp_dir
  } do
    archive =
      skill_archive_from_entries(tmp_dir, "repo-review", [
        {"repo-review/SKILL.md", "# Repo Review"},
        {"repo-review/examples/SKILL.md", "# Example"}
      ])

    skill = archive_skill(archive)
    root = Path.join(tmp_dir, "custom/skills")
    config = Map.put(archive_config(tmp_dir, root, archive), :host_id, "host-1")
    skill_dir = Path.join(root, "repo-review")

    assert Installer.repair_needed?(skill, config)
    assert {:ok, ["agents"]} = Installer.install(skill, config)
    assert File.read!(Path.join(skill_dir, "examples/SKILL.md")) == "# Example"
    refute Installer.repair_needed?(skill, config)
    assert {:ok, ["agents"]} = Installer.install(skill, config)
    assert {:ok, ["agents"]} = Installer.remove(skill, config)
    refute File.exists?(skill_dir)

    File.mkdir_p!(skill_dir)
    File.write!(Path.join(skill_dir, "SKILL.md"), "# Local skill")
    assert {:error, {:local_skill_conflict, ^skill_dir}} = Installer.install(skill, config)
    assert {:ok, ["agents"]} = Installer.remove(skill, config)
    assert File.read!(Path.join(skill_dir, "SKILL.md")) == "# Local skill"
  end

  @tag :tmp_dir
  test "downloads an HTTP archive with the host token and installs it", %{tmp_dir: tmp_dir} do
    archive = skill_archive(tmp_dir, "repo-review", "# Repo Review")
    archive_bytes = File.read!(archive)
    target = Path.join(tmp_dir, "target")
    File.mkdir_p!(target)

    HTTP.Test.stub(InstallerDownload, fn request ->
      assert request.method == :get
      assert request.url.path == "/skills/repo-review/archive"
      assert HTTP.Headers.get(request.headers, "x-backplane-host-token") == "host-token"
      HTTP.Test.response(200, archive_bytes, [{"content-type", "application/gzip"}])
    end)

    skill = %{
      "slug" => "repo-review",
      "checksum" => "sha256:" <> sha256_file(archive),
      "targets" => ["agents"],
      "download_url" => "/skills/repo-review/archive"
    }

    config = %{
      work_dir: Path.join(tmp_dir, "work"),
      targets: [%{name: "agents", path: target, enabled: true}],
      hub_url: "http://hub.test",
      token: "host-token",
      http_options: [adapter: {HTTP.Test, InstallerDownload}]
    }

    assert {:ok, ["agents"]} = Installer.install(skill, config)
    assert File.read!(Path.join([target, "repo-review", "SKILL.md"])) == "# Repo Review"

    HTTP.Test.stub(InstallerDownload, fn _request -> HTTP.Test.text("missing", 404) end)

    assert {:error, {:download_failed, 404}} = Installer.install(skill, config)
  end

  @tag :tmp_dir
  test "bundle limits apply to the whole transfer and cleanup survives a killed installer", %{
    tmp_dir: tmp
  } do
    archive = skill_archive(tmp, "repo-review", "# Skill")
    skill = archive_skill(archive)
    config = archive_config(tmp, Path.join(tmp, "target"), archive)

    assert {:error, :bundle_too_large} =
             Installer.install(
               skill,
               Map.merge(config, %{bundle_chunk_size: 8, bundle_byte_limit: 10})
             )

    assert File.ls!(config.work_dir) == []

    huge = fn _, _, _, _ -> {:ok, %{"chunk_count" => 100_000_000}} end
    assert {:error, :bundle_too_large} = Installer.install(skill, %{config | bundle_fun: huge})

    blocked = fn _, _, _, _ -> Process.sleep(:infinity) end

    assert {:error, :bundle_timeout} =
             Installer.install(
               skill,
               Map.merge(config, %{bundle_timeout_ms: 50, bundle_fun: blocked})
             )

    assert File.ls!(config.work_dir) == []

    parent = self()

    wait = fn _, _, _, _ ->
      send(parent, :downloading)
      Process.sleep(:infinity)
    end

    pid = spawn(fn -> Installer.install(skill, %{config | bundle_fun: wait}) end)
    assert_receive :downloading, 2_000
    assert [_] = File.ls!(config.work_dir)
    Process.exit(pid, :kill)

    assert Enum.any?(1..100, fn _ ->
             Process.sleep(10)
             File.ls!(config.work_dir) == []
           end)
  end

  @tag :tmp_dir
  test "does not install archive with mismatched checksum", %{tmp_dir: tmp_dir} do
    archive = skill_archive(tmp_dir, "repo-review", "# Repo Review")
    target = Path.join(tmp_dir, "target")
    File.mkdir_p!(target)

    skill = %{
      "slug" => "repo-review",
      "checksum" => "sha256:" <> String.duplicate("0", 64),
      "targets" => ["agents"],
      "bundle" => %{"transport" => "websocket", "event" => "get_skill_bundle"}
    }

    config = archive_config(tmp_dir, target, archive)

    assert {:error, :checksum_mismatch} = Installer.install(skill, config)
    refute File.exists?(Path.join([target, "repo-review"]))
  end

  @tag :tmp_dir
  test "rejects archive entries that escape the skill root", %{tmp_dir: tmp_dir} do
    archive =
      skill_archive_from_entries(tmp_dir, "traversal", [
        {"repo-review/SKILL.md", "# Repo Review"},
        {"../outside.txt", "outside"}
      ])

    target = Path.join(tmp_dir, "target")
    File.mkdir_p!(target)

    assert {:error, {:unsafe_path, "../outside.txt"}} =
             Installer.install(archive_skill(archive), archive_config(tmp_dir, target, archive))

    refute File.exists?(Path.join(tmp_dir, "outside.txt"))
    refute File.exists?(Path.join([target, "repo-review"]))
  end

  @tag :tmp_dir
  test "rejects archive with multiple skill roots", %{tmp_dir: tmp_dir} do
    archive =
      skill_archive_from_entries(tmp_dir, "ambiguous", [
        {"repo-review/SKILL.md", "# Repo Review"},
        {"other-skill/SKILL.md", "# Other Skill"}
      ])

    target = Path.join(tmp_dir, "target")
    File.mkdir_p!(target)

    assert {:error, :ambiguous_skill_md} =
             Installer.install(archive_skill(archive), archive_config(tmp_dir, target, archive))

    assert File.ls!(target) == []
  end

  @tag :tmp_dir
  test "rejects archive without a skill definition", %{tmp_dir: tmp_dir} do
    archive =
      skill_archive_from_entries(tmp_dir, "missing-skill-md", [{"repo-review/README.md", "docs"}])

    target = Path.join(tmp_dir, "target")
    File.mkdir_p!(target)

    assert {:error, :missing_skill_md} =
             Installer.install(archive_skill(archive), archive_config(tmp_dir, target, archive))

    assert File.ls!(target) == []
  end

  @tag :tmp_dir
  test "reports target missing when target is not configured", %{tmp_dir: tmp_dir} do
    source = skill_source(tmp_dir, "repo-review", "# Repo Review")
    target = Path.join(tmp_dir, "target")
    File.mkdir_p!(target)

    skill = %{"slug" => "repo-review", "targets" => ["agents"]}
    targets = [%{name: "codex", path: target, enabled: true}]

    assert {:error, {:target_missing, "agents"}} =
             Installer.install_extracted(source, skill, targets)
  end

  @tag :tmp_dir
  test "reports target missing when target root is missing", %{tmp_dir: tmp_dir} do
    source = skill_source(tmp_dir, "repo-review", "# Repo Review")

    skill = %{"slug" => "repo-review", "targets" => ["agents"]}
    targets = [%{name: "agents", path: Path.join(tmp_dir, "missing"), enabled: true}]

    assert {:error, {:target_missing, "agents"}} =
             Installer.install_extracted(source, skill, targets)
  end

  @tag :tmp_dir
  test "preflights all target roots before installing any target", %{tmp_dir: tmp_dir} do
    source = skill_source(tmp_dir, "repo-review", "# Repo Review")
    agents = Path.join(tmp_dir, "agents")
    File.mkdir_p!(agents)

    skill = %{"slug" => "repo-review", "targets" => ["agents", "codex"]}

    targets = [
      %{name: "agents", path: agents, enabled: true},
      %{name: "codex", path: Path.join(tmp_dir, "missing-codex"), enabled: true}
    ]

    assert {:error, {:target_missing, "codex"}} =
             Installer.install_extracted(source, skill, targets)

    refute File.exists?(Path.join([agents, "repo-review"]))
  end

  @tag :tmp_dir
  test "skips disabled configured target", %{tmp_dir: tmp_dir} do
    source = skill_source(tmp_dir, "repo-review", "# Repo Review")
    target = Path.join(tmp_dir, "target")
    File.mkdir_p!(target)

    skill = %{"slug" => "repo-review", "targets" => ["agents"]}
    targets = [%{name: "agents", path: target, enabled: false}]

    assert {:ok, []} = Installer.install_extracted(source, skill, targets)
    refute File.exists?(Path.join([target, "repo-review"]))
  end

  @tag :tmp_dir
  test "replaces existing install with valid source", %{tmp_dir: tmp_dir} do
    source = skill_source(tmp_dir, "repo-review", "# New Repo Review")
    target = Path.join(tmp_dir, "target")
    existing = Path.join([target, "repo-review"])
    File.mkdir_p!(existing)
    File.write!(Path.join(existing, "SKILL.md"), "# Old Repo Review")
    File.write!(Path.join(existing, "old.txt"), "stale")

    skill = %{"slug" => "repo-review", "targets" => ["agents"]}
    targets = [%{name: "agents", path: target, enabled: true}]

    assert {:ok, ["agents"]} = Installer.install_extracted(source, skill, targets)
    assert File.read!(Path.join(existing, "SKILL.md")) == "# New Repo Review"
    refute File.exists?(Path.join(existing, "old.txt"))
    refute File.exists?(existing <> ".backplane-backup")
  end

  @tag :tmp_dir
  test "does not delete sibling path that looks like an old backup", %{tmp_dir: tmp_dir} do
    source = skill_source(tmp_dir, "repo-review", "# New Repo Review")
    target = Path.join(tmp_dir, "target")
    existing = Path.join([target, "repo-review"])
    sibling = existing <> ".backplane-backup"

    File.mkdir_p!(existing)
    File.write!(Path.join(existing, "SKILL.md"), "# Old Repo Review")
    File.mkdir_p!(sibling)
    File.write!(Path.join(sibling, "SKILL.md"), "# Manual Sibling")

    skill = %{"slug" => "repo-review", "targets" => ["agents"]}
    targets = [%{name: "agents", path: target, enabled: true}]

    assert {:ok, ["agents"]} = Installer.install_extracted(source, skill, targets)
    assert File.read!(Path.join(existing, "SKILL.md")) == "# New Repo Review"
    assert File.read!(Path.join(sibling, "SKILL.md")) == "# Manual Sibling"
  end

  @tag :tmp_dir
  test "rejects traversal slug before touching target root", %{tmp_dir: tmp_dir} do
    source = skill_source(tmp_dir, "repo-review", "# Repo Review")
    target = Path.join(tmp_dir, "target")
    File.mkdir_p!(target)

    skill = %{"slug" => "../outside", "targets" => ["agents"]}
    targets = [%{name: "agents", path: target, enabled: true}]

    assert {:error, {:invalid_slug, "../outside"}} =
             Installer.install_extracted(source, skill, targets)

    refute File.exists?(Path.join(tmp_dir, "outside"))
    assert File.ls!(target) == []
  end

  @tag :tmp_dir
  test "rejects non canonical slug before touching target root", %{tmp_dir: tmp_dir} do
    source = skill_source(tmp_dir, "repo-review", "# Repo Review")
    target = Path.join(tmp_dir, "target")
    File.mkdir_p!(target)

    skill = %{"slug" => "repo_review.backplane-backup", "targets" => ["agents"]}
    targets = [%{name: "agents", path: target, enabled: true}]

    assert {:error, {:invalid_slug, "repo_review.backplane-backup"}} =
             Installer.install_extracted(source, skill, targets)

    assert File.ls!(target) == []
  end

  defp skill_source(tmp_dir, slug, skill_md) do
    source = Path.join([tmp_dir, "source", slug])

    File.mkdir_p!(source)
    File.write!(Path.join(source, "SKILL.md"), skill_md)

    source
  end

  defp skill_archive(tmp_dir, slug, skill_md) do
    skill_archive_from_entries(tmp_dir, slug, [{"#{slug}/SKILL.md", skill_md}])
  end

  defp skill_archive_from_entries(tmp_dir, name, entries) do
    archive = Path.join(tmp_dir, "#{name}.tar.gz")

    tar_entries =
      Enum.map(entries, fn {path, content} ->
        {String.to_charlist(path), IO.iodata_to_binary(content)}
      end)

    :ok = :erl_tar.create(String.to_charlist(archive), tar_entries, [:compressed])
    archive
  end

  defp archive_skill(archive) do
    %{
      "slug" => "repo-review",
      "checksum" => "sha256:" <> sha256_file(archive),
      "targets" => ["agents"],
      "bundle" => %{"transport" => "websocket", "event" => "get_skill_bundle"}
    }
  end

  defp archive_config(tmp_dir, target, archive) do
    %{
      work_dir: Path.join(tmp_dir, "work"),
      targets: [%{name: "agents", path: target, enabled: true}],
      bundle_fun: bundle_fun_for(archive)
    }
  end

  defp bundle_fun_for(archive) do
    fn skill, bundle, chunk_index, chunk_size ->
      assert skill["slug"] == "repo-review"
      assert bundle["event"] == "get_skill_bundle"
      bundle_chunk(archive, chunk_index, chunk_size)
    end
  end

  defp bundle_chunk(archive, chunk_index, chunk_size) do
    archive_bytes = File.read!(archive)
    chunks = archive_bytes |> chunk_binary(chunk_size)

    case Enum.at(chunks, chunk_index) do
      nil ->
        {:error, :chunk_not_found}

      chunk ->
        {:ok,
         %{
           "chunk_index" => chunk_index,
           "chunk_count" => length(chunks),
           "encoding" => "base64",
           "data" => Base.encode64(chunk)
         }}
    end
  end

  defp chunk_binary(binary, chunk_size), do: chunk_binary(binary, chunk_size, [])

  defp chunk_binary(<<>>, _chunk_size, []), do: [<<>>]
  defp chunk_binary(<<>>, _chunk_size, chunks), do: Enum.reverse(chunks)

  defp chunk_binary(binary, chunk_size, chunks) do
    size = min(byte_size(binary), chunk_size)
    <<chunk::binary-size(size), rest::binary>> = binary
    chunk_binary(rest, chunk_size, [chunk | chunks])
  end

  defp sha256_file(path) do
    path
    |> File.stream!([], 2048)
    |> Enum.reduce(:crypto.hash_init(:sha256), fn chunk, context ->
      :crypto.hash_update(context, chunk)
    end)
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end
end
