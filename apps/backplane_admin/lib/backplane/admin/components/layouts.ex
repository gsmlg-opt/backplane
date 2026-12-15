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
            icon: "view-dashboard-outline",
            items: [
              %{
                label: dgettext("navigation", "Overview"),
                path: "/dashboard/overview",
                icon: "view-dashboard-outline",
                match: :exact
              },
              %{
                label: dgettext("navigation", "LLM Usage"),
                path: "/dashboard/usage/llm",
                icon: "chart-line"
              },
              %{
                label: dgettext("navigation", "Image Usage"),
                path: "/dashboard/usage/images",
                icon: "image-outline"
              },
              %{
                label: dgettext("navigation", "Audio Usage"),
                path: "/dashboard/usage/audio",
                icon: "account-voice"
              },
              %{
                label: dgettext("navigation", "Decision Usage"),
                path: "/dashboard/usage/decisions",
                icon: "source-branch"
              },
              %{
                label: dgettext("navigation", "Embedding Usage"),
                path: "/dashboard/usage/embeddings",
                icon: "vector-point"
              },
              %{
                label: dgettext("navigation", "MCP Usage"),
                path: "/dashboard/usage/mcp",
                icon: "chart-bar"
              },
              %{
                label: dgettext("navigation", "Client Usage"),
                path: "/dashboard/usage/clients",
                icon: "account-chart"
              }
            ]
          },
          %{
            label: dgettext("navigation", "Plan Usage"),
            path: "/dashboard/usage/plans",
            icon: "chart-donut"
          },
          %{
            label: dgettext("navigation", "API Usage"),
            path: "/dashboard/usage/api",
            icon: "chart-line"
          }
        ]

      :llama ->
        [
          %{label: dgettext("navigation", "Providers"), path: "/llama/providers", icon: "cloud"},
          %{
            label: dgettext("navigation", "LLM"),
            path: "/llama/llm",
            icon: "message-text-outline"
          },
          %{
            label: dgettext("navigation", "Model Alias"),
            path: "/llama/model-aliases",
            icon: "tune-vertical"
          },
          %{
            label: dgettext("navigation", "Codex Catalog"),
            path: "/llama/codex-catalog",
            icon: "robot-outline"
          },
          %{
            label: dgettext("navigation", "Session Titles"),
            path: "/llama/titles",
            icon: "format-title"
          },
          %{
            label: dgettext("navigation", "Decisions"),
            path: "/llama/openai/decisions",
            icon: "source-branch"
          },
          %{
            label: dgettext("navigation", "Images"),
            path: "/llama/openai/images",
            icon: "image-outline"
          },
          %{
            label: dgettext("navigation", "Embeddings"),
            path: "/llama/embedding",
            icon: "vector-point"
          },
          %{
            label: dgettext("navigation", "Text to Speech"),
            path: "/llama/openai/speech",
            icon: "account-voice"
          },
          %{
            label: dgettext("navigation", "Transcription"),
            path: "/llama/openai/transcription",
            icon: "microphone"
          },
          %{
            label: dgettext("navigation", "Realtime"),
            path: "/llama/openai/realtime",
            icon: "broadcast"
          },
          %{
            label: dgettext("navigation", "Live"),
            path: "/llama/openai/live",
            icon: "waveform"
          }
        ]

      :mcp ->
        [
          %{label: dgettext("navigation", "Managed MCP"), path: "/mcp/managed", icon: "server"},
          %{
            label: dgettext("navigation", "Upstream MCP"),
            path: "/mcp/upstreams",
            icon: "application-braces"
          },
          %{label: dgettext("navigation", "Host Agent MCP"), path: "/mcp/agent", icon: "robot"},
          %{
            label: dgettext("navigation", "MCP Inspector"),
            path: "/mcp/inspector",
            icon: "magnify-scan"
          }
        ]

      :memory ->
        [
          %{
            label: dgettext("navigation", "Overview"),
            path: "/memory",
            match: :exact,
            icon: "brain"
          },
          %{
            label: dgettext("navigation", "Records"),
            path: "/memory/records",
            icon: "notebook-outline"
          },
          %{
            label: dgettext("navigation", "Events"),
            path: "/memory/events",
            icon: "timeline-clock-outline"
          },
          %{
            label: dgettext("navigation", "Sessions"),
            path: "/memory/sessions",
            icon: "account-clock-outline"
          },
          %{label: dgettext("navigation", "Config"), path: "/memory/config", icon: "tune-variant"}
        ]

      :plugins ->
        [
          %{
            label: dgettext("navigation", "Marketplace"),
            path: "/plugins/marketplace",
            icon: "storefront-outline"
          },
          %{
            label: dgettext("navigation", "Catalog"),
            path: "/plugins",
            match: :exact,
            icon: "puzzle-outline"
          },
          %{
            label: dgettext("navigation", "Craft"),
            path: "/plugins/craft",
            icon: "hammer-wrench"
          },
          %{
            label: dgettext("navigation", "Upstreams"),
            path: "/plugins/upstreams",
            icon: "source-repository"
          }
        ]

      :skill ->
        [
          %{
            label: dgettext("navigation", "Overview"),
            path: "/skills",
            match: :exact,
            icon: "view-dashboard-outline"
          },
          %{
            label: dgettext("navigation", "Skills"),
            path: "/skills/browse",
            icon: "book-open-variant"
          },
          %{label: dgettext("navigation", "Config"), path: "/skills/config", icon: "cog-outline"},
          %{
            label: dgettext("navigation", "Metadata"),
            path: "/skills/metadata",
            icon: "tag-multiple"
          },
          %{
            label: dgettext("navigation", "Upstream"),
            path: "/skills/upstream",
            icon: "cloud-download"
          },
          %{
            label: dgettext("navigation", "Draft"),
            path: "/skills/draft",
            icon: "pencil-box-outline"
          },
          %{label: dgettext("navigation", "Upload"), path: "/skills/upload", icon: "upload"}
        ]

      :auth ->
        [
          %{
            label: dgettext("navigation", "Overview"),
            path: "/auth/overview",
            icon: "view-dashboard-outline"
          },
          %{
            label: dgettext("navigation", "Sign-in Providers"),
            path: "/auth/federation",
            icon: "account-switch"
          },
          %{
            id: "oauth",
            label: dgettext("navigation", "OAuth"),
            icon: "shield-key",
            items: [
              %{
                label: dgettext("navigation", "Providers"),
                path: "/auth/oauth/providers",
                icon: "account-switch"
              },
              %{
                label: dgettext("navigation", "Clients"),
                path: "/auth/oauth/clients",
                icon: "application-braces"
              },
              %{
                label: dgettext("navigation", "Client Policies"),
                path: "/auth/oauth/client-policies",
                icon: "shield-check"
              },
              %{
                label: dgettext("navigation", "Tokens"),
                path: "/auth/oauth/tokens",
                icon: "key-chain"
              },
              %{
                label: dgettext("navigation", "Scopes"),
                path: "/auth/oauth/scopes",
                icon: "format-list-checks"
              },
              %{
                label: dgettext("navigation", "Protocol Support"),
                path: "/auth/oauth/protocol-support",
                icon: "protocol"
              }
            ]
          },
          %{
            id: "rbac",
            label: dgettext("navigation", "RBAC"),
            icon: "account-key",
            items: [
              %{
                label: dgettext("navigation", "Users"),
                path: "/auth/rbac/users",
                icon: "account-group"
              },
              %{
                label: dgettext("navigation", "Roles"),
                path: "/auth/rbac/roles",
                icon: "account-cog"
              },
              %{
                label: dgettext("navigation", "Assignments"),
                path: "/auth/rbac/assignments",
                icon: "account-multiple-check"
              }
            ]
          },
          %{label: dgettext("navigation", "Audit"), path: "/auth/audit", icon: "text-box-search"}
        ]

      :system ->
        [
          %{
            label: dgettext("navigation", "Config"),
            path: "/system/config",
            icon: "tune-variant"
          },
          %{
            label: dgettext("navigation", "Clients"),
            path: "/system/clients",
            icon: "account-group"
          },
          %{
            label: dgettext("navigation", "Endpoints"),
            path: "/system/endpoints",
            icon: "lan-connect"
          },
          %{
            label: dgettext("navigation", "Credentials"),
            path: "/system/credentials",
            icon: "key-variant"
          },
          %{
            label: dgettext("navigation", "Host Agents"),
            path: "/system/host-agents",
            icon: "server"
          },
          %{
            id: "monitor",
            label: dgettext("navigation", "Monitor"),
            icon: "monitor-eye",
            items: [
              %{
                label: dgettext("navigation", "Plan Usage"),
                path: "/system/monitor/plans",
                icon: "chart-donut"
              },
              %{
                label: dgettext("navigation", "API Usage"),
                path: "/system/monitor/api-usage",
                icon: "chart-line"
              }
            ]
          },
          %{
            id: "diagnostics",
            label: dgettext("navigation", "Diagnostics"),
            icon: "pulse",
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
                icon: "alert-circle-outline"
              },
              %{
                label: dgettext("navigation", "Collection Health"),
                path: "/system/diagnostics/health",
                icon: "heart-pulse"
              },
              %{
                label: dgettext("navigation", "Analysis Settings"),
                path: "/system/diagnostics/settings",
                icon: "cog-outline"
              },
              %{
                label: dgettext("navigation", "Fix Verification"),
                path: "/system/diagnostics/resolutions",
                icon: "check-decagram-outline"
              }
            ]
          },
          %{
            id: "log",
            label: dgettext("navigation", "Log"),
            icon: "text-box-search",
            items: [
              %{
                label: dgettext("navigation", "LLM Log"),
                path: "/system/logs/llm",
                icon: "chart-line"
              },
              %{
                label: dgettext("navigation", "Image Logs"),
                path: "/system/logs/images",
                icon: "image-outline"
              },
              %{
                label: dgettext("navigation", "Audio Logs"),
                path: "/system/logs/audio",
                icon: "account-voice"
              },
              %{
                label: dgettext("navigation", "Decision Logs"),
                path: "/system/logs/decisions",
                icon: "source-branch"
              },
              %{
                label: dgettext("navigation", "Embedding Logs"),
                path: "/system/logs/embeddings",
                icon: "vector-point"
              },
              %{
                label: dgettext("navigation", "MCP Log"),
                path: "/system/logs/mcp",
                icon: "chart-bar"
              },
              %{
                label: dgettext("navigation", "Audit Log"),
                path: "/system/logs/audit",
                icon: "text-box-search-outline"
              },
              %{
                label: dgettext("navigation", "Job"),
                path: "/system/logs/jobs",
                icon: "cog-clockwise"
              },
              %{label: dgettext("navigation", "Sink"), path: "/system/logs/sinks", icon: "pipe"}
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
        icon: "account-group-outline"
      },
      public_reads: %{
        label: dgettext("admin", "Public reads"),
        path: ~p"/system/config/public-reads",
        icon: "earth"
      },
      mcp_tool_names: %{
        label: dgettext("admin", "MCP tool names"),
        path: ~p"/system/config/mcp-tool-names",
        icon: "code-tags"
      },
      api_usage: %{
        label: dgettext("admin", "API Usage fetching"),
        path: ~p"/system/config/api-usage",
        icon: "chart-line"
      },
      secrethub: %{
        label: dgettext("admin", "SecretHub sync"),
        path: ~p"/system/config/secrethub",
        icon: "key-variant"
      },
      proxies: %{
        label: dgettext("navigation", "Proxies"),
        path: ~p"/system/config/proxies",
        icon: "lan-connect"
      },
      appearance: %{
        label: dgettext("navigation", "Appearance"),
        path: ~p"/system/config/appearance",
        icon: "palette-outline"
      }
    ]
  end

  def system_config_page(section) do
    item = Keyword.fetch!(system_config_items(), section)
    %{current_path: item.path, page_title: item.label}
  end

  defp system_config_links(assigns) do
    ~H"""
    <div class="grid grid-cols-2 gap-1 sm:grid-cols-3 md:grid-cols-1">
      <.link
        :for={{_, item} <- system_config_items()}
        navigate={item.path}
        aria-current={item.path == @current_path && "page"}
        class={[
          "flex min-h-10 items-center gap-2 rounded-[var(--radius-sm)] px-2 py-2 text-sm font-medium no-underline md:px-3",
          "focus-visible:outline-2 focus-visible:outline-offset-1 focus-visible:outline-primary",
          if(item.path == @current_path,
            do: "bg-primary text-primary-content",
            else: "text-on-surface-variant hover:bg-surface-container-high hover:text-on-surface"
          )
        ]}
      >
        <.dm_mdi name={item.icon} class="h-4 w-4 shrink-0" aria-hidden="true" />
        {item.label}
      </.link>
    </div>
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
