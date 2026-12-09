defmodule BackplaneAuth.MixProject do
  use Mix.Project

  @version "1.10.126"

  def project do
    [
      app: :backplane_auth,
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
      extra_applications: [:logger],
      mod: {BackplaneAuth.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:backplane_system, in_umbrella: true},
      {:backplane_data_case, in_umbrella: true, only: :test},
      {:styx, "~> 0.2"},
      {:ecto_sql, "~> 3.12"},
      {:bcrypt_elixir, "~> 4.0"},
      {:eqrcode, "~> 0.3.0"},
      {:backplane_oauth, in_umbrella: true},
      {:joken, "~> 2.6"},
      {:jose, "~> 1.11"},
      {:formata, "~> 0.4"},
      {:tzdata, "~> 1.1"},
      {:plug, "~> 1.16"}
    ]
  end

  defp aliases do
    [
      test: ["test"]
    ]
  end
end
