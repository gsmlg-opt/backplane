defmodule Backplane.Memory.MixProject do
  use Mix.Project

  @version "1.10.142"

  def project do
    [
      app: :backplane_memory,
      version: @version,
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger, :crypto, :tzdata],
      mod: {Backplane.Memory.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:http_test, "~> 1.0", only: :test},
      {:backplane_memory_contract, in_umbrella: true},
      {:backplane_ai_protocol, in_umbrella: true},
      {:backplane_llama, in_umbrella: true},
      {:backplane_system, in_umbrella: true},
      {:backplane_skills, in_umbrella: true},
      {:backplane_agent_runtime, in_umbrella: true},
      {:backplane_data_case, in_umbrella: true, only: :test},
      {:pgvector, "~> 0.3"},
      {:formata, "~> 0.4"},
      {:postgrex, "~> 0.19"},
      {:phoenix_pubsub, "~> 2.1"},
      {:styx, "~> 0.2"},
      {:tzdata, "~> 1.1"}
    ]
  end
end
