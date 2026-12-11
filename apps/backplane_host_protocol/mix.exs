defmodule Backplane.HostProtocol.MixProject do
  use Mix.Project

  @version "1.10.131"

  def project do
    [
      app: :backplane_host_protocol,
      version: @version,
      elixir: "~> 1.18",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      deps: []
    ]
  end

  def application, do: []
end
