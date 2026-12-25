defmodule BackplaneAdmin.MixProject do
  use Mix.Project

  @version "1.10.144"

  def project do
    [
      app: :backplane_admin,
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
      mod: {Backplane.Admin.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:http_test, "~> 1.0", only: :test},
      {:backplane, in_umbrella: true},
      {:backplane_auth, in_umbrella: true},
      {:backplane_system, in_umbrella: true},
      {:backplane_diagnostics, in_umbrella: true},
      {:backplane_mcp, in_umbrella: true},
      {:backplane_llama, in_umbrella: true},
      {:backplane_skills, in_umbrella: true},
      {:backplane_plugins, in_umbrella: true},
      {:backplane_memory, in_umbrella: true},
      {:backplane_monitor, in_umbrella: true},
      {:backplane_telemetry, in_umbrella: true},
      {:relayixir, in_umbrella: true},
      {:backplane_data_case, in_umbrella: true, only: :test},
      {:phoenix, "~> 1.8"},
      {:phoenix_html, "~> 4.2"},
      {:phoenix_ecto, "~> 4.6"},
      {:phoenix_live_view, "~> 1.0"},
      {:phoenix_live_dashboard, "~> 0.8"},
      {:duskmoon_phoenix, "~> 2.7"},
      {:mdex, "~> 0.16"},
      {:mdex_native, "~> 0.5"},
      {:mdex_gfm, "~> 0.2"},
      {:phoenix_session_process, "~> 1.0"},
      {:gettext, "~> 1.0"},
      {:gaoxy_http, "~> 0.15"},
      {:formata, "~> 0.4"},
      {:duskmoon_bundler_runtime, "~> 10.1"},
      {:duskmoon_bundler, "~> 10.1", runtime: Mix.env() != :prod},
      {:phoenix_live_reload, "~> 1.5", only: :dev},
      {:floki, "~> 0.30"},
      {:lazy_html, "~> 0.1"}
    ]
  end

  defp aliases do
    [
      setup: ["deps.get", "assets.setup", "assets.build"],
      "assets.setup": ["npm.install"],
      "assets.build": ["duskmoon_bundler.build backplane_admin --tailwind"],
      "assets.deploy": [
        "phx.digest.clean",
        "duskmoon_bundler.build backplane_admin --tailwind",
        "phx.digest"
      ],
      test: ["test"]
    ]
  end
end
