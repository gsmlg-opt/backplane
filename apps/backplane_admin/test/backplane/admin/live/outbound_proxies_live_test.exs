defmodule Backplane.Admin.OutboundProxiesLiveTest do
  use Backplane.Admin.LiveCase, async: false

  alias Backplane.LLM.Provider
  alias Backplane.OutboundProxies
  alias Backplane.Plugins
  alias Backplane.Proxy.Upstreams
  alias Backplane.Settings.Credentials
  alias Backplane.Skills.SkillSources

  test "adds, edits and deletes named proxies and protects referenced proxies", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/system/proxies/new")

    html =
      view
      |> form("#outbound-proxy-form", %{
        "proxy" => %{"name" => "Invalid", "url" => "socks5://proxy.example:1080"}
      })
      |> render_submit()

    assert html =~ "must be an HTTP proxy address"

    view
    |> form("#outbound-proxy-form", %{
      "proxy" => %{"name" => "Office", "url" => "http://proxy.example:3128"}
    })
    |> render_submit()

    assert_patch(view, "/system/proxies")
    assert [office] = OutboundProxies.list()
    assert has_element?(view, "#outbound-proxies tbody td", "Office")

    {:ok, backup} =
      OutboundProxies.save(%OutboundProxies{}, %{
        name: "Backup",
        url: "http://backup.example:3128"
      })

    render_patch(view, "/system/proxies/#{office.id}/edit")

    view
    |> form("#outbound-proxy-form", %{
      "proxy" => %{"name" => "Office", "url" => "http://proxy.example:8080"}
    })
    |> render_submit()

    assert_patch(view, "/system/proxies")
    assert OutboundProxies.get(office.id).url == "http://proxy.example:8080"

    {:ok, upstream} =
      Upstreams.create(%{
        name: "proxy-test",
        prefix: "proxytest",
        transport: "http",
        url: "https://mcp.example",
        outbound_proxy_id: office.id,
        enabled: false
      })

    assert render_click(view, "delete", %{"id" => office.id}) =~ "This proxy is in use"
    assert OutboundProxies.get(office.id)

    {:ok, upstream} = Upstreams.update(upstream, %{outbound_proxy_id: backup.id})
    assert render_click(view, "delete", %{"id" => office.id}) =~ "Proxy deleted."
    assert is_nil(OutboundProxies.get(office.id))

    {:ok, edit, _html} = live(conn, "/mcp/upstreams/#{upstream.id}/edit")

    assert has_element?(
             edit,
             "select[name='mcp_upstream[outbound_proxy_id]'] option[value='#{backup.id}'][selected]"
           )

    render_submit(edit, "save", %{
      "mcp_upstream" => %{"transport" => "http", "outbound_proxy_id" => ""}
    })

    assert_patch(edit, "/mcp/upstreams")
    assert is_nil(Upstreams.get!(upstream.id).outbound_proxy_id)
  end

  test "persists the chosen proxy from LLM, Skills, and Plugins upstream forms", %{
    conn: conn
  } do
    {:ok, one} =
      OutboundProxies.save(%OutboundProxies{}, %{name: "One", url: "http://proxy.example"})

    {:ok, two} =
      OutboundProxies.save(%OutboundProxies{}, %{name: "Two", url: "http://proxy-two.example"})

    {:ok, _} = Credentials.store("proxy-test-key", "placeholder", "llm")
    {:ok, provider, _} = live(conn, "/llama/providers/new")
    assert_choices(provider, "provider", one, two)

    render_submit(provider, "save", %{
      "provider" => %{
        "name" => "proxy-provider",
        "base_url" => "https://api.deepseek.com",
        "credential" => "proxy-test-key",
        "outbound_proxy_id" => two.id
      }
    })

    assert_redirect(provider, "/llama/providers")
    assert Enum.find(Provider.list(), &(&1.name == "proxy-provider")).outbound_proxy_id == two.id

    {:ok, skill, _} = live(conn, "/skills/upstream/new")
    assert_choices(skill, "skill_source", one, two)

    render_submit(skill, "save-source", %{
      "skill_source" => %{
        "name" => "Proxy Skills",
        "url" => "example/skills",
        "outbound_proxy_id" => one.id
      }
    })

    assert_redirect(skill, "/skills/upstream")

    assert Enum.find(SkillSources.list(), &(&1.name == "Proxy Skills")).outbound_proxy_id ==
             one.id

    {:ok, plugins, _} = live(conn, "/plugins/upstreams")
    render_click(plugins, "add-source")
    assert_choices(plugins, "source", one, two)

    render_submit(plugins, "save-source", %{
      "source" => %{
        "name" => "Proxy Plugins",
        "url" => "https://github.com/example/plugins",
        "kind" => "plugin",
        "outbound_proxy_id" => two.id
      }
    })

    assert Enum.find(Plugins.list_sources(), &(&1.name == "Proxy Plugins")).outbound_proxy_id ==
             two.id
  end

  defp assert_choices(view, form, one, two) do
    select = "select[name='#{form}[outbound_proxy_id]']"
    assert has_element?(view, "#{select} option[value='']", "No configured proxy")
    assert has_element?(view, "#{select} option[value='#{one.id}']", "One")
    assert has_element?(view, "#{select} option[value='#{two.id}']", "Two")
  end
end
