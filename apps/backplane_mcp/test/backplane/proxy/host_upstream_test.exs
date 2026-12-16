defmodule Backplane.Proxy.HostUpstreamTest do
  use BackplaneMcp.DataCase, async: false

  alias Backplane.LLM.HostServices
  alias Backplane.Proxy.{McpUpstream, Upstreams}

  setup do
    id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    Repo.insert_all("skill_hosts", [
      %{id: Ecto.UUID.dump!(id), name: "host-mcp-#{id}", inserted_at: now, updated_at: now}
    ])

    {:ok, service} =
      HostServices.create(%{
        host_id: id,
        name: "mcp",
        endpoints: %{"mcp" => "http://127.0.0.1:9000/custom/mcp"}
      })

    %{host_id: id, service: service}
  end

  test "persists host binding and clears direct connection configuration", %{service: service} do
    attrs = %{
      name: "host-upstream",
      prefix: "host-tools",
      transport: "http",
      host_service_id: service.id,
      url: "http://direct.invalid/mcp",
      outbound_proxy_id: Ecto.UUID.generate()
    }

    assert {:ok, upstream} = Upstreams.create(attrs)
    assert upstream.host_service_id == service.id
    assert upstream.url == nil
    assert upstream.outbound_proxy_id == nil
    assert Upstreams.runtime_config(upstream).host_service_id == service.id

    assert {:error, in_use} = HostServices.delete(service)
    assert errors_on(in_use)[:id]

    assert {:ok, stdio} = Upstreams.update(upstream, %{transport: "stdio", command: "mcp"})
    assert stdio.host_service_id == nil
    assert {:ok, _} = HostServices.delete(service)
  end

  test "rejects missing host services and services lacking MCP", %{host_id: host_id} do
    {:ok, llm} =
      HostServices.create(%{
        host_id: host_id,
        name: "llm-only",
        endpoints: %{"openai_responses" => "http://localhost:9000/responses"}
      })

    for id <- [Ecto.UUID.generate(), llm.id] do
      changeset =
        McpUpstream.changeset(%McpUpstream{}, %{
          name: "invalid",
          prefix: "invalid-host",
          transport: "http",
          host_service_id: id
        })

      refute changeset.valid?
      assert errors_on(changeset)[:host_service_id]
    end
  end
end
