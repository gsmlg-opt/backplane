defmodule Backplane.Auth.Policy do
  @moduledoc "Configured lifetimes for interactive authentication, in seconds."
  alias Backplane.Settings

  def seconds(name) do
    key = "auth.ttl." <> Atom.to_string(name)

    case Settings.get(key) do
      duration when is_integer(duration) and duration > 0 and duration <= 31_536_000 -> duration
      _ -> Settings.default_value(key)
    end
  end

  def recent?(%DateTime{} = authenticated_at) do
    age = DateTime.diff(DateTime.utc_now(), authenticated_at)
    age >= 0 and age <= seconds(:recent)
  end

  def recent?(_), do: false
end
