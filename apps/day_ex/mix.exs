defmodule DayEx.MixProject do
  use Mix.Project

  @version "1.10.118"
  @source_url "https://github.com/gsmlg-opt/backplane"

  def project do
    [
      app: :day_ex,
      version: @version,
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      aliases: aliases(),
      deps: deps(),
      description: description(),
      package: package(),
      source_url: @source_url,
      docs: [
        main: "readme",
        extras: ["README.md"],
        assets: %{"priv" => "priv"},
        source_url_pattern: "#{@source_url}/blob/v#{@version}/apps/day_ex/%{path}#L%{line}"
      ]
    ] ++ umbrella_paths()
  end

  def application do
    [
      extra_applications: [:logger]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp description do
    "Lightweight Elixir port of dayjs — pipe-friendly date/time parsing, formatting, manipulation, and querying."
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => "#{@source_url}/tree/main/apps/day_ex"},
      maintainers: ["gsmlg-dev"]
    ]
  end

  defp deps do
    [
      {:tzdata, "~> 1.1"},
      {:stream_data, "~> 1.0", only: [:test, :dev], runtime: false},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false}
    ]
  end

  defp aliases do
    [
      setup: ["deps.get"]
    ]
  end

  defp umbrella_paths do
    root = Path.expand("../..", __DIR__)

    if __DIR__ == Path.join(root, "apps/day_ex") and File.regular?(Path.join(root, "mix.exs")) do
      [
        build_path: "../../_build",
        config_path: "../../config/config.exs",
        deps_path: "../../deps",
        lockfile: "../../mix.lock"
      ]
    else
      []
    end
  end
end
