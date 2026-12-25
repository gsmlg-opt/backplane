defmodule BackplaneSystem.MixProject do
  use Mix.Project

  @version "1.10.144"

  def project do
    [
      app: :backplane_system,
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
      extra_applications: [:logger, :crypto],
      mod: {BackplaneSystem.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:http_fetch, "~> 1.0"},
      {:http_test, "~> 1.0", only: :test},
      {:backplane_memory_contract, in_umbrella: true},
      {:backplane_data_case, in_umbrella: true, only: :test},
      {:ecto_sql, "~> 3.12"},
      {:postgrex, "~> 0.19"},
      {:pgvector, "~> 0.3"},
      {:phoenix_pubsub, "~> 2.1"},
      {:bcrypt_elixir, "~> 4.0"},
      {:websock_adapter, "~> 0.15", hex: :gaoxy_websock_adapter, override: true},
      {:styx, "~> 0.2"},
      # TODO(upstream): gsmlg-dev/secrethub#24 — switch to ~> 1.0 once a stable SDK is published.
      {:secrethub_sdk, "~> 1.0.0-rc.32"},
      {:tzdata, "~> 1.1"},
      {:backplane_oauth, in_umbrella: true},
      {:joken, "~> 2.6"},
      {:jose, "~> 1.11"},
      {:formata, "~> 0.4"},
      {:telemetry_poller, "~> 1.1"},
      {:plug, "~> 1.16"},
      {:gaoxy_http, "~> 0.15", only: :test},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false}
    ]
  end

  defp aliases do
    [
      "ecto.setup": ["ecto.create", "ecto.migrate"],
      "ecto.reset": ["ecto.drop", "ecto.setup"]
    ]
  end
end
