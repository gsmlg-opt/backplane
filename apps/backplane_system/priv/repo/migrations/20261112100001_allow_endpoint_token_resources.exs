defmodule Backplane.Repo.Migrations.AllowEndpointTokenResources do
  use Ecto.Migration

  def up do
    drop(constraint(:oauth_token_resources, :oauth_token_resources_resource_check))

    create constraint(:oauth_token_resources, :oauth_token_resources_resource_check,
             check:
               "resource IN ('mcp','skill_protocol','v1') OR resource ~ '^endpoint:[a-z0-9][a-z0-9-]{0,62}:(mcp|v1)$'"
           )
  end

  def down do
    execute("DELETE FROM #{qualified("oauth_token_resources")} WHERE resource LIKE 'endpoint:%'")
    drop(constraint(:oauth_token_resources, :oauth_token_resources_resource_check))

    create constraint(:oauth_token_resources, :oauth_token_resources_resource_check,
             check: "resource IN ('mcp', 'skill_protocol', 'v1')"
           )
  end

  defp qualified(name) do
    [prefix(), name]
    |> Enum.reject(&is_nil/1)
    |> Enum.map_join(".", fn identifier ->
      ~s("#{identifier |> to_string() |> String.replace("\"", "\"\"")}")
    end)
  end
end
