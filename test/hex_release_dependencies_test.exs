ExUnit.start()

defmodule Backplane.HexReleaseDependenciesTest do
  use ExUnit.Case, async: true

  @packages ~w(backplane_agent_runtime backplane_ai_protocol backplane_cdp backplane_mcp_protocol backplane_oauth day_ex)

  test "preflight archives contain the standalone project when invoked from an app directory" do
    jobs = read_yaml_file!(".github/workflows/release.yml")["jobs"]

    step =
      Enum.find(
        jobs["hex-preflight"]["steps"],
        &(&1["name"] == "Build packages and documentation before any publication")
      )

    [_, packages] = Regex.run(~r/for package in ([\w ]+); do/, step["run"])

    assert Enum.sort(String.split(packages)) ==
             Enum.sort(["backplane_skill_protocol", "backplane_plugin_protocol" | @packages])

    assert ["backplane_skill_protocol", "backplane_plugin_protocol" | _] = String.split(packages)

    [archive] = Regex.run(~r/git[^\n]+archive[^\n]+/, step["run"])
    workspace = File.cwd!()

    for package <-
          ~w(backplane_skill_protocol backplane_plugin_protocol backplane_mcp_protocol backplane_agent_runtime) do
      directory = temporary_directory()

      {log, status} =
        System.cmd("bash", ["-e", "-o", "pipefail", "-c", archive],
          cd: Path.join(workspace, "apps/#{package}"),
          env: [
            {"GITHUB_WORKSPACE", workspace},
            {"package", package},
            {"package_directory", directory}
          ],
          stderr_to_stdout: true
        )

      assert status == 0, log
      {manifest, 0} = System.cmd("git", ["show", "HEAD:apps/#{package}/mix.exs"], cd: workspace)
      assert File.read!(Path.join(directory, "mix.exs")) == manifest
      assert File.dir?(Path.join(directory, "lib"))
    end
  end

  test "release and qualified recovery publish the plugin dependency before every consumer" do
    for {path, gate} <- [
          {".github/workflows/release.yml", "publish"},
          {".github/workflows/publish-hex.yml", "qualify"}
        ] do
      jobs = read_yaml_file!(path)["jobs"]
      plugin = jobs["hex-plugin-protocol"]
      assert is_map(plugin), "#{path} must publish the runtime's plugin dependency first"
      assert plugin["needs"] == [gate, "hex-skill-protocol"]
      skill = jobs["hex-skill-protocol"]
      assert List.wrap(skill["needs"]) == [gate]

      assert Enum.find(skill["steps"], &(&1["uses"] == "actions/checkout@v7"))["with"]["ref"] ==
               "${{ needs.#{gate}.outputs.gated_sha }}"

      skill_directory =
        if gate == "publish",
          do: "${{ env.PACKAGE_DIRECTORY }}",
          else: "apps/backplane_skill_protocol"

      for name <- [
            "Validate package version",
            "Install package publishing dependencies",
            "Verify package documentation",
            "Publish package"
          ] do
        assert Enum.find(skill["steps"], &(&1["name"] == name))["working-directory"] ==
                 skill_directory
      end

      expected_dependencies =
        if gate == "publish",
          do: [gate, "hex-plugin-protocol", "hex-mcp-protocol"],
          else: [gate, "hex-plugin-protocol"]

      assert Enum.sort(jobs["hex-packages"]["needs"]) == Enum.sort(expected_dependencies)

      if gate == "publish" do
        assert jobs["hex-packages"]["strategy"]["matrix"]["package"] ==
                 Enum.map(
                   @packages -- ["backplane_mcp_protocol"],
                   &%{"name" => &1, "path" => "apps/#{&1}"}
                 )
      else
        assert jobs["hex-packages"]["strategy"]["matrix"] ==
                 "${{ fromJSON(needs.qualify.outputs.package_matrix) }}"
      end

      checkout = Enum.find(plugin["steps"], &(&1["uses"] == "actions/checkout@v7"))
      assert checkout["with"]["ref"] == "${{ needs.#{gate}.outputs.gated_sha }}"

      for {name, command} <- [
            {"Install package publishing dependencies", "mix deps.get"},
            {"Verify package documentation", "mix docs"},
            {"Publish package", "mix hex.publish --yes"}
          ] do
        step = Enum.find(plugin["steps"], &(&1["name"] == name))
        assert step["working-directory"] == "${{ env.PACKAGE_DIRECTORY }}"

        if command == "mix hex.publish --yes" and gate == "publish",
          do: assert(step["run"] =~ "publish_hex_package.py"),
          else: assert(step["run"] == command)
      end

      validation = Enum.find(plugin["steps"], &(&1["name"] == "Validate package version"))
      assert validation["env"]["RELEASE_VERSION"] == "${{ needs.#{gate}.outputs.version }}"
      assert validation["run"] =~ ~s("$package_version" != "$RELEASE_VERSION")
    end
  end

  test "release publishes the required MCP package before the standalone runtime consumer" do
    jobs = read_yaml_file!(".github/workflows/release.yml")["jobs"]
    mcp = jobs["hex-mcp-protocol"]
    assert mcp["needs"] == ["publish", "hex-plugin-protocol"]
    assert mcp["if"] == "needs.publish.outputs.release_apps == 'all'"
    assert "hex-mcp-protocol" in jobs["hex-packages"]["needs"]

    checkout = Enum.find(mcp["steps"], &(&1["uses"] == "actions/checkout@v7"))
    assert checkout["with"]["ref"] == "${{ needs.publish.outputs.gated_sha }}"

    for {name, command} <- [
          {"Install package publishing dependencies", "mix deps.get"},
          {"Verify package documentation", "mix docs"},
          {"Publish package", "mix hex.publish --yes"}
        ] do
      step = Enum.find(mcp["steps"], &(&1["name"] == name))
      assert step["working-directory"] == "${{ env.PACKAGE_DIRECTORY }}"

      if command == "mix hex.publish --yes",
        do: assert(step["run"] =~ "publish_hex_package.py"),
        else: assert(step["run"] == command)
    end
  end

  test "release no longer publishes the removed schema packages" do
    jobs = read_yaml_file!(".github/workflows/release.yml")["jobs"]
    refute Map.has_key?(jobs, "hex-json-schema")
    refute Map.has_key?(jobs, "hex-schema")
    refute File.regular?("apps/backplane_schema/mix.exs")
    refute File.regular?("apps/backplane_json_schema/mix.exs")
  end

  test "full release gates plugin publication and excludes it from selective runtime releases" do
    jobs = read_yaml_file!(".github/workflows/release.yml")["jobs"]

    for name <- ["hex-skill-protocol", "hex-plugin-protocol"] do
      assert jobs[name]["if"] == "needs.publish.outputs.release_apps == 'all'"
    end

    assert "hex-packages" in jobs["docker-image"]["needs"]

    gate = Enum.find(jobs["prepare"]["steps"], &(&1["id"] == "gate"))
    assert gate["run"] =~ "backplane_plugin_protocol|"
    assert gate["run"] =~ "backplane_cdp|"

    refute Enum.any?(jobs["prepare"]["steps"], fn step ->
             String.contains?(step["run"] || "", "test/hex_release_dependencies_test.exs")
           end)

    assert "hex-packages" in jobs["finalize"]["needs"]
  end

  test "retry-safe publication delegates package and documentation uploads to Hex" do
    script = File.read!("scripts/publish_hex_package.py")
    assert script =~ ~r/subprocess\.run\(\[['"]mix['"],\s*['"]hex\.publish['"],\s*\*arguments\]/
    assert script =~ "publish(['--yes'], package, version)"

    assert script =~ "publish(['docs', '--yes'], package, version)"

    assert script =~ "compare_release(release, expected, package, version)"
    assert script =~ "await_registry(package, version, expected)"
  end

  test "qualified recovery handles releases predating the plugin package without substituting sources" do
    workflow = read_yaml_file!(".github/workflows/publish-hex.yml")

    for {job, package} <- [
          {"hex-skill-protocol", "backplane_skill_protocol"},
          {"hex-plugin-protocol", "backplane_plugin_protocol"}
        ] do
      steps = workflow["jobs"][job]["steps"]
      check = Enum.find(steps, &(&1["id"] == "package"))
      assert is_map(check)

      directory = temporary_directory()
      output = Path.join(directory, "output")

      for present? <- [false, true] do
        if present? do
          File.mkdir_p!(Path.join(directory, "apps/#{package}"))
          File.write!(Path.join(directory, "apps/#{package}/mix.exs"), "fixture")
        end

        File.write!(output, "")

        {log, status} =
          System.cmd("bash", ["-c", check["run"]],
            cd: directory,
            env: [{"GITHUB_OUTPUT", output}, {"PACKAGE_SELECTION", "all"}],
            stderr_to_stdout: true
          )

        assert status == 0, log
        assert File.read!(output) == "present=#{present?}\n"
      end

      File.write!(output, "")

      {log, status} =
        System.cmd("bash", ["-c", check["run"]],
          cd: directory,
          env: [{"GITHUB_OUTPUT", output}, {"PACKAGE_SELECTION", "backplane_agent_runtime"}],
          stderr_to_stdout: true
        )

      assert status == 0, log
      assert File.read!(output) == "present=false\n"

      for step <- Enum.drop_while(steps, &(&1["id"] != "package")) |> tl() do
        assert step["if"] == "steps.package.outputs.present == 'true'"
      end

      verifier = workflow["jobs"]["qualify"]["steps"] |> Enum.find(&(&1["id"] == "gate"))
      assert verifier["run"] =~ "python3 scripts/verify_qualified_hex_publication.py"
      refute Enum.any?(steps, &(&1["run"] && &1["run"] =~ "set-version.sh"))
    end
  end

  test "qualified recovery restricts publication to all packages or runtime" do
    workflow = read_yaml_file!(".github/workflows/publish-hex.yml")
    selection = workflow["on"]["workflow_dispatch"]["inputs"]["packages"]
    assert selection["type"] == "choice"
    assert selection["default"] == "all"

    assert selection["options"] == [
             "all",
             "backplane_agent_runtime"
           ]

    qualify = workflow["jobs"]["qualify"]
    assert qualify["outputs"]["package_matrix"] == "${{ steps.packages.outputs.matrix }}"
    step = Enum.find(qualify["steps"], &(&1["id"] == "packages"))
    directory = temporary_directory()
    output = Path.join(directory, "output")

    checkout = Enum.find(qualify["steps"], &(&1["with"]["path"] == "qualified-source"))
    assert checkout["with"]["ref"] == "${{ steps.gate.outputs.sha }}"
    assert checkout["if"] == "inputs.packages == 'all'"

    assert Enum.sort(String.split(checkout["with"]["sparse-checkout"])) ==
             [".github/workflows/release.yml", "apps/backplane_cdp/mix.exs"]

    qualified = Path.join(directory, "qualified-source")
    cdp_manifest = Path.join(qualified, "apps/backplane_cdp/mix.exs")
    matrix_source = Path.join(qualified, ".github/workflows/release.yml")
    File.mkdir_p!(Path.dirname(cdp_manifest))
    File.mkdir_p!(Path.dirname(matrix_source))
    package_manifest = File.read!("apps/backplane_cdp/mix.exs")
    current_release = File.read!(".github/workflows/release.yml")

    prior_release =
      current_release
      |> read_yaml!()
      |> update_in(~w(jobs hex-packages strategy matrix package), fn packages ->
        Enum.reject(packages, &(&1["name"] == "day_ex"))
      end)
      |> Formata.JSON.encode!()

    for {selection, manifest, release, expected} <- [
          {"all", "@version \"1.10.110\"\n", prior_release,
           @packages -- ["backplane_cdp", "day_ex"]},
          {"all", package_manifest, prior_release, @packages -- ["day_ex"]},
          {"all", package_manifest, current_release, @packages},
          {"backplane_agent_runtime", nil, nil, ["backplane_agent_runtime"]}
        ] do
      File.write!(output, "")

      if selection == "all" do
        File.write!(cdp_manifest, manifest)
        File.write!(matrix_source, release)
      else
        File.rm_rf!(qualified)
      end

      {log, status} =
        System.cmd("bash", ["-e", "-o", "pipefail", "-c", step["run"]],
          cd: directory,
          env: [{"GITHUB_OUTPUT", output}, {"PACKAGE_SELECTION", selection}],
          stderr_to_stdout: true
        )

      assert status == 0, log
      assert log =~ "Selected Hex packages: #{selection}"
      "matrix=" <> matrix = File.read!(output)

      assert Formata.JSON.decode!(matrix)["package"] ==
               Enum.map(expected, &%{"name" => &1, "path" => "apps/#{&1}"})
    end

    File.write!(output, "")

    {log, status} =
      System.cmd("bash", ["-e", "-o", "pipefail", "-c", step["run"]],
        env: [{"GITHUB_OUTPUT", output}, {"PACKAGE_SELECTION", "backplane_mcp_protocol"}],
        stderr_to_stdout: true
      )

    assert status != 0
    assert log =~ "Unsupported package selection"
    assert File.read!(output) == ""
  end

  test "both publication workflows stage unchanged runtime sources outside the umbrella" do
    workspace = File.cwd!()
    {revision, 0} = System.cmd("git", ["rev-parse", "HEAD"])
    revision = String.trim(revision)
    package_path = "apps/backplane_agent_runtime"

    {tracked, 0} =
      System.cmd("git", ["ls-tree", "-r", "--name-only", "#{revision}:#{package_path}"])

    files = String.split(tracked, "\n", trim: true)
    assert files != []

    for {path, gate} <- [
          {".github/workflows/release.yml", "publish"},
          {".github/workflows/publish-hex.yml", "qualify"}
        ] do
      steps = read_yaml_file!(path)["jobs"]["hex-packages"]["steps"]
      stage = Enum.find(steps, &(&1["name"] == "Select package working directory"))
      assert stage["env"]["GATED_SHA"] == "${{ needs.#{gate}.outputs.gated_sha }}"

      for name <- [
            "Validate package version",
            "Install package publishing dependencies",
            "Verify package documentation",
            "Publish package"
          ] do
        assert Enum.find(steps, &(&1["name"] == name))["working-directory"] ==
                 "${{ env.PACKAGE_DIRECTORY }}"
      end

      for name <- ["Restore Mix cache", "Install dependencies"] do
        assert Enum.find(steps, &(&1["name"] == name))["if"] ==
                 "matrix.package.name != 'backplane_agent_runtime'"
      end

      directory = temporary_directory()
      output = Path.join(directory, "env")

      {log, status} =
        System.cmd("bash", ["-e", "-o", "pipefail", "-c", stage["run"]],
          cd: workspace,
          env: [
            {"GATED_SHA", revision},
            {"PACKAGE_NAME", "backplane_agent_runtime"},
            {"PACKAGE_PATH", package_path},
            {"GITHUB_WORKSPACE", workspace},
            {"RUNNER_TEMP", directory},
            {"GITHUB_ENV", output}
          ],
          stderr_to_stdout: true
        )

      assert status == 0, log
      assert log =~ "QUALIFIED_HEX_SOURCE_REVISION=#{revision}"
      assert log =~ "QUALIFIED_HEX_PACKAGE=backplane_agent_runtime"
      assert log =~ "QUALIFIED_HEX_STANDALONE=true"
      "PACKAGE_DIRECTORY=" <> package_directory = File.read!(output)
      package_directory = String.trim(package_directory)
      assert String.starts_with?(package_directory, directory <> "/")
      refute File.dir?(Path.expand("../../apps", package_directory))

      staged_files =
        package_directory
        |> Path.join("**/*")
        |> Path.wildcard(match_dot: true)
        |> Enum.filter(&File.regular?/1)
        |> Enum.map(&Path.relative_to(&1, package_directory))
        |> Enum.sort()

      assert staged_files == Enum.sort(files)

      for file <- files do
        {source, 0} = System.cmd("git", ["show", "#{revision}:#{package_path}/#{file}"])

        source =
          if gate == "publish" and file == "mix.exs",
            do: File.read!(Path.join(workspace, "#{package_path}/mix.exs")),
            else: source

        assert File.read!(Path.join(package_directory, file)) == source
      end

      script = """
      Mix.start()
      Code.compile_file("mix.exs")
      config = Backplane.AgentRuntime.MixProject.project()
      for app <- [:backplane_plugin_protocol, :backplane_mcp_protocol] do
        {^app, requirement} = List.keyfind(config[:deps], app, 0)
        true = is_binary(requirement)
      end
      false = Enum.any?([:build_path, :config_path, :deps_path, :lockfile], &Keyword.has_key?(config, &1))
      """

      {output, status} =
        System.cmd("elixir", ["-e", script], cd: package_directory, stderr_to_stdout: true)

      assert status == 0, output

      File.write!(Path.join(directory, "env"), "")

      {log, status} =
        System.cmd("bash", ["-e", "-o", "pipefail", "-c", stage["run"]],
          cd: workspace,
          env: [
            {"PACKAGE_NAME", "backplane_mcp_protocol"},
            {"PACKAGE_PATH", "apps/backplane_mcp_protocol"},
            {"GITHUB_WORKSPACE", workspace},
            {"GITHUB_ENV", Path.join(directory, "env")}
          ],
          stderr_to_stdout: true
        )

      assert status == 0, log

      assert File.read!(Path.join(directory, "env")) ==
               "PACKAGE_DIRECTORY=#{workspace}/apps/backplane_mcp_protocol\n"
    end
  end

  test "normal release preserves version normalization while recovery keeps the committed manifest" do
    workspace = temporary_directory()
    package_path = "apps/backplane_agent_runtime"
    package_directory = Path.join(workspace, package_path)
    File.mkdir_p!(Path.join(package_directory, "lib"))
    manifest = Path.join(package_directory, "mix.exs")
    File.write!(manifest, "@version \"1.0.0\"\n")
    File.write!(Path.join(package_directory, "lib/source.ex"), "committed source\n")

    for args <- [
          ["init", "--quiet"],
          ["add", "."],
          [
            "-c",
            "user.name=Fixture",
            "-c",
            "user.email=fixture@example.invalid",
            "-c",
            "commit.gpgsign=false",
            "commit",
            "--quiet",
            "-m",
            "fixture"
          ]
        ] do
      {log, status} = System.cmd("git", args, cd: workspace, stderr_to_stdout: true)
      assert status == 0, log
    end

    {revision, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: workspace)
    revision = String.trim(revision)
    File.write!(manifest, "@version \"1.0.1\"\n")
    File.write!(Path.join(package_directory, "lib/source.ex"), "uncommitted source\n")

    for {workflow, version} <- [{"release", "1.0.1"}, {"publish-hex", "1.0.0"}] do
      steps =
        read_yaml_file!(".github/workflows/#{workflow}.yml")["jobs"]["hex-packages"][
          "steps"
        ]

      stage = Enum.find(steps, &(&1["name"] == "Select package working directory"))
      directory = temporary_directory()
      output = Path.join(directory, "env")

      {log, status} =
        System.cmd("bash", ["-e", "-o", "pipefail", "-c", stage["run"]],
          cd: workspace,
          env: [
            {"GATED_SHA", revision},
            {"PACKAGE_NAME", "backplane_agent_runtime"},
            {"PACKAGE_PATH", package_path},
            {"GITHUB_WORKSPACE", workspace},
            {"RUNNER_TEMP", directory},
            {"GITHUB_ENV", output}
          ],
          stderr_to_stdout: true
        )

      assert status == 0, log
      "PACKAGE_DIRECTORY=" <> staged = File.read!(output)
      staged = String.trim(staged)
      assert File.read!(Path.join(staged, "mix.exs")) == "@version \"#{version}\"\n"
      assert File.read!(Path.join(staged, "lib/source.ex")) == "committed source\n"
    end
  end

  test "skill and plugin publication stage qualified sources without injecting dependencies" do
    workspace = temporary_directory()

    for package <- ~w(backplane_skill_protocol backplane_plugin_protocol) do
      directory = Path.join(workspace, "apps/#{package}")
      File.mkdir_p!(Path.join(directory, "lib"))
      File.write!(Path.join(directory, "mix.exs"), "@version \"1.0.0\"\n")
      File.write!(Path.join(directory, "lib/source.ex"), "committed source\n")
    end

    for args <- [
          ["init", "--quiet"],
          ["add", "."],
          [
            "-c",
            "user.name=Fixture",
            "-c",
            "user.email=fixture@example.invalid",
            "-c",
            "commit.gpgsign=false",
            "commit",
            "--quiet",
            "-m",
            "fixture"
          ]
        ] do
      {log, status} = System.cmd("git", args, cd: workspace, stderr_to_stdout: true)
      assert status == 0, log
    end

    {revision, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: workspace)
    legacy_revision = String.trim(revision)
    plugin_manifest = Path.join(workspace, "apps/backplane_plugin_protocol/mix.exs")
    modern_manifest = "@version \"1.0.1\"\n{:backplane_skill_protocol, \"~> 1.0.1\"}\n"
    File.write!(plugin_manifest, modern_manifest)
    {_, 0} = System.cmd("git", ["add", "."], cd: workspace)

    {_, 0} =
      System.cmd(
        "git",
        [
          "-c",
          "user.name=Fixture",
          "-c",
          "user.email=fixture@example.invalid",
          "-c",
          "commit.gpgsign=false",
          "commit",
          "--quiet",
          "-m",
          "dependency"
        ],
        cd: workspace
      )

    {revision, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: workspace)
    modern_revision = String.trim(revision)
    File.write!(plugin_manifest, "uncommitted manifest\n")

    for {workflow, package, revision, standalone?} <- [
          {"release", "backplane_skill_protocol", modern_revision, true},
          {"release", "backplane_plugin_protocol", modern_revision, true},
          {"publish-hex", "backplane_plugin_protocol", modern_revision, true},
          {"publish-hex", "backplane_plugin_protocol", legacy_revision, false}
        ] do
      job =
        if package == "backplane_skill_protocol",
          do: "hex-skill-protocol",
          else: "hex-plugin-protocol"

      steps = read_yaml_file!(".github/workflows/#{workflow}.yml")["jobs"][job]["steps"]
      stage = Enum.find(steps, &(&1["name"] == "Select standalone package directory"))
      assert stage["env"]["PACKAGE_NAME"] == package
      directory = temporary_directory()
      output = Path.join(directory, "env")

      {log, status} =
        System.cmd("bash", ["-e", "-o", "pipefail", "-c", stage["run"]],
          cd: workspace,
          env: [
            {"GATED_SHA", revision},
            {"PACKAGE_NAME", package},
            {"GITHUB_WORKSPACE", workspace},
            {"RUNNER_TEMP", directory},
            {"GITHUB_ENV", output}
          ],
          stderr_to_stdout: true
        )

      assert status == 0, log
      "PACKAGE_DIRECTORY=" <> staged = File.read!(output)
      staged = String.trim(staged)

      if standalone? do
        assert String.starts_with?(staged, directory <> "/")
        refute File.dir?(Path.expand("../../apps", staged))

        {manifest, 0} =
          System.cmd("git", ["show", "#{revision}:apps/#{package}/mix.exs"], cd: workspace)

        assert File.read!(Path.join(staged, "mix.exs")) == manifest
        assert File.read!(Path.join(staged, "lib/source.ex")) == "committed source\n"
      else
        assert staged == Path.join(workspace, "apps/#{package}")
      end
    end
  end

  test "plugin version is readable by the existing release validator" do
    {version, 0} =
      System.cmd("awk", [
        "-F",
        ~s("),
        ~s(/^[[:space:]]*@version/ { print $2; exit }),
        "apps/backplane_plugin_protocol/mix.exs"
      ])

    assert String.trim(version) =~ ~r/^\d+\.\d+\.\d+/
  end

  test "plugin manifest supports standalone consumers and documentation without umbrella paths" do
    workspace = temporary_directory()
    File.mkdir_p!(Path.join(workspace, "apps"))
    File.write!(Path.join(workspace, "mix.exs"), "# unrelated umbrella")

    script = """
    Mix.start()
    Code.compile_file("mix.exs")
    config = BackplanePluginProtocol.MixProject.project()
    true = config[:app] == :backplane_plugin_protocol
    true = is_binary(config[:version])
    true = config[:docs][:main] == "readme"
    true = "README.md" in config[:docs][:extras]
    false = Enum.any?([:build_path, :config_path, :deps_path, :lockfile], &Keyword.has_key?(config, &1))
    true = {:formata, "~> 0.4"} in config[:deps]
    true = {:backplane_skill_protocol, "~> 1.10.133"} in config[:deps]
    {:ex_doc, _, options} = List.keyfind(config[:deps], :ex_doc, 0)
    true = :dev in List.wrap(options[:only])
    false = options[:runtime]
    """

    for relative <- ["standalone", "deps/backplane_plugin_protocol"] do
      directory = Path.join(workspace, relative)
      File.mkdir_p!(directory)
      File.cp!("apps/backplane_plugin_protocol/mix.exs", Path.join(directory, "mix.exs"))

      {output, status} =
        System.cmd("elixir", ["-e", script], cd: directory, stderr_to_stdout: true)

      assert status == 0, output
    end
  end

  defp temporary_directory do
    directory =
      Path.join(System.tmp_dir!(), "backplane-hex-release-#{System.unique_integer([:positive])}")

    File.mkdir_p!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)
    directory
  end

  defp read_yaml_file!(path), do: path |> File.read!() |> read_yaml!()

  defp read_yaml!(bytes) do
    {:ok, document} = Formata.decode(bytes, :yaml)
    document
  end
end
