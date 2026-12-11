defmodule BackplanePluginProtocol.MixProject do
  use Mix.Project

  @version "1.10.132"

  def project do
    [
      app: :backplane_plugin_protocol,
      version: @version,
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: [
        skill_protocol_dependency(),
        {:formata, "~> 0.4"},
        {:ex_doc, ">= 0.0.0", only: [:dev, :test], runtime: false}
      ],
      description: "Agent Plugins 1.0 package loading and Backplane distribution client",
      docs: [main: "readme", extras: ["README.md"]],
      package: [
        licenses: ["Apache-2.0"],
        links: %{"GitHub" => "https://github.com/gsmlg-opt/backplane"},
        files: ~w(lib priv mix.exs README.md)
      ]
    ] ++ umbrella_paths()
  end

  def application, do: [extra_applications: [:crypto]]

  defp umbrella? do
    Path.basename(Path.dirname(__DIR__)) == "apps" and
      File.regular?(Path.expand("../../mix.exs", __DIR__)) and
      File.regular?(Path.expand("../backplane_skill_protocol/mix.exs", __DIR__))
  end

  defp skill_protocol_dependency do
    if umbrella?(),
      do: {:backplane_skill_protocol, in_umbrella: true},
      else: {:backplane_skill_protocol, "~> 1.10.133"}
  end

  defp umbrella_paths do
    if umbrella?() do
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
