defmodule Backplane.DiagnosticsClient.DeploymentIdentityTest do
  use ExUnit.Case, async: false

  alias Backplane.DiagnosticsClient

  test "only valid explicitly supplied configuration digests enter the deployment identity" do
    env = %{
      "BACKPLANE_DIAGNOSTICS_HOST_URL" => "http://localhost",
      "BACKPLANE_DIAGNOSTICS_SOURCE_ID" => "fixture",
      "BACKPLANE_DIAGNOSTICS_CONFIG_DIGEST" => String.duplicate("a", 64)
    }

    old = Map.new(env, fn {key, _} -> {key, System.get_env(key)} end)

    on_exit(fn ->
      Enum.each(old, fn {key, value} ->
        if value, do: System.put_env(key, value), else: System.delete_env(key)
      end)
    end)

    System.put_env(env)

    assert DiagnosticsClient.from_env("app")[:version]["config_digest"] ==
             String.duplicate("a", 64)

    System.put_env("BACKPLANE_DIAGNOSTICS_CONFIG_DIGEST", "configuration B")
    refute Map.has_key?(DiagnosticsClient.from_env("app")[:version], "config_digest")
  end
end
