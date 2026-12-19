defmodule Backplane.Admin.Layouts do
  @moduledoc """
  Root and app layout components for the Backplane admin UI.
  """

  use Backplane.Admin, :html

  embed_templates("layouts/*")

  def top_nav_items do
    [
      %{
        label: dgettext("navigation", "Dashboard"),
        path: "/dashboard/overview",
        section: :dashboard
      },
      %{label: dgettext("navigation", "Llama"), path: "/llama/providers", section: :llama},
      %{label: dgettext("navigation", "MCP"), path: "/mcp/managed", section: :mcp},
      %{label: dgettext("navigation", "Memory"), path: "/memory", section: :memory},
      %{label: dgettext("navigation", "Skills"), path: "/skills", section: :skill},
      %{
        label: dgettext("navigation", "Plugins"),
        path: "/plugins/marketplace",
        section: :plugins
      },
      %{label: dgettext("navigation", "Auth"), path: "/auth/overview", section: :auth},
      %{label: dgettext("navigation", "System"), path: "/system/clients", section: :system}
    ]
  end

  def left_nav_items(current_path) do
    case admin_section(current_path) do
      :dashboard ->
        [
          %{
            id: "overview",
            label: dgettext("navigation", "Overview"),
            icon: "ui:dashboard",
            items: [
              %{
                label: dgettext("navigation", "Overview"),
                path: "/dashboard/overview",
                icon: "ui:dashboard",
                match: :exact
              },
              %{
                label: dgettext("navigation", "LLM Usage"),
                path: "/dashboard/usage/llm",
                icon: "ui:chart-line"
              },
              %{
                label: dgettext("navigation", "Image Usage"),
                path: "/dashboard/usage/images",
                icon: "ui:image"
              },
              %{
                label: dgettext("navigation", "Audio Usage"),
                path: "/dashboard/usage/audio",
                icon: "ui:user-voice"
              },
              %{
                label: dgettext("navigation", "Decision Usage"),
                path: "/dashboard/usage/decisions",
                icon: "ui:git-branch"
              },
              %{
                label: dgettext("navigation", "Embedding Usage"),
                path: "/dashboard/usage/embeddings",
                icon: "ui:chart-scatter"
              },
              %{
                label: dgettext("navigation", "MCP Usage"),
                path: "/dashboard/usage/mcp",
                icon: "ui:chart-bar"
              },
              %{
                label: dgettext("navigation", "Client Usage"),
                path: "/dashboard/usage/clients",
                icon: "ui:users"
              }
            ]
          },
          %{
            label: dgettext("navigation", "Plan Usage"),
            path: "/dashboard/usage/plans",
            icon: "ui:chart-donut"
          },
          %{
            label: dgettext("navigation", "API Usage"),
            path: "/dashboard/usage/api",
            icon: "ui:chart-line"
          }
        ]

      :llama ->
        [
          %{
            label: dgettext("navigation", "Providers"),
            path: "/llama/providers",
            icon: "ui:cloud"
          },
          %{
            label: dgettext("navigation", "LLM"),
            path: "/llama/llm",
            icon: "ui:chat-text"
          },
          %{
            label: dgettext("navigation", "Model Alias"),
            path: "/llama/model-aliases",
            icon: "ui:sliders"
          },
          %{
            label: dgettext("navigation", "Model Catalog"),
            path: "/llama/model-catalog",
            icon: "ui:agent"
          },
          %{
            label: dgettext("navigation", "Session Titles"),
            path: "/llama/titles",
            icon: "ui:heading"
          },
          %{
            label: dgettext("navigation", "Decisions"),
            path: "/llama/openai/decisions",
            icon: "ui:git-branch"
          },
          %{
            label: dgettext("navigation", "Images"),
            path: "/llama/openai/images",
            icon: "ui:image"
          },
          %{
            label: dgettext("navigation", "Embeddings"),
            path: "/llama/embedding",
            icon: "ui:chart-scatter"
          },
          %{
            label: dgettext("navigation", "Text to Speech"),
            path: "/llama/openai/speech",
            icon: "ui:user-voice"
          },
          %{
            label: dgettext("navigation", "Transcription"),
            path: "/llama/openai/transcription",
            icon: "ui:microphone"
          },
          %{
            label: dgettext("navigation", "Realtime"),
            path: "/llama/openai/realtime",
            icon: "ui:network"
          },
          %{
            label: dgettext("navigation", "Live"),
            path: "/llama/openai/live",
            icon: "ui:activity"
          }
        ]

      :mcp ->
        [
          %{
            label: dgettext("navigation", "Managed MCP"),
            path: "/mcp/managed",
            icon: "ui:server"
          },
          %{
            label: dgettext("navigation", "Upstream MCP"),
            path: "/mcp/upstreams",
            icon: "ui:api"
          },
          %{
            label: dgettext("navigation", "Host Agent MCP"),
            path: "/mcp/agent",
            icon: "ui:agent"
          },
          %{
            label: dgettext("navigation", "MCP Inspector"),
            path: "/mcp/inspector",
            icon: "ui:search"
          }
        ]

      :memory ->
        [
          %{
            label: dgettext("navigation", "Overview"),
            path: "/memory",
            match: :exact,
            icon: "ui:brain"
          },
          %{
            label: dgettext("navigation", "Records"),
            path: "/memory/records",
            icon: "ui:file-text"
          },
          %{
            label: dgettext("navigation", "Events"),
            path: "/memory/events",
            icon: "ui:timeline"
          },
          %{
            label: dgettext("navigation", "Sessions"),
            path: "/memory/sessions",
            icon: "ui:history"
          },
          %{label: dgettext("navigation", "Config"), path: "/memory/config", icon: "ui:sliders"}
        ]

      :plugins ->
        [
          %{
            label: dgettext("navigation", "Marketplace"),
            path: "/plugins/marketplace",
            icon: "ui:package"
          },
          %{
            label: dgettext("navigation", "Catalog"),
            path: "/plugins",
            match: :exact,
            icon: "ui:puzzle"
          },
          %{
            label: dgettext("navigation", "Craft"),
            path: "/plugins/craft",
            icon: "ui:wrench"
          },
          %{
            label: dgettext("navigation", "Upstreams"),
            path: "/plugins/upstreams",
            icon: "ui:git-branch"
          },
          %{
            label: dgettext("navigation", "Installations"),
            path: "/plugins/installations",
            icon: "ui:download"
          }
        ]

      :skill ->
        [
          %{
            label: dgettext("navigation", "Overview"),
            path: "/skills",
            match: :exact,
            icon: "ui:dashboard"
          },
          %{
            label: dgettext("navigation", "Skills"),
            path: "/skills/browse",
            icon: "ui:book-open"
          },
          %{label: dgettext("navigation", "Config"), path: "/skills/config", icon: "ui:settings"},
          %{
            label: dgettext("navigation", "Metadata"),
            path: "/skills/metadata",
            icon: "ui:tags"
          },
          %{
            label: dgettext("navigation", "Upstream"),
            path: "/skills/upstream",
            icon: "ui:cloud-download"
          },
          %{
            label: dgettext("navigation", "Draft"),
            path: "/skills/draft",
            icon: "ui:edit"
          },
          %{label: dgettext("navigation", "Upload"), path: "/skills/upload", icon: "ui:upload"}
        ]

      :auth ->
        [
          %{
            label: dgettext("navigation", "Overview"),
            path: "/auth/overview",
            icon: "ui:dashboard"
          },
          %{
            label: dgettext("navigation", "Sign-in Providers"),
            path: "/auth/federation",
            icon: "ui:sign-in"
          },
          %{
            id: "oauth",
            label: dgettext("navigation", "OAuth"),
            icon: "ui:shield-key",
            items: [
              %{
                label: dgettext("navigation", "Providers"),
                path: "/auth/oauth/providers",
                icon: "ui:sign-in"
              },
              %{
                label: dgettext("navigation", "Clients"),
                path: "/auth/oauth/clients",
                icon: "ui:api"
              },
              %{
                label: dgettext("navigation", "Client Policies"),
                path: "/auth/oauth/client-policies",
                icon: "ui:shield-check"
              },
              %{
                label: dgettext("navigation", "Tokens"),
                path: "/auth/oauth/tokens",
                icon: "ui:keyring"
              },
              %{
                label: dgettext("navigation", "Scopes"),
                path: "/auth/oauth/scopes",
                icon: "ui:list-check"
              },
              %{
                label: dgettext("navigation", "Protocol Support"),
                path: "/auth/oauth/protocol-support",
                icon: "ui:api"
              }
            ]
          },
          %{
            id: "rbac",
            label: dgettext("navigation", "RBAC"),
            icon: "ui:shield-key",
            items: [
              %{
                label: dgettext("navigation", "Users"),
                path: "/auth/rbac/users",
                icon: "ui:users"
              },
              %{
                label: dgettext("navigation", "Roles"),
                path: "/auth/rbac/roles",
                icon: "ui:user-settings"
              },
              %{
                label: dgettext("navigation", "Assignments"),
                path: "/auth/rbac/assignments",
                icon: "ui:list-check"
              }
            ]
          },
          %{label: dgettext("navigation", "Audit"), path: "/auth/audit", icon: "ui:logs"}
        ]

      :system ->
        [
          %{
            label: dgettext("navigation", "Config"),
            path: "/system/config",
            icon: "ui:sliders"
          },
          %{
            label: dgettext("navigation", "Clients"),
            path: "/system/clients",
            icon: "ui:users"
          },
          %{
            label: dgettext("navigation", "Endpoints"),
            path: "/system/endpoints",
            icon: "ui:connection"
          },
          %{
            label: dgettext("navigation", "Credentials"),
            path: "/system/credentials",
            icon: "ui:key"
          },
          %{
            label: dgettext("navigation", "Host Agents"),
            path: "/system/host-agents",
            icon: "ui:server"
          },
          %{
            id: "monitor",
            label: dgettext("navigation", "Monitor"),
            icon: "ui:monitor",
            items: [
              %{
                label: dgettext("navigation", "Plan Usage"),
                path: "/system/monitor/plans",
                icon: "ui:chart-donut"
              },
              %{
                label: dgettext("navigation", "API Usage"),
                path: "/system/monitor/api-usage",
                icon: "ui:chart-line"
              }
            ]
          },
          %{
            id: "diagnostics",
            label: dgettext("navigation", "Diagnostics"),
            icon: "ui:activity",
            items: [
              %{
                label: dgettext("navigation", "Issues"),
                path: "/system/diagnostics",
                match:
                  if(
                    String.starts_with?(current_path, [
                      "/system/diagnostics/issues/",
                      "/system/diagnostics/runs/"
                    ]),
                    do: :prefix,
                    else: :exact
                  ),
                icon: "ui:error-circle"
              },
              %{
                label: dgettext("navigation", "Collection Health"),
                path: "/system/diagnostics/health",
                icon: "ui:activity"
              },
              %{
                label: dgettext("navigation", "Analysis Settings"),
                path: "/system/diagnostics/settings",
                icon: "ui:settings"
              },
              %{
                label: dgettext("navigation", "Fix Verification"),
                path: "/system/diagnostics/resolutions",
                icon: "ui:check-circle"
              }
            ]
          },
          %{
            id: "log",
            label: dgettext("navigation", "Log"),
            icon: "ui:logs",
            items: [
              %{
                label: dgettext("navigation", "LLM Log"),
                path: "/system/logs/llm",
                icon: "ui:chart-line"
              },
              %{
                label: dgettext("navigation", "Image Logs"),
                path: "/system/logs/images",
                icon: "ui:image"
              },
              %{
                label: dgettext("navigation", "Audio Logs"),
                path: "/system/logs/audio",
                icon: "ui:user-voice"
              },
              %{
                label: dgettext("navigation", "Decision Logs"),
                path: "/system/logs/decisions",
                icon: "ui:git-branch"
              },
              %{
                label: dgettext("navigation", "Embedding Logs"),
                path: "/system/logs/embeddings",
                icon: "ui:chart-scatter"
              },
              %{
                label: dgettext("navigation", "MCP Log"),
                path: "/system/logs/mcp",
                icon: "ui:chart-bar"
              },
              %{
                label: dgettext("navigation", "Audit Log"),
                path: "/system/logs/audit",
                icon: "ui:logs"
              },
              %{
                label: dgettext("navigation", "Job"),
                path: "/system/logs/jobs",
                icon: "ui:workflow"
              },
              %{
                label: dgettext("navigation", "Sink"),
                path: "/system/logs/sinks",
                icon: "ui:layers"
              }
            ]
          }
        ]
    end
  end

  defp system_config_items do
    [
      public_accounts: %{
        label: dgettext("admin", "Public accounts"),
        path: ~p"/system/config/public-accounts",
        icon: "ui:users"
      },
      public_reads: %{
        label: dgettext("admin", "Public reads"),
        path: ~p"/system/config/public-reads",
        icon: "ui:globe"
      },
      mcp_tool_names: %{
        label: dgettext("admin", "MCP tool names"),
        path: ~p"/system/config/mcp-tool-names",
        icon: "ui:code"
      },
      api_usage: %{
        label: dgettext("admin", "API Usage fetching"),
        path: ~p"/system/config/api-usage",
        icon: "ui:chart-line"
      },
      secrethub: %{
        label: dgettext("admin", "SecretHub sync"),
        path: ~p"/system/config/secrethub",
        icon: "ui:key"
      },
      proxies: %{
        label: dgettext("navigation", "Proxies"),
        path: ~p"/system/config/proxies",
        icon: "ui:connection"
      },
      appearance: %{
        label: dgettext("navigation", "Appearance"),
        path: ~p"/system/config/appearance",
        icon: "ui:palette"
      }
    ]
  end

  def system_config_page(section) do
    item = Keyword.fetch!(system_config_items(), section)
    %{current_path: item.path, page_title: item.label}
  end

  defp system_config_links(assigns) do
    ~H"""
    <.dm_settings_list>
      <.dm_settings_section
        title={dgettext("admin", "Config sections")}
        class="text-sm max-md:[&>.settings-section-title]:sr-only"
      >
        <.dm_settings_link_tile
          :for={{_, item} <- system_config_items()}
          title={item.label}
          icon={item.icon}
          navigate={item.path}
          aria-current={item.path == @current_path && "page"}
          class={item.path == @current_path && "bg-primary-container text-on-primary-container hover:bg-primary-container"}
        />
      </.dm_settings_section>
    </.dm_settings_list>
    """
  end

  def left_nav_groups(current_path) do
    current_path
    |> left_nav_items()
    |> Enum.chunk_by(fn item -> if Map.has_key?(item, :items), do: item.label end)
    |> Enum.map(fn
      [%{items: items} = group] ->
        %{
          id: group.id,
          label: group.label,
          items: Enum.map(items, &left_menu_item/1)
        }

      items ->
        %{
          id: "links-" <> left_nav_item_id(hd(items)),
          label: left_nav_heading(current_path),
          items: Enum.map(items, &left_menu_item/1)
        }
    end)
  end

  def active_left_nav_id(current_path) do
    current_path
    |> left_nav_items()
    |> Enum.flat_map(fn item -> Map.get(item, :items, [item]) end)
    |> Enum.find_value("", fn item ->
      if active_left_nav?(current_path, item), do: left_nav_item_id(item)
    end)
  end

  defp left_menu_item(item) do
    %{id: left_nav_item_id(item), label: item.label, to: item.path, icon: item.icon}
  end

  defp left_nav_item_id(item) do
    item.path |> String.trim_leading("/") |> String.replace("/", "-")
  end

  def left_nav_heading(current_path) do
    case admin_section(current_path) do
      :dashboard -> dgettext("navigation", "Dashboard")
      :llama -> dgettext("navigation", "LLM Proxy")
      :mcp -> dgettext("navigation", "MCP Hub")
      :memory -> dgettext("navigation", "Memory")
      :skill -> dgettext("navigation", "Skills")
      :plugins -> dgettext("navigation", "Plugins")
      :auth -> dgettext("navigation", "Auth")
      :system -> dgettext("navigation", "System")
    end
  end

  def active_top_nav?(current_path, section) do
    admin_section(current_path) == section
  end

  def active_left_nav?(current_path, %{path: path, match: :exact}) do
    current_path == path
  end

  def active_left_nav?(current_path, %{path: path}) do
    active_left_nav?(current_path, path)
  end

  def active_left_nav?(current_path, path) do
    current_path == path or String.starts_with?(current_path, path <> "/")
  end

  defp admin_section(current_path) do
    cond do
      String.starts_with?(current_path, "/dashboard") -> :dashboard
      String.starts_with?(current_path, "/llama") -> :llama
      String.starts_with?(current_path, "/mcp") -> :mcp
      String.starts_with?(current_path, "/memory") -> :memory
      String.starts_with?(current_path, "/plugins") -> :plugins
      skill_path?(current_path) -> :skill
      String.starts_with?(current_path, "/auth") -> :auth
      String.starts_with?(current_path, "/system") -> :system
      true -> :dashboard
    end
  end

  defp skill_path?(current_path) do
    current_path == "/skill" or current_path == "/skills" or
      String.starts_with?(current_path, "/skills/")
  end
end
