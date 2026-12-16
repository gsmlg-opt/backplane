defmodule Backplane.Admin.HostServicesLiveTest do
  use Backplane.Admin.LiveCase, async: false
  import Phoenix.LiveViewTest

  alias Backplane.Embedding
  alias Backplane.LLM.{HostServices, Provider, ProviderApi}
  alias Backplane.Repo
  alias Backplane.Skills.Hosts

  setup do
    {:ok, host} =
      Hosts.create_agent(%{
        name: "api-services-#{System.unique_integer([:positive])}"
      })

    %{host: host}
  end

  test "API Services is reachable from the host menu and keeps the menu visible", %{
    conn: conn,
    host: host
  } do
    path = "/system/host-agents/#{host.id}"
    {:ok, view, _} = live(conn, path <> "/overview")
    refute has_element?(view, "#host-api-services-link")
    assert has_element?(view, "#host-agent-menu-services #agent-tab-services", "API Services")
    assert has_element?(view, "#host-agent-menu-services li:only-child")

    for section <- ~w(auth config status) do
      assert has_element?(view, "#host-agent-menu-configuration #agent-tab-#{section}")
    end

    assert has_element?(view, "#host-agent-menu-capabilities #agent-tab-plugin", "Memory")
    assert has_element?(view, "#host-agent-menu-capabilities #agent-tab-mcp")
    assert has_element?(view, "#host-agent-menu-capabilities #agent-tab-skills")

    result = view |> element("#agent-tab-services") |> render_click()
    {:ok, services, _} = follow_redirect(result, conn, path <> "/services")

    assert has_element?(
             services,
             "#host-agent-menu #agent-tab-services[aria-current=page].text-primary-content"
           )

    assert has_element?(services, "#host-agent-panel #add-host-api-service")
    refute has_element?(services, "#host-api-service-form")

    result = services |> element("#agent-tab-overview") |> render_click()
    {:ok, overview, _} = follow_redirect(result, conn, path <> "/overview")
    assert has_element?(overview, "#host-agent-menu #agent-tab-overview[aria-current=page]")
  end

  test "configures selected API types and paths on a host and edits and deletes the service", %{
    conn: conn,
    host: host
  } do
    {:ok, view, html} = live(conn, "/system/host-agents/#{host.id}/services")
    assert html =~ "API Services"
    refute html =~ "vLLM"
    assert has_element?(view, "#host-api-services-empty")
    refute has_element?(view, "#host-api-service-modal")

    view |> element("#add-host-api-service") |> render_click()
    assert has_element?(view, "dialog#host-api-service-modal #host-api-service-form")
    assert has_element?(view, "#host-api-service-address")
    refute has_element?(view, "#host-api-service-openai_responses")
    assert has_element?(view, "#host-api-service-type-mcp")

    view
    |> form("#host-api-service-form", %{
      "service" => %{"types" => ["openai_responses", "anthropic_messages"]}
    })
    |> render_change()

    assert has_element?(view, "#host-api-service-openai_responses[value='/v1/responses']")
    refute has_element?(view, "#host-api-service-openai_embeddings")

    view
    |> form("#host-api-service-form", %{
      "service" => %{
        "name" => "my-local-api",
        "base_url" => "http://127.0.0.1:8000/",
        "paths" => %{
          "openai_responses" => "/native/responses",
          "anthropic_messages" => "/native/messages"
        }
      }
    })
    |> render_submit()

    assert [service] = HostServices.list_for_host(host.id)
    assert service.enabled

    assert service.endpoints == %{
             "openai_responses" => "http://127.0.0.1:8000/native/responses",
             "anthropic_messages" => "http://127.0.0.1:8000/native/messages"
           }

    refute has_element?(view, "#host-api-service-modal")

    assert has_element?(
             view,
             "#host-api-services-table #host-api-service-#{service.id}",
             "my-local-api"
           )

    assert has_element?(view, "#host-api-services-table .badge", "Enabled")

    view |> element("#toggle-host-api-service-#{service.id}") |> render_click()
    assert has_element?(view, "#host-api-services-table .badge", "Disabled")

    view |> element("#edit-host-api-service-#{service.id}") |> render_click()

    assert has_element?(
             view,
             "#host-api-service-modal #host-api-service-name[value='my-local-api']"
           )

    view
    |> form("#host-api-service-form", %{"service" => %{"name" => "renamed"}})
    |> render_submit()

    assert %{name: "renamed", enabled: false, endpoints: endpoints} = HostServices.get(service.id)
    assert endpoints == service.endpoints
    refute has_element?(view, "#host-api-service-modal")
    view |> element("#delete-host-api-service-#{service.id}") |> render_click()
    assert [] = HostServices.list_for_host(host.id)
  end

  test "shows endpoint errors and excludes another host's service from edit actions", %{
    conn: conn,
    host: host
  } do
    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/services")
    view |> element("#add-host-api-service") |> render_click()

    html =
      view
      |> form("#host-api-service-form", %{
        "service" => %{"name" => "missing", "base_url" => "http://127.0.0.1:8000"}
      })
      |> render_submit()

    assert html =~ "must declare at least one supported API endpoint"
    assert [] = HostServices.list_for_host(host.id)
    assert has_element?(view, "#host-api-service-modal #host-api-service-name[value=missing]")
    view |> element("#host-api-service-modal button", "Cancel") |> render_click()
    refute has_element?(view, "#host-api-service-modal")
    view |> element("#add-host-api-service") |> render_click()
    refute has_element?(view, "#host-api-service-modal [role=alert]")
    assert has_element?(view, ~s(#host-api-service-modal #host-api-service-name[value=""]))

    {:ok, other_host} =
      Hosts.create_agent(%{
        name: "other-api-host-#{System.unique_integer([:positive])}"
      })

    {:ok, service} =
      HostServices.create(%{
        host_id: other_host.id,
        name: "other-api",
        endpoints: %{
          "openai_responses" => "http://127.0.0.1:8000/v1/responses"
        }
      })

    assert render_click(view, "edit_service", %{"id" => service.id}) =~ "API service not found"
    assert render_click(view, "delete_service", %{"id" => service.id}) =~ "API service not found"
    assert HostServices.get(service.id)
  end

  test "configures MCP alongside Llama APIs and drops deselected paths", %{conn: conn, host: host} do
    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/services")
    view |> element("#add-host-api-service") |> render_click()

    view
    |> form("#host-api-service-form", %{
      "service" => %{
        "name" => "shared-local",
        "base_url" => "http://localhost:9000/local",
        "types" => ["mcp", "openai_responses"]
      }
    })
    |> render_change()

    assert has_element?(view, "#host-api-service-mcp[value='/mcp']")

    view
    |> form("#host-api-service-form", %{"service" => %{"paths" => %{"mcp" => "/tools/mcp"}}})
    |> render_submit()

    assert [service] = HostServices.list_for_host(host.id)

    assert service.endpoints == %{
             "mcp" => "http://localhost:9000/local/tools/mcp",
             "openai_responses" => "http://localhost:9000/local/v1/responses"
           }

    view |> element("#edit-host-api-service-#{service.id}") |> render_click()

    assert has_element?(view, "#host-api-service-address[value='http://localhost:9000/local']")
    assert has_element?(view, "#host-api-service-mcp[value='/tools/mcp']")

    view
    |> form("#host-api-service-form", %{"service" => %{"types" => ["mcp"]}})
    |> render_change()

    refute has_element?(view, "#host-api-service-openai_responses")
    view |> form("#host-api-service-form") |> render_submit()

    assert HostServices.get(service.id).endpoints == %{
             "mcp" => "http://localhost:9000/local/tools/mcp"
           }
  end

  test "preserves existing endpoint URLs on different addresses when editing", %{
    conn: conn,
    host: host
  } do
    endpoints = %{
      "openai_responses" => "http://127.0.0.1:8000/custom/responses?version=2",
      "anthropic_messages" => "http://127.0.0.1:9000/messages"
    }

    {:ok, service} =
      HostServices.create(%{host_id: host.id, name: "legacy", endpoints: endpoints})

    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/services")
    view |> element("#edit-host-api-service-#{service.id}") |> render_click()

    view
    |> form("#host-api-service-form", %{"service" => %{"name" => "renamed-legacy"}})
    |> render_submit()

    assert HostServices.get(service.id).endpoints == endpoints
  end

  test "keeps invalid addresses open with selected types and entered paths", %{
    conn: conn,
    host: host
  } do
    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/services")
    view |> element("#add-host-api-service") |> render_click()

    view
    |> form("#host-api-service-form", %{"service" => %{"types" => ["mcp"]}})
    |> render_change()

    html =
      view
      |> form("#host-api-service-form", %{
        "service" => %{
          "name" => "invalid",
          "base_url" => "ftp://localhost:9000",
          "paths" => %{"mcp" => "/tools"}
        }
      })
      |> render_submit()

    assert html =~ "Enter an HTTP(S) address"
    assert has_element?(view, "#host-api-service-type-mcp[checked]")
    assert has_element?(view, "#host-api-service-mcp[value='/tools']")
    assert HostServices.list_for_host(host.id) == []
  end

  test "selects a host service for an LLM provider without a credential", %{
    conn: conn,
    host: host
  } do
    {:ok, service} =
      HostServices.create(%{
        host_id: host.id,
        name: "local-inference",
        endpoints: %{
          "openai_responses" => "http://127.0.0.1:8000/native/responses",
          "openai_chat_completions" => "http://127.0.0.1:8000/native/chat"
        }
      })

    {:ok, view, _} = live(conn, "/llama/providers/new?preset=custom")
    assert has_element?(view, "#provider-host-service option[value='#{service.id}']")

    view
    |> form("form[phx-submit=save]", %{
      "provider" => %{
        "name" => "host-inference",
        "host_service_id" => service.id,
        "credential" => ""
      }
    })
    |> render_submit()

    assert_redirect(view, "/llama/providers")
    provider = Repo.get_by!(Provider, name: "host-inference")
    assert provider.host_service_id == service.id
    assert is_nil(provider.credential)

    assert [%{native_protocols: protocols, model_discovery_enabled: false}] =
             ProviderApi.list_for_provider(provider.id)

    assert protocols == []
    {:ok, llm, _} = live(conn, "/llama/llm/new")

    llm
    |> form("#llm-form", %{
      "llm" => %{
        "apis" => %{
          "openai" => %{
            "openai_chat_completions" => "true",
            "openai_responses" => "true"
          }
        }
      }
    })
    |> render_submit()

    assert_patch(llm, "/llama/llm")
    assert [api] = ProviderApi.list_for_provider(provider.id)
    assert Enum.sort(api.native_protocols) == [:openai_chat_completions, :openai_responses]
    refute api.responses_websocket
    refute api.responses_lifecycle
    assert api.base_url in Map.values(service.endpoints)
    refute api.model_discovery_enabled
    {:ok, edit, _} = live(conn, "/llama/providers/#{provider.id}")
    assert has_element?(edit, "#provider-host-service option[value='#{service.id}'][selected]")
    assert {:error, changeset} = Hosts.delete_agent(host)
    assert changeset.errors[:id]
    assert Hosts.get_host(host.id)
    assert Provider.get(provider.id)
    assert HostServices.get(service.id)
  end

  test "selects an embedding host service and configures its model", %{conn: conn, host: host} do
    {:ok, service} =
      HostServices.create(%{
        host_id: host.id,
        name: "local-vector",
        endpoints: %{
          "openai_embeddings" => "http://127.0.0.1:8001/vector"
        }
      })

    {:ok, embeddings, _} = live(conn, "/llama/embedding")

    {:ok, view, _} =
      embeddings
      |> element("#manage-embedding-connections")
      |> render_click()
      |> follow_redirect(conn, "/llama/embedding/connections")

    view |> element("#open-embedding-provider-modal") |> render_click()
    assert has_element?(view, "#embedding-provider-host-service option[value='#{service.id}']")

    view
    |> form("#embedding-provider-form", %{
      "provider" => %{
        "name" => "host-embedding",
        "host_service_id" => service.id,
        "credential" => "",
        "enabled" => "true",
        "model" => "local-vector-model",
        "model_enabled" => "true"
      }
    })
    |> render_submit()

    assert [model] = Embedding.list_enabled_models()
    assert model.provider.host_service_id == service.id
    assert model.provider.credential in [nil, ""]
    assert is_nil(model.provider.llm_provider_id)
    assert model.provider.base_url == "http://127.0.0.1:8001/vector"
    assert model.model == "local-vector-model"
  end
end
