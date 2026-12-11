defmodule Backplane.HostAgent.ConfigFileTest do
  use ExUnit.Case, async: true

  alias Backplane.HostAgent.{Config, ConfigFile}

  @moduletag :tmp_dir
  @token "bha_config_file_fixture_credential"
  @yaml """
  # Keep this operator comment
  agent:
    host_id: host-one
    machine_name: first-name
    manifest_path: /tmp/host-manifest.json
    work_dir: /tmp/host-work
    hub_url: https://hub.example/
    token: #{@token} # issued by the hub
  custom: {future_field: true}
  """
  @toml """
  # Keep this operator comment
  [agent]
  host_id = 'host-one'
  machine_name = 'first-name'
  manifest_path = '/tmp/host-manifest.json'
  work_dir = '/tmp/host-work'
  hub_url = 'https://hub.example/'
  token = '#{@token}' # issued by the hub
  [custom]
  future_field = true
  """

  for {format, bytes, mode} <- [{"yaml", @yaml, 0o600}, {"toml", @toml, 0o640}] do
    test "reads, validates and saves #{format} with original formatting and token", %{
      tmp_dir: dir
    } do
      bytes = unquote(bytes)
      source = fixture(dir, unquote(format), bytes)
      File.chmod!(source.path, unquote(mode))
      original = File.stat!(source.path)
      assert {:ok, %{source_path: path, hub_url: hub_url}} = Config.load(source.path)
      assert path == source.path and hub_url == source.hub_url

      assert {:ok, %{"format" => unquote(format), "path" => ^path} = before} =
               ConfigFile.read(source)

      refute inspect(before) =~ @token
      assert before["content"] =~ "# Keep this operator comment"
      edited = String.replace(before["content"], "first-name", "second-name")
      assert {:ok, after_save} = ConfigFile.write(source, before["revision"], edited)
      assert after_save["revision"] != before["revision"]
      assert after_save["content"] == edited
      assert ConfigFile.read(source) == {:ok, after_save}
      assert File.read!(path) == String.replace(bytes, "first-name", "second-name")
      saved = File.stat!(path)
      assert {saved.mode, saved.uid, saved.gid} == {original.mode, original.uid, original.gid}
    end
  end

  test "rejects stale edits, invalid syntax and invalid agent settings without replacing the file",
       %{tmp_dir: dir} do
    source = fixture(dir)
    {:ok, %{"revision" => revision, "content" => content}} = ConfigFile.read(source)

    for edited <- [
          content <> "bad: [",
          String.replace(content, "  machine_name:", "  wire_format: unknown\n  machine_name:"),
          content <> "cdp: {port: 99999}",
          String.replace(content, "machine_name: first-name", "machine_name: []"),
          String.replace(content, "manifest_path: /tmp/host-manifest.json", "manifest_path: 42"),
          String.replace(content, "manifest_path: /tmp/host-manifest.json", ""),
          String.replace(content, "work_dir: /tmp/host-work", "work_dir: 3"),
          String.replace(content, "work_dir: /tmp/host-work", "http_bind: [127, 0, 0, 1]"),
          content <> "targets: {bad: shape}",
          content <> "targets: [{name: agents, path: []}]"
        ] do
      assert {:error, :invalid_config} = ConfigFile.write(source, revision, edited)
      assert File.read!(source.path) == @yaml
    end

    File.write!(source.path, @yaml <> "# local edit\n")
    assert {:error, :conflict} = ConfigFile.write(source, revision, content)
    assert File.read!(source.path) == @yaml <> "# local edit\n"
  end

  test "both shipped samples can be edited with operator comments and credential environment references",
       %{tmp_dir: dir} do
    opts = [
      host_id: "host-one",
      hub_url: "https://hub.example",
      machine_name: "first-name",
      work_dir: dir
    ]

    yaml =
      opts
      |> Config.sample_yaml()
      |> String.replace("# encryption_key_env:", "encryption_key_env:")
      |> String.replace("  # sources:", "  sources:")
      |> String.replace("  #   - id:", "    - id:")
      |> String.replace("  #     application:", "      application:")
      |> String.replace("  #     repository:", "      repository:")
      |> String.replace("  #     token_env:", "      token_env:")

    for {format, sample} <- [{"yaml", yaml}, {"toml", Config.sample_toml(opts)}] do
      bytes = String.replace(sample, "REPLACE_WITH_AUTH_TOKEN", @token)
      source = fixture(dir, format, bytes)
      assert {:ok, snapshot} = ConfigFile.read(source)
      edited = String.replace(snapshot["content"], "first-name", "other")
      assert {:ok, saved} = ConfigFile.write(source, snapshot["revision"], edited)
      assert ConfigFile.read(source) == {:ok, saved}
      assert File.read!(source.path) == String.replace(bytes, "first-name", "other")
    end
  end

  test "remote edits preserve explicit wire format and allow an explicit rollback", %{
    tmp_dir: dir
  } do
    bytes = String.replace(@yaml, "  machine_name:", "  wire_format: etf_v1\n  machine_name:")
    source = fixture(dir, "yaml", bytes)
    {:ok, snapshot} = ConfigFile.read(source)
    missing = String.replace(snapshot["content"], "  wire_format: etf_v1\n", "")
    assert {:error, :invalid_config} = ConfigFile.write(source, snapshot["revision"], missing)
    assert File.read!(source.path) == bytes
    rollback = String.replace(snapshot["content"], "wire_format: etf_v1", "wire_format: json_v2")
    assert {:ok, _} = ConfigFile.write(source, snapshot["revision"], rollback)
    assert {:ok, %{wire_format: "json_v2"}} = Config.load(source.path)
  end

  test "protects identity, destination and token, including aliases and indirect copies", %{
    tmp_dir: dir
  } do
    source = fixture(dir)
    {:ok, %{"revision" => revision, "content" => content}} = ConfigFile.read(source)
    [marker] = Regex.run(~r/__BACKPLANE_HOST_TOKEN__/, content)

    for edited <- [
          String.replace(content, "host-one", "another-host"),
          String.replace(content, "hub.example", "other.example"),
          String.replace(content, marker, "replacement"),
          String.replace(content, marker, "&saved " <> marker) <> "backup: *saved\n",
          content <> "# #{marker}\n"
        ] do
      assert {:error, :protected_settings} = ConfigFile.write(source, revision, edited)
      assert File.read!(source.path) == @yaml
    end

    for bytes <- [
          @yaml <> "# #{@token}\n",
          @yaml <> "backup: #{@token}\n",
          @yaml <> "custom_secret: sensitive-value\n",
          @yaml <> "# password: sensitive-value\n",
          String.replace(@yaml, @token, "&saved " <> @token) <> "backup: *saved\n"
        ] do
      File.write!(source.path, bytes)
      assert {:error, :protected_settings} = ConfigFile.read(source)
    end
  end

  test "uses the authenticated connection's identity even if the local file is reassigned", %{
    tmp_dir: dir
  } do
    source = fixture(dir)
    assert {:error, :protected_settings} = ConfigFile.read(%{source | host_id: "second-host"})
    assert {:error, :protected_settings} = ConfigFile.read(%{source | hub_url: "https://other"})
  end

  test "only one concurrent save can replace a revision", %{tmp_dir: dir} do
    source = fixture(dir)
    {:ok, %{"revision" => revision, "content" => content}} = ConfigFile.read(source)

    results =
      ["name-a", "name-b"]
      |> Task.async_stream(fn name ->
        ConfigFile.write(source, revision, String.replace(content, "first-name", name))
      end)
      |> Enum.map(fn {:ok, result} -> result end)

    assert [{:ok, saved}] = Enum.filter(results, &match?({:ok, _snapshot}, &1))
    assert {:error, :conflict} in results
    assert ConfigFile.read(source) == {:ok, saved}
  end

  test "read-only and oversized files keep their contents", %{tmp_dir: dir} do
    source = fixture(dir)
    {:ok, %{"revision" => revision, "content" => content}} = ConfigFile.read(source)
    File.chmod!(source.path, 0o400)

    assert {:error, :read_only} =
             ConfigFile.write(source, revision, String.replace(content, "first-name", "other"))

    assert File.read!(source.path) == @yaml
    File.chmod!(source.path, 0o600)
    bytes = String.duplicate("x", 65_537)
    assert {:error, :too_large} = ConfigFile.write(source, revision, bytes)
    File.write!(source.path, bytes)
    assert {:error, :too_large} = ConfigFile.read(source)
    File.write!(source.path, "bad: [")
    assert {:error, :invalid_config} = ConfigFile.read(source)
  end

  test "preserves config symlinks and rejects revisions from a retargeted link", %{tmp_dir: dir} do
    source = fixture(dir)
    link = Path.join(dir, "selected.yaml")
    File.ln_s!(Path.basename(source.path), link)
    linked = %{source | path: link}
    {:ok, snapshot} = ConfigFile.read(linked)
    assert snapshot["path"] == link
    edited = String.replace(snapshot["content"], "first-name", "other")
    assert {:ok, saved} = ConfigFile.write(linked, snapshot["revision"], edited)
    assert File.lstat!(link).type == :symlink
    assert File.read!(source.path) == String.replace(@yaml, "first-name", "other")

    other = Path.join(dir, "other.yaml")
    File.cp!(source.path, other)
    File.rm!(link)
    File.ln_s!(other, link)
    assert {:error, :conflict} = ConfigFile.write(linked, saved["revision"], edited)
    assert File.read!(source.path) == File.read!(other)
  end

  defp fixture(dir, format \\ "yaml", bytes \\ @yaml) do
    path = Path.join(dir, "host_agent." <> format)
    File.write!(path, bytes)
    %{path: path, host_id: "host-one", hub_url: "https://hub.example"}
  end
end
