defmodule Backplane.Umbrella.MixProject do
  use Mix.Project

  @version "1.10.134"

  def project do
    [
      apps_path: "apps",
      # credo:disable-for-next-line Credo.Check.Design.TagTODO
      # TODO(upstream): duskmoon-dev/duskmoon-bundler#55
      # WORKAROUND(upstream): duskmoon-dev/duskmoon-bundler#55
      # Remove once DevServer keeps the vendor cache rooted during umbrella reloads.
      build_path: Path.expand("_build", __DIR__),
      version: @version,
      start_permanent: Mix.env() == :prod,
      listeners: [Phoenix.CodeReloader],
      deps: deps(),
      releases: releases(),
      aliases: aliases(),
      dialyzer: [
        ignore_warnings: ".dialyzer_ignore.exs",
        plt_add_apps: [:mix, :ex_unit],
        plt_local_path: "priv/plts",
        plt_core_path: "priv/plts"
      ]
    ]
  end

  defp deps do
    [
      {:http_fetch, "~> 1.0.0-rc.21"},
      {:http_web_socket, "~> 1.0.0-rc.21"},
      {:http_event_source, "~> 1.0.0-rc.5"},
      {:websock_adapter, "~> 0.15", hex: :gaoxy_websock_adapter, override: true}
    ]
  end

  defp aliases do
    [
      release: &release/1,
      setup: ["cmd mix setup"],
      "ecto.setup": ["do --app backplane_system cmd mix ecto.setup"],
      "ecto.reset": ["do --app backplane_system cmd mix ecto.reset"],
      "ecto.migrate": ["do --app backplane_system cmd mix ecto.migrate"],
      "backplane.run": ["phx.server"],
      "agent.run": &agent_run/1,
      "assets.deploy": &assets_deploy/1,
      test: ["test"]
    ]
  end

  defp agent_run(args) do
    Mix.Dep.load_and_cache()

    Mix.Project.in_project(
      :backplane_host_agent,
      Path.join(__DIR__, "apps/backplane_host_agent"),
      fn _project -> Mix.Task.run("agent.run", args) end
    )
  end

  defp assets_deploy([]) do
    case System.cmd("bash", ["scripts/build_web_assets.sh"],
           into: IO.stream(:stdio, :line),
           stderr_to_stdout: true
         ) do
      {_output, 0} -> :ok
      {_output, status} -> Mix.raise("web asset build failed with status #{status}")
    end
  end

  defp assets_deploy(_args), do: Mix.raise("mix assets.deploy does not accept arguments")

  defp releases do
    [
      backplane: [
        include_executables_for: [:unix],
        applications: [
          backplane: :permanent,
          backplane_auth: :permanent,
          backplane_api: :permanent,
          backplane_admin: :permanent,
          backplane_memory: :permanent,
          backplane_agent_runtime: :permanent,
          runtime_tools: :permanent
        ]
      ],
      host_agent: [
        include_executables_for: [:unix],
        runtime_config_path: "config/host_agent_runtime.exs",
        steps: [:assemble, &copy_host_agent_integrations/1],
        applications: [
          backplane_host_agent: :permanent,
          runtime_tools: :permanent
        ]
      ]
    ]
  end

  defp copy_host_agent_integrations(release) do
    host_agent_version =
      release.applications |> Map.fetch!(:backplane_host_agent) |> Keyword.fetch!(:vsn)

    destination =
      Path.join([
        release.path,
        "lib",
        "backplane_host_agent-#{host_agent_version}",
        "priv",
        "integrations",
        "memory"
      ])

    File.rm_rf!(destination)
    File.mkdir_p!(Path.dirname(destination))
    File.cp_r!("integrations/memory", destination)

    for manifest <-
          ~w(hermes/plugin.yaml openclaw/plugin.yaml openclaw/package.json openclaw/openclaw.plugin.json claude_code/backplane-memory/.claude-plugin/plugin.json codex/plugins/backplane-memory/.codex-plugin/plugin.json) do
      path = Path.join(destination, manifest)
      contents = File.read!(path)

      pattern =
        case Path.extname(path) do
          ".yaml" -> ~r/^(version:[ \t]*)[^\r\n]+/m
          ".json" -> ~r/^([ \t]*"version":[ \t]*")[^"]+/m
        end

      unless Regex.match?(pattern, contents) do
        Mix.raise("No version field in memory plugin manifest #{path}")
      end

      File.write!(
        path,
        Regex.replace(pattern, contents, fn _, prefix -> prefix <> release.version end)
      )
    end

    release
  end

  defp release(args) do
    case OptionParser.parse!(args, strict: release_switches(), aliases: [f: :force]) do
      {_opts, []} ->
        release_all(args)

      {_opts, [_name]} ->
        Mix.Task.run("release", args)

      {_opts, _extra} ->
        Mix.Task.run("release", args)
    end
  end

  defp release_all(args) do
    Enum.each(["backplane", "host_agent"], fn name ->
      Mix.Task.run("release", [name | args])
      Mix.Task.reenable("release")
    end)
  end

  defp release_switches do
    [
      overwrite: :boolean,
      force: :boolean,
      quiet: :boolean,
      path: :string,
      version: :string,
      compile: :boolean,
      deps_check: :boolean,
      archives_check: :boolean,
      elixir_version_check: :boolean
    ]
  end
end
