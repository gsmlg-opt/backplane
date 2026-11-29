defmodule Backplane.Oauth.Supervisor do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  def start(_type, _args) do
    children =
      if Backplane.Oauth.Config.cache_credentials?(), do: [Backplane.Oauth.Cache], else: []

    Supervisor.start_link(children, strategy: :one_for_one, name: Backplane.Oauth.Supervisor)
  end
end
