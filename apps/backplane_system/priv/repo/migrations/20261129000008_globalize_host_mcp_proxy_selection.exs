defmodule Backplane.Repo.Migrations.GlobalizeHostMcpProxySelection do
  use Ecto.Migration

  @key "host_agent.mcp.proxied.enabled_sources"

  def up do
    rename table(:skill_hosts), :mcp_proxy_selection, to: :mcp_proxy_disabled

    execute("""
    INSERT INTO #{qualified("system_settings")} (key, value, value_type, description)
    SELECT '#{@key}', jsonb_build_object('v', coalesce(jsonb_agg(DISTINCT source ORDER BY source), '[]')),
           'json', 'Backplane MCP sources proxied by host agents'
    FROM #{qualified("skill_hosts")} CROSS JOIN LATERAL unnest(mcp_proxy_disabled) AS previous(source)
    ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value
    """)

    # Complementing the old selection preserves every existing host's effective access.
    complement_host_selection(:mcp_proxy_disabled)
  end

  def down do
    complement_host_selection(:mcp_proxy_disabled)
    execute("DELETE FROM #{qualified("system_settings")} WHERE key = '#{@key}'")
    rename table(:skill_hosts), :mcp_proxy_disabled, to: :mcp_proxy_selection
  end

  defp complement_host_selection(column) do
    execute("""
    UPDATE #{qualified("skill_hosts")} AS sh SET #{column} = ARRAY(
      SELECT source
      FROM #{qualified("system_settings")}, jsonb_array_elements_text(value->'v') AS enabled(source)
      WHERE key = '#{@key}' AND source <> ALL(sh.#{column})
      ORDER BY source
    )
    """)
  end

  defp qualified(name) do
    [prefix(), name]
    |> Enum.reject(&is_nil/1)
    |> Enum.map_join(".", fn identifier ->
      ~s("#{identifier |> to_string() |> String.replace("\"", "\"\"")}")
    end)
  end
end
