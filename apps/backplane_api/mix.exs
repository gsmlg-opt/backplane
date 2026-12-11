defmodule BackplaneApi.MixProject do
  use Mix.Project

  @version "1.10.133"

  def project do
    [
      app: :backplane_api,
      version: @version,
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger, :runtime_tools, :phoenix_ecto],
      mod: {Backplane.Api.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:backplane, in_umbrella: true},
      {:backplane_host_protocol, in_umbrella: true},
      {:backplane_auth, in_umbrella: true},
      {:backplane_diagnostics, in_umbrella: true},
      {:backplane_diagnostics_client, in_umbrella: true},
      {:backplane_system, in_umbrella: true},
      {:backplane_mcp, in_umbrella: true},
      {:backplane_llama, in_umbrella: true},
      {:backplane_skills, in_umbrella: true},
      {:backplane_plugins, in_umbrella: true},
      {:backplane_memory, in_umbrella: true},
      {:backplane_telemetry, in_umbrella: true},
      {:backplane_host_agent, in_umbrella: true, only: :test, runtime: false},
      {:relayixir, in_umbrella: true},
      {:backplane_data_case, in_umbrella: true, only: :test},
      {:phoenix, "~> 1.8"},
      {:phoenix_html, "~> 4.2"},
      {:phoenix_ecto, "~> 4.6"},
      {:phoenix_live_view, "~> 1.0"},
      {:duskmoon_phoenix, "~> 2.6"},
      {:gaoxy_http, "~> 0.15"},
      {:gettext, "~> 1.0"},
      {:formata, "~> 0.4"},
      {:duskmoon_bundler_runtime, "~> 10.1"},
      {:duskmoon_bundler, "~> 10.1", runtime: Mix.env() != :prod},
      {:http_web_socket, "~> 1.0", only: :test},
      {:phoenix_live_reload, "~> 1.5", only: :dev},
      {:floki, ">= 0.30.0", only: :test},
      {:lazy_html, ">= 0.1.0"}
    ]
  end

  defp aliases do
    [
      setup: ["deps.get", "assets.setup", "assets.build"],
      "assets.setup": ["npm.install"],
      "assets.build": ["duskmoon_bundler.build backplane_api --tailwind"],
      "assets.deploy": [
        "phx.digest.clean",
        "duskmoon_bundler.build backplane_api --tailwind",
        "phx.digest"
      ],
      test: ["test"]
    ]
  end
end
