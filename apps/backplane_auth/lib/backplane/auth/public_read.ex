defmodule Backplane.Auth.PublicRead do
  @moduledoc """
  Operator switches for anonymous reads of skills, plugins, and the marketplace.

  A missing row stays closed. The value is read from the database so disabling
  it takes effect on the next request.
  """

  alias Backplane.Repo
  alias Backplane.Settings.Setting

  @kinds [:skills, :plugins, :marketplace]

  @spec key(atom()) :: String.t()
  def key(:skills), do: "auth.public_read.skills"
  def key(:plugins), do: "auth.public_read.plugins"
  def key(:marketplace), do: "auth.public_read.marketplace"

  @spec enabled?(atom()) :: boolean()
  def enabled?(kind) when kind in @kinds do
    match?(%Setting{value: %{"v" => true}}, Repo.get(Setting, key(kind)))
  end
end
