defmodule Backplane.Admin.AdminSettingsSplitLiveTest do
  use Backplane.Admin.LiveCase, async: false

  import Phoenix.LiveViewTest

  alias Backplane.LLM.{
    AutoModel,
    AutoModelRoute,
    Provider,
    ProviderApi,
    ProviderModel,
    ProviderModelSurface
  }

  alias Backplane.OutboundProxies
  alias Backplane.Repo
  alias Backplane.Settings.{Credentials, OAuthRefresher, OAuthStateStore}

  describe "settings tab" do
    setup do
      reset_auto_model_targets()
      reset_custom_model_aliases()
      reset_provider_model_aliases()
      :ok
    end

    test "renders model alias settings instead of internal service toggles", %{conn: conn} do
      Repo.update_all(ProviderModelSurface, set: [enabled: false])
      {:ok, view, html} = live(conn, "/llama/model-aliases")

      assert html =~ "Model Aliases"
      assert html =~ "smart"
      assert html =~ "fast"
      assert html =~ "expert"
      assert html =~ "No target models selected"
      assert html =~ "No available provider models"
      assert has_element?(view, "#auto-model-fast-add[disabled]")
      refute html =~ "minimax-m2.7"
      refute html =~ "kimi-k2.6"
      refute html =~ "glm-5.1"

      refute html =~ "services.day.enabled"
      refute html =~ "services.web.enabled"
      refute html =~ "admin.auth_enabled"
      refute html =~ "mcp.auth_required"
    end

    test "renders model aliases in fast, smart, expert order", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/llama/model-aliases")

      fast_index = index_of!(html, "auto-model-fast-add")
      smart_index = index_of!(html, "auto-model-smart-add")
      expert_index = index_of!(html, "auto-model-expert-add")

      assert fast_index < smart_index
      assert smart_index < expert_index
    end

    test "defers model picker options until an add dialog is opened", %{conn: conn} do
      {api, _} = create_provider_models(["deferred-target-model"])
      provider = Repo.get!(Provider, api.provider_id)
      target = "#{provider.name}/deferred-target-model"

      conn = get(conn, "/llama/model-aliases")
      refute html_response(conn, 200) =~ target

      {:ok, view, html} = live(conn)
      refute html =~ target
      assert has_element?(view, "#provider-alias-form")

      assert render_click(element(view, "#auto-model-fast-add")) =~ target
      assert has_element?(view, "#auto-model-fast-model option[value='#{target}']")
      refute has_element?(view, "#auto-model-smart-model")

      render_click(view, "cancel")
      refute has_element?(view, "#model-alias-modal")
      refute render(view) =~ target

      assert render_click(element(view, "#custom-model-alias-add")) =~ target
      assert has_element?(view, "#custom-model-alias-target option[value='#{target}']")
    end

    test "renders target model picker options from enabled provider models", %{conn: conn} do
      {api, _} = create_provider_models(["fast-model-a"])
      provider = Repo.get!(Provider, api.provider_id)

      {:ok, view, _html} = live(conn, "/llama/model-aliases")
      html = render_click(element(view, "#auto-model-fast-add"))

      assert html =~ ~s(id="auto-model-fast-model")
      assert html =~ ~s(<option value="#{provider.name}/fast-model-a">)
      assert html =~ "settings-provider-"
      assert html =~ "/fast-model-a"
      refute html =~ ~s(id="auto-model-fast-models")
    end

    test "adds selected model target to alias list", %{conn: conn} do
      {openai_api, [model_id]} = create_provider_models(["fast-model-a"])
      target = "#{Repo.get!(Provider, openai_api.provider_id).name}/#{model_id}"

      {:ok, view, _html} = live(conn, "/llama/model-aliases")
      render_click(element(view, "#auto-model-fast-add"))

      html =
        view
        |> form("#auto-model-fast-add-form", %{
          "name" => "fast",
          "model" => target
        })
        |> render_submit()

      assert html =~ model_id
      assert AutoModel.configured_model_ids("fast") == [target]
      assert has_element?(view, "#auto-model-fast-target-list code", target)
      refute has_element?(view, "#model-alias-modal")

      route = AutoModelRoute.get_by_model_and_surface("fast", :openai)

      targets =
        route.targets
        |> Enum.sort_by(& &1.priority)
        |> Enum.map(& &1.provider_model_surface_id)

      expected_targets =
        ProviderModel
        |> Repo.get_by!(provider_id: openai_api.provider_id, model: model_id)
        |> then(&ProviderModelSurface.get_by_model_and_api(&1.id, openai_api.id))
        |> Map.fetch!(:id)

      assert targets == [expected_targets]
    end

    test "removes a model target from the alias list", %{conn: conn} do
      {api, [raw_model]} = create_provider_models(["fast-model-a"])
      model_id = "#{Repo.get!(Provider, api.provider_id).name}/#{raw_model}"

      {:ok, view, _html} = live(conn, "/llama/model-aliases")
      render_click(element(view, "#auto-model-fast-add"))

      view
      |> form("#auto-model-fast-add-form", %{
        "name" => "fast",
        "model" => model_id
      })
      |> render_submit()

      html =
        view
        |> element(
          ~s(button[phx-click="remove_auto_model_target"][phx-value-name="fast"][phx-value-model="#{model_id}"])
        )
        |> render_click()

      assert html =~ "No target models selected"
      assert AutoModel.configured_model_ids("fast") == []
    end

    test "saves a same-name custom alias with a provider-qualified target", %{conn: conn} do
      {api, _} = create_provider_models(["gpt-5.6-terra"])
      target = "#{Repo.get!(Provider, api.provider_id).name}/gpt-5.6-terra"
      {:ok, view, _} = live(conn, "/llama/model-aliases")
      render_click(element(view, "#custom-model-alias-add"))
      assert has_element?(view, "#custom-model-alias-target option[value='#{target}']")

      view
      |> form("#custom-model-alias-form", %{"alias" => "gpt-5.6-terra", "target" => target})
      |> render_submit()

      assert Backplane.LLM.ModelAlias.target_for("gpt-5.6-terra") == target
      refute has_element?(view, "#model-alias-modal")
    end

    test "keeps custom alias inputs in the dialog after a rejected save", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/llama/model-aliases")
      render_click(element(view, "#custom-model-alias-add"))

      view
      |> form("#custom-model-alias-form", %{"alias" => "fast", "target" => "expert"})
      |> render_submit()

      assert has_element?(view, "#model-alias-form-error", "is built in")
      assert has_element?(view, "#custom-model-alias-name[value=fast]")
      assert has_element?(view, "#custom-model-alias-target option[value=expert][selected]")
      assert Backplane.LLM.ModelAlias.list() == []
    end

    test "enables unqualified aliases for every model in a provider", %{conn: conn} do
      {api, _model_ids} = create_provider_models(["gpt-5.6-alias", "gpt-5.6-alias-mini"])
      provider = Repo.get!(Provider, api.provider_id)

      {:ok, view, _} = live(conn, "/llama/model-aliases")

      view
      |> form("#provider-alias-form", %{"provider" => provider.name})
      |> render_submit()

      assert Backplane.LLM.ModelAlias.provider_names() == [provider.name]
      assert has_element?(view, "#provider-alias-list", provider.name)

      view
      |> element(
        ~s(button[phx-click="remove_provider_alias"][phx-value-provider="#{provider.name}"])
      )
      |> render_click()

      assert Backplane.LLM.ModelAlias.provider_names() == []
    end

    test "shows provider namespace for existing unqualified selections", %{conn: conn} do
      {api, _} = create_provider_models(["gpt-5.6-luna"])
      :ok = Backplane.Settings.set("llm.auto_models.fast.targets", ["gpt-5.6-luna"])
      {:ok, view, _} = live(conn, "/llama/model-aliases")
      target = "#{Repo.get!(Provider, api.provider_id).name}/gpt-5.6-luna"
      assert has_element?(view, "#auto-model-fast-target-list code", target)
    end

    test "renders custom alias form with built-in alias targets", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/llama/model-aliases")
      html = render_click(element(view, "#custom-model-alias-add"))

      assert html =~ ~s(id="custom-model-alias-form")
      assert html =~ ~s(id="custom-model-alias-target")
      assert html =~ ~s(<option value="fast">)
      assert html =~ ~s(<option value="smart">)
      assert html =~ ~s(<option value="expert">)
    end

    test "adds custom alias pointing to a built-in alias", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/llama/model-aliases")
      render_click(element(view, "#custom-model-alias-add"))

      html =
        view
        |> form("#custom-model-alias-form", %{
          "alias" => "coding",
          "target" => "expert"
        })
        |> render_submit()

      assert html =~ "coding"
      assert html =~ "expert"
      assert [%{alias: "coding", target: "expert"}] = Backplane.LLM.ModelAlias.list()
    end

    test "removes a custom alias", %{conn: conn} do
      {:ok, _alias} = Backplane.LLM.ModelAlias.put("coding", "smart")

      {:ok, view, _html} = live(conn, "/llama/model-aliases")

      html =
        view
        |> element(~s(button[phx-click="remove_custom_model_alias"][phx-value-alias="coding"]))
        |> render_click()

      assert html =~ "No custom aliases configured"
      assert Backplane.LLM.ModelAlias.list() == []
    end
  end

  defp reset_auto_model_targets do
    :ok = Backplane.Settings.set("llm.auto_models.fast.targets", [])
    :ok = Backplane.Settings.set("llm.auto_models.smart.targets", [])
    :ok = Backplane.Settings.set("llm.auto_models.expert.targets", [])
  end

  defp reset_custom_model_aliases do
    :ok = Backplane.Settings.set("llm.model_aliases.custom", %{})
  end

  defp reset_provider_model_aliases do
    :ok = Backplane.Settings.set("llm.model_aliases.providers", [])
  end

  defp create_provider_models(model_ids) do
    credential = "settings-llm-#{System.unique_integer([:positive])}"
    Credentials.store(credential, "sk-test", "llm")

    {:ok, provider} =
      Provider.create(%{
        name: "settings-provider-#{System.unique_integer([:positive])}",
        credential: credential
      })

    {:ok, openai_api} =
      ProviderApi.create(%{
        provider_id: provider.id,
        api_surface: :openai,
        base_url: "https://api.example.com/v1"
      })

    for model_id <- model_ids do
      {:ok, model} =
        ProviderModel.create(%{
          provider_id: provider.id,
          model: model_id,
          source: :manual
        })

      {:ok, _surface} =
        ProviderModelSurface.create(%{
          provider_model_id: model.id,
          provider_api_id: openai_api.id,
          enabled: true
        })
    end

    {openai_api, model_ids}
  end

  defp index_of!(html, value) do
    case :binary.match(html, value) do
      {index, _length} -> index
      :nomatch -> flunk("expected #{inspect(value)} to be present in rendered HTML")
    end
  end

  defp snapshot_env(names) do
    Map.new(names, fn name -> {name, System.get_env(name)} end)
  end

  defp restore_env(snapshot) do
    Enum.each(snapshot, fn
      {name, nil} -> System.delete_env(name)
      {name, value} -> System.put_env(name, value)
    end)
  end

  describe "credentials tab" do
    setup do
      OAuthStateStore.clear()

      {:ok, pid} =
        Gaoxy.HTTP.start_link(
          plug: {Backplane.Admin.AdminSettingsSplitLiveTest.DeviceAuthMockEndpoint, []},
          port: 0
        )

      %{local: {:ok, {_ip, port}}} = Gaoxy.info(pid, :http)

      prior = Application.get_env(:backplane, Backplane.Settings.OpenAICodexAuth, [])
      prior_refresher = Application.get_env(:backplane, Backplane.Settings.OAuthRefresher, [])

      Application.put_env(:backplane, Backplane.Settings.OpenAICodexAuth,
        device_user_code_url: "http://localhost:#{port}/api/accounts/deviceauth/usercode",
        device_token_url: "http://localhost:#{port}/api/accounts/deviceauth/token",
        token_url: "http://localhost:#{port}/oauth/token",
        revoke_url: "http://localhost:#{port}/oauth/revoke"
      )

      Application.put_env(
        :backplane,
        Backplane.Settings.OAuthRefresher,
        Keyword.merge(prior_refresher,
          anthropic_token_url: "http://localhost:#{port}/anthropic/token",
          google_token_url: "http://localhost:#{port}/google/token",
          google_client_id: "test-google-client",
          google_client_secret: "test-google-secret",
          xai_token_url: "http://localhost:#{port}/xai/token",
          xai_client_id: "test-xai-client",
          figma_registration_url: "http://localhost:#{port}/figma/register",
          figma_token_url: "http://localhost:#{port}/figma/token",
          figma_mcp_client_id: "test-figma-client",
          figma_mcp_client_secret: "test-figma-secret",
          figma_mcp_token_endpoint_auth_method: "client_secret_basic"
        )
      )

      on_exit(fn ->
        OAuthStateStore.clear()
        Application.put_env(:backplane, Backplane.Settings.OpenAICodexAuth, prior)
        Application.put_env(:backplane, Backplane.Settings.OAuthRefresher, prior_refresher)

        try do
          Gaoxy.stop(pid)
        catch
          :exit, _ -> :ok
        end
      end)

      %{device_auth_port: port}
    end

    test "renders credentials tab", %{conn: conn} do
      {:ok, view, html} = live(conn, "/system/credentials")
      assert html =~ "Credential Store"
      assert html =~ "Add Credential"
      trigger = "#cred-add-dropdown-popover-trigger"
      assert has_element?(view, trigger, "More credential options")
      assert has_element?(view, trigger <> " svg[data-icon='ui:chevron-down'][aria-hidden=true]")
    end

    test "renders credential action icon buttons with tooltip labels", %{conn: conn} do
      {:ok, _} = Credentials.store("plain-action-key", "sk-plain", "llm")

      future_ms = System.system_time(:millisecond) + 60 * 60 * 1000

      oauth_json =
        Formata.JSON.encode!(%{
          "claudeAiOauth" => %{
            "accessToken" => "sk-ant-oat01-action",
            "refreshToken" => "sk-ant-ort01-action",
            "expiresAt" => future_ms
          }
        })

      {:ok, _} =
        Credentials.store("oauth-action-key", oauth_json, "llm", %{
          "auth_type" => "anthropic_oauth"
        })

      {:ok, view, _html} = live(conn, "/system/credentials")

      assert has_element?(view, "#credentials-table td[data-label=Kind]", "llm")
      refute has_element?(view, "#credentials-table td[data-label=Kind]", "anthropic_oauth")

      assert has_element?(
               view,
               "#credentials-table td[data-label='Auth Type']",
               "anthropic_oauth"
             )

      assert has_element?(view, "#credentials-table td[data-label='Auth Type']", "API Key")

      assert has_element?(
               view,
               ~s(a.btn-circle[href="/system/credentials/plain-action-key/edit"][aria-label="Edit plain-action-key"])
             )

      assert has_element?(
               view,
               ~s(a.btn-circle[href="/system/credentials/oauth-action-key/edit"][aria-label="Edit oauth-action-key"])
             )

      refute has_element?(view, ~s([aria-label="Reconnect oauth-action-key"]))

      assert has_element?(
               view,
               ~s(button[aria-label="Delete oauth-action-key"][phx-click="show_delete_confirm"])
             )

      tree = view |> render() |> Floki.parse_fragment!()

      for name <- ["plain-action-key", "oauth-action-key"], action <- ["Edit", "Delete"] do
        selector =
          if action == "Edit",
            do: ~s(a[href="/system/credentials/#{name}/edit"]),
            else: ~s(button[aria-label="Delete #{name}"])

        assert [trigger] = Floki.find(tree, selector)
        assert [tooltip_id] = Floki.attribute(trigger, "interestfor")
        assert Floki.attribute(trigger, "aria-describedby") == [tooltip_id]
        assert Floki.attribute(trigger, "title") == [action]
        assert [tooltip] = Floki.find(tree, "##{tooltip_id}[role=tooltip][popover=hint]")
        assert Floki.text(tooltip) |> String.trim() == action
      end
    end

    test "renders OAuth credential edit status and actions", %{conn: conn} do
      future_ms = System.system_time(:millisecond) + 60 * 60 * 1000

      oauth_json =
        Formata.JSON.encode!(%{
          "claudeAiOauth" => %{
            "accessToken" => "sk-ant-oat01-edit",
            "refreshToken" => "sk-ant-ort01-edit",
            "expiresAt" => future_ms
          }
        })

      {:ok, _} =
        Credentials.store("oauth-edit-key", oauth_json, "llm", %{
          "auth_type" => "anthropic_oauth"
        })

      {:ok, view, html} = live(conn, "/system/credentials/oauth-edit-key/edit")

      assert html =~ "OAuth Credential: oauth-edit-key"
      assert has_element?(view, "#oauth-status-badge", "Active")
      assert has_element?(view, "#oauth-token-expires")
      assert has_element?(view, "#oauth-token-created")
      assert has_element?(view, ~s(button[phx-click="reconnect_oauth"]), "Reconnect")
      assert has_element?(view, ~s(button[phx-click="renew_oauth_token"]), "Renew Token")
      refute has_element?(view, "#cred-secret")
    end

    test "updates Claude Plan auth JSON from a modal on the OAuth credential edit page", %{
      conn: conn
    } do
      future_ms = System.system_time(:millisecond) + 60 * 60 * 1000

      old_auth_json =
        Formata.JSON.encode!(%{
          "claudeAiOauth" => %{
            "accessToken" => "sk-ant-oat01-old-json",
            "refreshToken" => "sk-ant-ort01-old-json",
            "expiresAt" => future_ms
          },
          "organizationUuid" => "org-old-json"
        })

      new_auth_json =
        Formata.JSON.encode!(%{
          "claudeAiOauth" => %{
            "accessToken" => "sk-ant-oat01-updated-json",
            "refreshToken" => "sk-ant-ort01-updated-json",
            "expiresAt" => future_ms + 60 * 60 * 1000,
            "scopes" => ["user:inference", "user:sessions:claude_code"],
            "subscriptionType" => "max"
          },
          "organizationUuid" => "org-updated-json"
        })

      {:ok, _} = Credentials.import_cli_auth("oauth-json-edit-key", old_auth_json)
      assert {:ok, "sk-ant-oat01-old-json"} = Credentials.fetch("oauth-json-edit-key")

      {:ok, view, html} = live(conn, "/system/credentials/oauth-json-edit-key/edit")

      assert html =~ "Set Auth JSON"
      refute has_element?(view, "#claude-auth-json-modal")

      html =
        view
        |> element(~s(button[phx-click="open_auth_json_modal"]), "Set Auth JSON")
        |> render_click()

      assert html =~ "claude-auth-json-modal"
      assert has_element?(view, "#claude-auth-json-modal-title", "Set Claude Plan Auth JSON")

      _html =
        view
        |> form("form[phx-submit=update_cli_auth]", %{"auth_json" => new_auth_json})
        |> render_submit()

      assert {:ok, "sk-ant-oat01-updated-json"} = Credentials.fetch("oauth-json-edit-key")

      assert {:ok, "sk-ant-oat01-updated-json",
              %{
                auth_type: "anthropic_oauth",
                extra_headers: [{"anthropic-beta", "oauth-2025-04-20"}]
              }} =
               Credentials.fetch_with_meta("oauth-json-edit-key")

      assert has_element?(view, "#oauth-status-badge", "Active")
    end

    test "reconnect on OAuth credential edit starts the full OAuth workflow", %{conn: conn} do
      future_ms = System.system_time(:millisecond) + 60 * 60 * 1000

      oauth_json =
        Formata.JSON.encode!(%{
          "claudeAiOauth" => %{
            "accessToken" => "sk-ant-oat01-reconnect",
            "refreshToken" => "sk-ant-ort01-reconnect",
            "expiresAt" => future_ms
          }
        })

      {:ok, _} =
        Credentials.store("oauth-reconnect-key", oauth_json, "llm", %{
          "auth_type" => "anthropic_oauth"
        })

      {:ok, view, _html} = live(conn, "/system/credentials/oauth-reconnect-key/edit")

      html =
        view
        |> element(~s(button[phx-click="reconnect_oauth"]))
        |> render_click()

      assert html =~ "Authorization Code"
      assert_push_event(view, "open_external_oauth", %{url: auth_url})
      assert URI.parse(auth_url).host == "claude.ai"
    end

    test "renew on OAuth credential edit refreshes the token", %{conn: conn} do
      future_ms = System.system_time(:millisecond) + 60 * 60 * 1000

      oauth_json =
        Formata.JSON.encode!(%{
          "claudeAiOauth" => %{
            "accessToken" => "sk-ant-oat01-renew-old",
            "refreshToken" => "sk-ant-ort01-renew",
            "expiresAt" => future_ms
          }
        })

      {:ok, _} =
        Credentials.store("oauth-renew-key", oauth_json, "llm", %{
          "auth_type" => "anthropic_oauth"
        })

      {:ok, view, _html} = live(conn, "/system/credentials/oauth-renew-key/edit")

      _html =
        view
        |> element(~s(button[phx-click="renew_oauth_token"]))
        |> render_click()

      assert {:ok, "sk-ant-oat01-renewed"} = Credentials.fetch("oauth-renew-key")
      assert has_element?(view, "#oauth-status-badge", "Active")
    end

    test "clicking Add Credential patches the URL to the new form", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/system/credentials")

      html =
        view
        |> element("a[href=\"/system/credentials/new\"]")
        |> render_click()

      assert_patched(view, "/system/credentials/new")
      assert html =~ "New Credential"
      assert html =~ "save_credential"
    end

    test "can add a credential", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/system/credentials")

      # Open the form via patching
      view
      |> element("a[href=\"/system/credentials/new\"]")
      |> render_click()

      # Submit the form
      html =
        view
        |> form("form[phx-submit=save_credential]", %{
          "name" => "test-key",
          "kind" => "llm",
          "secret" => "sk-test-123"
        })
        |> render_submit()

      assert_patched(view, "/system/credentials")
      assert html =~ "test-key"
      refute html =~ "New Credential"

      assert [%{action: "credential.create", target_id: target_id}] =
               Backplane.Admin.Audit.list(%{action: "credential.create"})

      assert is_binary(target_id)
      refute inspect(Backplane.Admin.Audit.list()) =~ "sk-test-123"
    end

    test "client credentials can bind a proxy and release it when switching to an API key", %{
      conn: conn
    } do
      {:ok, proxy} =
        OutboundProxies.save(%OutboundProxies{}, %{name: "client", url: "http://proxy.test:3128"})

      {:ok, stale} =
        OutboundProxies.save(%OutboundProxies{}, %{name: "removed", url: "http://old.test:3128"})

      {:ok, view, _} = live(conn, "/system/credentials/new")
      render_change(element(view, "#cred-auth-type"), %{auth_type: "oauth2_client_credentials"})

      view
      |> form("form[phx-submit=save_credential]", %{
        "name" => "bound-client",
        "auth_type" => "oauth2_client_credentials",
        "secret" => "original",
        "client_id" => "client",
        "token_url" => "https://oauth.test/token",
        "credential" => %{"outbound_proxy_id" => proxy.id}
      })
      |> render_submit()

      assert_patched(view, "/system/credentials")
      assert Credentials.Vault.get("bound-client").outbound_proxy_id == proxy.id
      render_patch(view, "/system/credentials/bound-client/edit")

      assert has_element?(
               view,
               "#credential_outbound_proxy_id option[value='#{proxy.id}'][selected]"
             )

      {:ok, _} = OutboundProxies.delete(stale)

      html =
        view
        |> form("form[phx-submit=save_credential]", %{
          "secret" => "rejected",
          "credential" => %{"outbound_proxy_id" => stale.id}
        })
        |> render_submit()

      assert html =~ "Failed to update credential"
      assert Credentials.Vault.get("bound-client").outbound_proxy_id == proxy.id

      render_change(element(view, "#cred-auth-type"), %{auth_type: "api_key"})
      refute has_element?(view, "#credential_outbound_proxy_id")

      view |> form("form[phx-submit=save_credential]") |> render_submit()
      assert_patched(view, "/system/credentials")
      assert is_nil(Credentials.Vault.get("bound-client").outbound_proxy_id)
      assert {:ok, "original"} = Credentials.fetch("bound-client")
      assert {:ok, _} = OutboundProxies.delete(proxy)
    end

    test "clicking Connect Claude Plan patches the URL to the oauth form", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/system/credentials")

      html =
        view
        |> element("a[href=\"/system/credentials/new/anthropic_oauth\"]")
        |> render_click()

      assert_patched(view, "/system/credentials/new/anthropic_oauth")
      assert html =~ "Connect Claude Plan"
    end

    test "renders xAI Grok OAuth connect option", %{conn: conn} do
      {:ok, view, html} = live(conn, "/system/credentials")

      assert html =~ "Connect xAI Grok"

      assert has_element?(
               view,
               ~s(a[href="/system/credentials/new/xai_oauth"]),
               "Connect xAI Grok"
             )
    end

    test "renders the Figma MCP shared-account OAuth action", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/system/credentials")

      assert has_element?(
               view,
               ~s(a[href="/system/credentials/new/figma_oauth"]),
               "Connect Figma MCP"
             )

      html =
        view
        |> element(~s(a[href="/system/credentials/new/figma_oauth"]))
        |> render_click()

      assert_patched(view, "/system/credentials/new/figma_oauth")
      assert html =~ "Connect Figma MCP"
      assert html =~ "one shared Figma account for every Backplane caller"
      assert has_element?(view, ~s(#device-cred-name[value="figma-mcp"]))
    end

    test "starts Figma MCP authorization with PKCE and the MCP resource", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/system/credentials/new/figma_oauth")

      view
      |> form("form[phx-submit=start_device_auth]", %{"cred_name" => "shared-figma"})
      |> render_submit()

      assert_push_event(view, "open_external_oauth", %{url: auth_url})
      assert render(view) =~ "Callback URL"

      uri = URI.parse(auth_url)
      query = URI.decode_query(uri.query)

      assert {uri.scheme, uri.host, uri.path} == {"https", "www.figma.com", "/oauth/mcp"}
      assert query["response_type"] == "code"
      assert query["client_id"] == "test-figma-client"
      assert query["redirect_uri"] == Backplane.WebOrigins.admin_url("/oauth/callback")
      assert query["scope"] == "mcp:connect"
      assert query["resource"] == "https://mcp.figma.com/mcp"
      assert query["code_challenge_method"] == "S256"

      assert {:ok, attrs} = OAuthStateStore.pop(query["state"])
      assert attrs["vendor"] == "figma_oauth"
      assert attrs["cred_name"] == "shared-figma"
      assert attrs["redirect_uri"] == query["redirect_uri"]

      expected_challenge =
        :crypto.hash(:sha256, attrs["code_verifier"])
        |> Base.url_encode64(padding: false)

      assert query["code_challenge"] == expected_challenge
    end

    test "registers a loopback Figma callback independently of the remote admin origin", %{
      conn: conn
    } do
      configured = Application.get_env(:backplane, OAuthRefresher, [])
      prior_admin_url = Application.fetch_env!(:backplane, :admin_url)
      Application.put_env(:backplane, :admin_url, "https://remote-admin.example.test")

      prior_env =
        snapshot_env(
          ~w[FIGMA_MCP_CLIENT_ID FIGMA_MCP_CLIENT_SECRET FIGMA_MCP_TOKEN_ENDPOINT_AUTH_METHOD]
        )

      Application.put_env(
        :backplane,
        OAuthRefresher,
        Keyword.drop(configured, [
          :figma_mcp_client_id,
          :figma_mcp_client_secret,
          :figma_mcp_token_endpoint_auth_method
        ])
      )

      System.delete_env("FIGMA_MCP_CLIENT_ID")
      System.delete_env("FIGMA_MCP_CLIENT_SECRET")
      System.delete_env("FIGMA_MCP_TOKEN_ENDPOINT_AUTH_METHOD")

      on_exit(fn ->
        Application.put_env(:backplane, :admin_url, prior_admin_url)
        Application.put_env(:backplane, OAuthRefresher, configured)
        restore_env(prior_env)
      end)

      {:ok, view, _html} = live(conn, "/system/credentials/new/figma_oauth")

      view
      |> form("form[phx-submit=start_device_auth]", %{"cred_name" => "shared-figma"})
      |> render_submit()

      assert_push_event(view, "open_external_oauth", %{url: auth_url})
      assert render(view) =~ "Callback URL"

      query = auth_url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
      assert query["client_id"] == "dynamic-figma-client"
      assert query["redirect_uri"] == "http://localhost:4221/callback"
      assert {:ok, attrs} = OAuthStateStore.pop(query["state"])

      assert attrs["oauth_client"] == %{
               "client_id" => "dynamic-figma-client",
               "client_secret" => "dynamic-figma-secret",
               "token_endpoint_auth_method" => "client_secret_basic"
             }

      assert attrs["persist_oauth_client"]
    end

    test "completes Figma authorization from a pasted callback URL", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/system/credentials/new/figma_oauth")

      view
      |> form("form[phx-submit=start_device_auth]", %{"cred_name" => "manual-figma"})
      |> render_submit()

      assert_push_event(view, "open_external_oauth", %{url: auth_url})
      query = auth_url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

      callback_url =
        Backplane.WebOrigins.admin_url(
          "/oauth/callback?" <>
            URI.encode_query(%{"code" => "manual-code", "state" => query["state"]})
        )

      html =
        view
        |> form("form[phx-submit=submit_auth_code]", %{"code" => callback_url})
        |> render_submit()

      assert_patched(view, "/system/credentials")
      assert html =~ "manual-figma"
      assert {:ok, "figma-manual-access"} = Credentials.fetch("manual-figma")
      assert :error = OAuthStateStore.pop(query["state"])
    end

    test "rejects partially configured Figma credentials", %{conn: conn} do
      configured = Application.get_env(:backplane, OAuthRefresher, [])

      prior_env =
        snapshot_env(
          ~w[FIGMA_MCP_CLIENT_ID FIGMA_MCP_CLIENT_SECRET FIGMA_MCP_TOKEN_ENDPOINT_AUTH_METHOD]
        )

      Application.put_env(
        :backplane,
        OAuthRefresher,
        configured
        |> Keyword.delete(:figma_mcp_client_id)
        |> Keyword.put(:figma_mcp_client_secret, "orphan-secret")
      )

      System.delete_env("FIGMA_MCP_CLIENT_ID")
      System.delete_env("FIGMA_MCP_CLIENT_SECRET")
      System.delete_env("FIGMA_MCP_TOKEN_ENDPOINT_AUTH_METHOD")

      on_exit(fn ->
        Application.put_env(:backplane, OAuthRefresher, configured)
        restore_env(prior_env)
      end)

      {:ok, view, _html} = live(conn, "/system/credentials/new/figma_oauth")

      html =
        view
        |> form("form[phx-submit=start_device_auth]", %{"cred_name" => "shared-figma"})
        |> render_submit()

      assert html =~ "FIGMA_MCP_CLIENT_SECRET requires FIGMA_MCP_CLIENT_ID"
      assert has_element?(view, "form[phx-submit=start_device_auth]")
    end

    test "imports Claude Code auth JSON from the Claude Plan page", %{conn: conn} do
      future_ms = System.system_time(:millisecond) + 60 * 60 * 1000

      auth_json =
        Formata.JSON.encode!(%{
          "claudeAiOauth" => %{
            "accessToken" => "sk-ant-oat01-imported",
            "refreshToken" => "sk-ant-ort01-imported",
            "expiresAt" => future_ms,
            "scopes" => ["user:inference", "user:sessions:claude_code"],
            "subscriptionType" => "max",
            "rateLimitTier" => "default_claude_max_20x"
          },
          "organizationUuid" => "org-imported"
        })

      {:ok, view, html} = live(conn, "/system/credentials/new/anthropic_oauth")
      assert html =~ "Claude Code Auth JSON"

      html =
        view
        |> form("form[phx-submit=import_cli_auth]", %{
          "cred_name" => "my-claude-code-json",
          "auth_json" => auth_json
        })
        |> render_submit()

      assert_patched(view, "/system/credentials")
      assert html =~ "my-claude-code-json"

      assert {:ok, "sk-ant-oat01-imported"} = Credentials.fetch("my-claude-code-json")

      assert {:ok, "sk-ant-oat01-imported",
              %{
                auth_type: "anthropic_oauth",
                extra_headers: [{"anthropic-beta", "oauth-2025-04-20"}]
              }} =
               Credentials.fetch_with_meta("my-claude-code-json")
    end

    test "submitting Claude auth code splits code and state before token exchange", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/system/credentials/new/anthropic_oauth")

      html =
        view
        |> form("form[phx-submit=start_device_auth]", %{
          "cred_name" => "my-claude-plan"
        })
        |> render_submit()

      assert html =~ "Authorization Code"
      assert_push_event(view, "open_external_oauth", %{url: auth_url})

      uri = URI.parse(auth_url)
      assert uri.scheme == "https"
      assert uri.host == "claude.ai"
      assert uri.path == "/oauth/authorize"

      query = uri.query |> URI.decode_query()
      assert query["redirect_uri"] == "https://platform.claude.com/oauth/code/callback"
      assert query["code"] == "true"
      assert query["code_challenge_method"] == "S256"
      assert is_binary(query["state"])

      expected_auth_url =
        "https://claude.ai/oauth/authorize?" <>
          URI.encode_query([
            {"code", "true"},
            {"client_id", "9d1c250a-e61b-44d9-88ed-5944d1962f5e"},
            {"response_type", "code"},
            {"redirect_uri", "https://platform.claude.com/oauth/code/callback"},
            {"scope",
             "org:create_api_key user:profile user:inference user:sessions:claude_code user:mcp_servers user:file_upload"},
            {"code_challenge", query["code_challenge"]},
            {"code_challenge_method", "S256"},
            {"state", query["state"]}
          ])

      assert auth_url == expected_auth_url

      html =
        view
        |> form("form[phx-submit=submit_auth_code]", %{
          "code" => "mock-auth-code##{query["state"]}"
        })
        |> render_submit()

      assert_patched(view, "/system/credentials")
      assert html =~ "my-claude-plan"

      assert {:ok, "sk-ant-oat01-live"} = Credentials.fetch("my-claude-plan")

      assert {:ok, "sk-ant-oat01-live",
              %{
                auth_type: "anthropic_oauth",
                extra_headers: [{"anthropic-beta", "oauth-2025-04-20"}]
              }} =
               Credentials.fetch_with_meta("my-claude-plan")
    end

    test "Claude auth accepts callback URL and does not request setup-token expiry", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/system/credentials/new/anthropic_oauth")

      view
      |> form("form[phx-submit=start_device_auth]", %{
        "cred_name" => "my-claude-plan-normal"
      })
      |> render_submit()

      assert_push_event(view, "open_external_oauth", %{url: auth_url})
      query = auth_url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

      html =
        view
        |> form("form[phx-submit=submit_auth_code]", %{
          "code" =>
            "https://platform.claude.com/oauth/code/callback?code=mock-auth-code-normal&state=#{query["state"]}"
        })
        |> render_submit()

      assert_patched(view, "/system/credentials")
      assert html =~ "my-claude-plan-normal"
      assert {:ok, "sk-ant-oat01-normal"} = Credentials.fetch("my-claude-plan-normal")
    end

    test "Claude auth renders nested provider errors instead of crashing", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/system/credentials/new/anthropic_oauth")

      view
      |> form("form[phx-submit=start_device_auth]", %{
        "cred_name" => "my-claude-plan-denied"
      })
      |> render_submit()

      assert_push_event(view, "open_external_oauth", %{url: auth_url})
      query = auth_url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

      html =
        view
        |> form("form[phx-submit=submit_auth_code]", %{
          "code" => "mock-auth-code-denied##{query["state"]}"
        })
        |> render_submit()

      assert html =~ "Code exchange failed: Request not allowed (forbidden, 403)"
      assert html =~ "request:"
      assert html =~ "response:"
      assert html =~ "claude-cli/2.1.165 (external, cli)"
      assert html =~ "anthropic-client-platform"
      assert html =~ "has_expires_in: false"
      assert html =~ "code_length:"
      assert html =~ "verifier_length:"
      refute html =~ "mock-auth-code-denied"
      refute html =~ query["state"]
      refute html =~ "my-claude-plan-denied"
    end

    test "submitting device auth form for OpenAI requests device code and polls", %{
      conn: conn,
      device_auth_port: port
    } do
      {:ok, proxy} =
        OutboundProxies.save(%OutboundProxies{}, %{
          name: "device",
          url: "http://127.0.0.1:#{port}"
        })

      Application.put_env(:backplane, Backplane.Settings.OpenAICodexAuth,
        device_user_code_url: "http://auth-origin.invalid/api/accounts/deviceauth/usercode",
        device_token_url: "http://auth-origin.invalid/api/accounts/deviceauth/token",
        token_url: "http://auth-origin.invalid/oauth/token",
        http_options: [proxy: {:http, "127.0.0.1", 1, []}]
      )

      {:ok, view, _html} = live(conn, "/system/credentials/new/openai_oauth")

      html =
        view
        |> form("form[phx-submit=start_device_auth]", %{
          "cred_name" => "my-openai-codex",
          "credential" => %{"outbound_proxy_id" => proxy.id}
        })
        |> render_submit()

      assert html =~ "Follow these steps to sign in with ChatGPT"
      assert html =~ "https://auth.openai.com/codex/device"
      assert html =~ "LNKB-13LTY"

      login = %{
        device_auth_id: "mock-device-auth-id",
        user_code: "LNKB-13LTY",
        interval_seconds: 1,
        expires_at: System.system_time(:millisecond) + 60_000
      }

      send(view.pid, {:poll_openai_codex_auth, login, "my-openai-codex"})

      render(view)

      assert_patched(view, "/system/credentials")
      assert render(view) =~ "my-openai-codex"
      assert Credentials.Vault.get("my-openai-codex").outbound_proxy_id == proxy.id

      render_patch(view, "/system/credentials/my-openai-codex/edit")

      assert has_element?(
               view,
               "#credential_outbound_proxy_id option[value='#{proxy.id}'][selected]"
             )

      view
      |> form("#credential-oauth-proxy-form", credential: %{outbound_proxy_id: ""})
      |> render_submit()

      assert is_nil(Credentials.Vault.get("my-openai-codex").outbound_proxy_id)
      refute has_element?(view, "#credential_outbound_proxy_id option[selected]")
    end

    test "submitting Google Antigravity auth form exchanges a pasted CLI auth code", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/system/credentials/new/google_oauth")

      html =
        view
        |> form("form[phx-submit=start_device_auth]", %{
          "cred_name" => "my-google-antigravity"
        })
        |> render_submit()

      assert html =~ "Authorization Code"
      assert_push_event(view, "open_external_oauth", %{url: auth_url})

      uri = URI.parse(auth_url)
      assert uri.scheme == "https"
      assert uri.host == "accounts.google.com"
      assert uri.path == "/o/oauth2/auth"

      query = uri.query |> URI.decode_query()

      assert query["client_id"] == "test-google-client"
      assert query["redirect_uri"] == "https://antigravity.google/oauth-callback"
      assert query["response_type"] == "code"
      assert query["access_type"] == "offline"
      assert query["prompt"] == "consent"
      assert query["code_challenge_method"] == "S256"
      assert is_binary(query["state"])

      scopes = String.split(query["scope"], " ")
      assert "https://www.googleapis.com/auth/cloud-platform" in scopes
      assert "https://www.googleapis.com/auth/userinfo.email" in scopes
      assert "https://www.googleapis.com/auth/userinfo.profile" in scopes
      assert "https://www.googleapis.com/auth/cclog" in scopes
      assert "https://www.googleapis.com/auth/experimentsandconfigs" in scopes
      assert "openid" in scopes

      html =
        view
        |> form("form[phx-submit=submit_auth_code]", %{
          "code" => "mock-google-code"
        })
        |> render_submit()

      assert_patched(view, "/system/credentials")
      assert html =~ "my-google-antigravity"
      assert {:ok, "goog-antigravity-access"} = Credentials.fetch("my-google-antigravity")

      assert {:ok, "goog-antigravity-access",
              %{
                auth_type: "google_oauth",
                metadata: %{"auth_mode" => "antigravity"}
              }} = Credentials.fetch_with_meta("my-google-antigravity")
    end

    test "Google Antigravity auth uses the built-in CLI client credentials when not configured",
         %{
           conn: conn
         } do
      configured_refresher =
        Application.get_env(:backplane, Backplane.Settings.OAuthRefresher, [])

      Application.put_env(
        :backplane,
        Backplane.Settings.OAuthRefresher,
        configured_refresher
        |> Keyword.delete(:google_client_id)
        |> Keyword.delete(:google_client_secret)
      )

      on_exit(fn ->
        Application.put_env(:backplane, Backplane.Settings.OAuthRefresher, configured_refresher)
      end)

      {:ok, view, _html} = live(conn, "/system/credentials/new/google_oauth")

      html =
        view
        |> form("form[phx-submit=start_device_auth]", %{
          "cred_name" => "my-google-antigravity-default"
        })
        |> render_submit()

      assert html =~ "Authorization Code"
      assert_push_event(view, "open_external_oauth", %{url: auth_url})

      query = auth_url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

      assert query["client_id"] ==
               Backplane.Settings.OAuthRefresher.google_antigravity_client_id()

      html =
        view
        |> form("form[phx-submit=submit_auth_code]", %{
          "code" => "mock-google-default-code"
        })
        |> render_submit()

      assert_patched(view, "/system/credentials")
      assert html =~ "my-google-antigravity-default"
      assert {:ok, "goog-antigravity-access"} = Credentials.fetch("my-google-antigravity-default")
    end

    test "submitting Google Antigravity auth code uses the configured proxy for token exchange",
         %{
           conn: conn,
           device_auth_port: port
         } do
      {:ok, proxy} =
        OutboundProxies.save(%OutboundProxies{}, %{
          name: "google",
          url: "http://localhost:#{port}"
        })

      prior_refresher = Application.get_env(:backplane, Backplane.Settings.OAuthRefresher, [])

      Application.put_env(
        :backplane,
        Backplane.Settings.OAuthRefresher,
        Keyword.merge(prior_refresher,
          http_options: [proxy: {:http, "localhost", 1, []}],
          google_token_url: "http://oauth2.googleapis.com.invalid/google/token",
          google_client_id: "test-google-client",
          google_client_secret: "test-google-secret"
        )
      )

      on_exit(fn ->
        Application.put_env(:backplane, Backplane.Settings.OAuthRefresher, prior_refresher)
      end)

      {:ok, view, _html} = live(conn, "/system/credentials/new/google_oauth")

      view
      |> form("form[phx-submit=start_device_auth]", %{
        "cred_name" => "my-google-antigravity-proxy",
        "credential" => %{"outbound_proxy_id" => proxy.id}
      })
      |> render_submit()

      assert_push_event(view, "open_external_oauth", %{url: _auth_url})

      html =
        view
        |> form("form[phx-submit=submit_auth_code]", %{
          "code" => "mock-google-code"
        })
        |> render_submit()

      assert_patched(view, "/system/credentials")
      assert html =~ "my-google-antigravity-proxy"
      assert Credentials.Vault.get("my-google-antigravity-proxy").outbound_proxy_id == proxy.id
      assert {:ok, "goog-antigravity-access"} = Credentials.fetch("my-google-antigravity-proxy")
    end

    test "submitting xAI Grok auth form exchanges a pasted callback URL", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/system/credentials/new/xai_oauth")

      html =
        view
        |> form("form[phx-submit=start_device_auth]", %{
          "cred_name" => "my-xai-grok"
        })
        |> render_submit()

      assert html =~ "Authorization Code"
      assert_push_event(view, "open_external_oauth", %{url: auth_url})

      uri = URI.parse(auth_url)
      assert uri.scheme == "https"
      assert uri.host == "auth.x.ai"
      assert uri.path == "/oauth2/authorize"

      query = uri.query |> URI.decode_query()

      assert query["client_id"] == "test-xai-client"
      assert query["redirect_uri"] == "http://127.0.0.1:56121/callback"
      assert query["response_type"] == "code"
      assert query["code_challenge_method"] == "S256"
      assert query["plan"] == "generic"
      assert query["referrer"] == "backplane"
      assert is_binary(query["state"])
      assert is_binary(query["nonce"])

      scopes = String.split(query["scope"], " ")
      assert "openid" in scopes
      assert "profile" in scopes
      assert "email" in scopes
      assert "offline_access" in scopes
      assert "grok-cli:access" in scopes
      assert "api:access" in scopes

      callback_url =
        "http://127.0.0.1:56121/callback?code=mock-xai-code&state=#{query["state"]}"

      html =
        view
        |> form("form[phx-submit=submit_auth_code]", %{
          "code" => callback_url
        })
        |> render_submit()

      assert_patched(view, "/system/credentials")
      assert html =~ "my-xai-grok"
      assert {:ok, "xai-grok-access"} = Credentials.fetch("my-xai-grok")

      assert {:ok, "xai-grok-access",
              %{
                auth_type: "xai_oauth",
                metadata: %{"auth_mode" => "grok"}
              }} = Credentials.fetch_with_meta("my-xai-grok")
    end

    test "submitting xAI Grok auth code uses the configured proxy for token exchange", %{
      conn: conn,
      device_auth_port: port
    } do
      prior_refresher = Application.get_env(:backplane, Backplane.Settings.OAuthRefresher, [])

      Application.put_env(
        :backplane,
        Backplane.Settings.OAuthRefresher,
        Keyword.merge(prior_refresher,
          http_options: [proxy: {:http, "localhost", port, []}],
          xai_token_url: "http://auth.x.ai.invalid/xai/token",
          xai_client_id: "test-xai-client"
        )
      )

      on_exit(fn ->
        Application.put_env(:backplane, Backplane.Settings.OAuthRefresher, prior_refresher)
      end)

      {:ok, view, _html} = live(conn, "/system/credentials/new/xai_oauth")

      view
      |> form("form[phx-submit=start_device_auth]", %{
        "cred_name" => "my-xai-grok-proxy"
      })
      |> render_submit()

      assert_push_event(view, "open_external_oauth", %{url: auth_url})
      query = auth_url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

      html =
        view
        |> form("form[phx-submit=submit_auth_code]", %{
          "code" => "mock-xai-code##{query["state"]}"
        })
        |> render_submit()

      assert_patched(view, "/system/credentials")
      assert html =~ "my-xai-grok-proxy"
      assert {:ok, "xai-grok-access"} = Credentials.fetch("my-xai-grok-proxy")
    end

    test "can add a script credential with textarea content and ignoring auth type", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/system/credentials")

      view
      |> element("a[href=\"/system/credentials/new\"]")
      |> render_click()

      html = render(view)
      assert html =~ "<option value=\"script\">"

      html =
        view
        |> element("#cred-kind")
        |> render_change(%{"kind" => "script"})

      assert html =~ "<textarea"
      refute html =~ "Auth Type"

      html =
        view
        |> form("form[phx-submit=save_credential]", %{
          "name" => "my-script-key",
          "kind" => "script",
          "secret" => "echo 'hello world'"
        })
        |> render_submit()

      assert_patched(view, "/system/credentials")
      assert html =~ "my-script-key"

      assert {:ok, "echo 'hello world'"} = Credentials.fetch("my-script-key")
      assert {:ok, _, %{auth_type: "api_key"}} = Credentials.fetch_with_meta("my-script-key")
    end

    test "disables submit buttons during form submit, connect, and receive token", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/system/credentials/new")
      assert html =~ ~s(phx-disable-with="Storing...")

      {:ok, view, html} = live(conn, "/system/credentials/new/anthropic_oauth")
      assert html =~ ~s(phx-disable-with="Connecting...")
      assert html =~ ~s(phx-disable-with="Importing...")

      view
      |> form("form[phx-submit=start_device_auth]", %{
        "cred_name" => "test-plan"
      })
      |> render_submit()

      html = render(view)
      assert html =~ ~s(phx-disable-with="Receiving Token...")
    end

    test "renders autocomplete=off on credential forms and inputs", %{conn: conn} do
      {:ok, view, html} = live(conn, "/system/credentials/new")
      assert html =~ ~s(form phx-submit="save_credential")
      assert html =~ ~s(autocomplete="off")
      assert has_element?(view, ~s(form[phx-submit="save_credential"][autocomplete="off"]))
      assert has_element?(view, ~s(#cred-name[autocomplete="off"]))
      assert has_element?(view, ~s(#cred-secret[autocomplete="off"]))

      {:ok, view, _html} = live(conn, "/system/credentials/new/anthropic_oauth")
      assert has_element?(view, ~s(form[phx-submit="start_device_auth"][autocomplete="off"]))
      assert has_element?(view, ~s(#device-cred-name[autocomplete="off"]))
      assert has_element?(view, ~s(form[phx-submit="import_cli_auth"][autocomplete="off"]))
      assert has_element?(view, ~s(#cli-auth-cred-name[autocomplete="off"]))
    end
  end
end

defmodule Backplane.Admin.AdminSettingsSplitLiveTest.DeviceAuthMockEndpoint do
  use Plug.Router

  plug(:match)
  plug(Plug.Parsers, parsers: [:urlencoded, :json], pass: ["*/*"], json_decoder: Formata.JSON)
  plug(:dispatch)

  post "/api/accounts/deviceauth/usercode" do
    resp = %{
      "device_auth_id" => "mock-device-auth-id",
      "user_code" => "LNKB-13LTY",
      "interval" => "1"
    }

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Formata.JSON.encode!(resp))
  end

  post "/api/accounts/deviceauth/token" do
    resp = %{
      "authorization_code" => "mock-authorization-code",
      "code_challenge" => "mock-code-challenge",
      "code_verifier" => "mock-code-verifier"
    }

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Formata.JSON.encode!(resp))
  end

  post "/oauth/token" do
    resp = %{
      "id_token" =>
        jwt(%{
          "chatgpt_account_id" => "mock-account-id",
          "chatgpt_plan_type" => "plus",
          "exp" => 1_900_000_000
        }),
      "access_token" => "mock-access-token",
      "refresh_token" => "mock-refresh-token",
      "token_type" => "Bearer"
    }

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Formata.JSON.encode!(resp))
  end

  post "/oauth/revoke" do
    send_resp(conn, 200, "{}")
  end

  post "/anthropic/token" do
    body = conn.body_params

    cond do
      not valid_anthropic_headers?(conn) ->
        forbidden(conn)

      Map.has_key?(body, "expires_in") ->
        forbidden(conn)

      valid_anthropic_refresh_body?(body) ->
        anthropic_success(conn, "sk-ant-oat01-renewed")

      valid_anthropic_body?(body, "mock-auth-code-normal") ->
        anthropic_success(conn, "sk-ant-oat01-normal")

      body["code"] == "mock-auth-code-denied" ->
        forbidden(conn)

      valid_anthropic_body?(body, "mock-auth-code") ->
        anthropic_success(conn, "sk-ant-oat01-live")

      true ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(400, Formata.JSON.encode!(%{"error" => "unexpected_body", "body" => body}))
    end
  end

  post "/google/token" do
    body = conn.body_params

    if valid_google_antigravity_body?(body) do
      resp = %{
        "access_token" => "goog-antigravity-access",
        "refresh_token" => "goog-antigravity-refresh",
        "expires_in" => 3600,
        "token_type" => "Bearer"
      }

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Formata.JSON.encode!(resp))
    else
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(400, Formata.JSON.encode!(%{"error" => "unexpected_body", "body" => body}))
    end
  end

  post "/xai/token" do
    body = conn.body_params

    if valid_xai_grok_body?(body) do
      resp = %{
        "access_token" => "xai-grok-access",
        "refresh_token" => "xai-grok-refresh",
        "expires_in" => 3600,
        "token_type" => "Bearer",
        "id_token" => jwt(%{"sub" => "xai-user-1", "email" => "grok@example.com"})
      }

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Formata.JSON.encode!(resp))
    else
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(400, Formata.JSON.encode!(%{"error" => "unexpected_body", "body" => body}))
    end
  end

  post "/figma/register" do
    body = conn.body_params

    if body == %{
         "client_name" => "Codex",
         "redirect_uris" => ["http://localhost:4221/callback"],
         "grant_types" => ["authorization_code", "refresh_token"],
         "response_types" => ["code"],
         "scope" => "mcp:connect",
         "token_endpoint_auth_method" => "client_secret_basic"
       } do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(
        201,
        Formata.JSON.encode!(%{
          "client_id" => "dynamic-figma-client",
          "client_secret" => "dynamic-figma-secret",
          "token_endpoint_auth_method" => "client_secret_basic"
        })
      )
    else
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(400, Formata.JSON.encode!(%{"error" => "invalid_client_metadata"}))
    end
  end

  post "/figma/token" do
    expected_auth = "Basic " <> Base.encode64("test-figma-client:test-figma-secret")

    if get_req_header(conn, "authorization") == [expected_auth] and
         conn.body_params["grant_type"] == "authorization_code" and
         conn.body_params["code"] == "manual-code" and
         conn.body_params["redirect_uri"] == Backplane.WebOrigins.admin_url("/oauth/callback") and
         is_binary(conn.body_params["code_verifier"]) and
         conn.body_params["resource"] == "https://mcp.figma.com/mcp" do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(
        200,
        Formata.JSON.encode!(%{
          "access_token" => "figma-manual-access",
          "refresh_token" => "figma-manual-refresh",
          "expires_in" => 3600
        })
      )
    else
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(400, Formata.JSON.encode!(%{"error" => "invalid_request"}))
    end
  end

  defp valid_google_antigravity_body?(body) do
    valid_google_antigravity_body?(
      body,
      "mock-google-code",
      "test-google-client",
      "test-google-secret"
    ) or
      valid_google_antigravity_body?(
        body,
        "mock-google-default-code",
        Backplane.Settings.OAuthRefresher.google_antigravity_client_id(),
        Backplane.Settings.OAuthRefresher.google_antigravity_client_secret()
      )
  end

  defp valid_google_antigravity_body?(body, code, client_id, client_secret) do
    body["grant_type"] == "authorization_code" and
      body["code"] == code and
      body["client_id"] == client_id and
      Map.get(body, "client_secret") == client_secret and
      body["redirect_uri"] == "https://antigravity.google/oauth-callback" and
      is_binary(body["code_verifier"]) and
      byte_size(body["code_verifier"]) > 0
  end

  defp valid_xai_grok_body?(body) do
    match?(
      %{
        "grant_type" => "authorization_code",
        "code" => "mock-xai-code",
        "client_id" => "test-xai-client",
        "redirect_uri" => "http://127.0.0.1:56121/callback",
        "code_verifier" => verifier
      }
      when is_binary(verifier) and byte_size(verifier) > 0,
      body
    )
  end

  defp valid_anthropic_body?(body, code) do
    match?(
      %{
        "grant_type" => "authorization_code",
        "code" => ^code,
        "client_id" => "9d1c250a-e61b-44d9-88ed-5944d1962f5e",
        "redirect_uri" => "https://platform.claude.com/oauth/code/callback",
        "code_verifier" => verifier,
        "state" => state
      }
      when is_binary(verifier) and byte_size(verifier) > 0 and is_binary(state) and
             byte_size(state) > 0,
      body
    )
  end

  defp valid_anthropic_refresh_body?(body) do
    match?(
      %{
        "grant_type" => "refresh_token",
        "refresh_token" => refresh_token,
        "client_id" => "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
      }
      when is_binary(refresh_token) and byte_size(refresh_token) > 0,
      body
    )
  end

  defp valid_anthropic_headers?(conn) do
    headers = Map.new(conn.req_headers)

    headers["user-agent"] == "claude-cli/2.1.165 (external, cli)" and
      headers["x-app"] == "cli" and
      headers["anthropic-client-platform"] == "claude_code_cli"
  end

  defp anthropic_success(conn, access_token) do
    resp = %{
      "access_token" => access_token,
      "refresh_token" => "sk-ant-ort01-refresh",
      "expires_in" => 31_536_000,
      "token_type" => "bearer"
    }

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Formata.JSON.encode!(resp))
  end

  defp forbidden(conn) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(
      403,
      Formata.JSON.encode!(%{
        "error" => %{"type" => "forbidden", "message" => "Request not allowed"}
      })
    )
  end

  defp jwt(payload) do
    encoded_payload = payload |> Formata.JSON.encode!() |> Base.url_encode64(padding: false)
    "header.#{encoded_payload}.sig"
  end
end
