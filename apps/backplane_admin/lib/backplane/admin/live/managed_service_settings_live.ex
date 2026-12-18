defmodule Backplane.Admin.ManagedServiceSettingsLive do
  use Backplane.Admin, :live_view

  import Backplane.Admin.Components.OutboundProxySelect

  alias Backplane.OutboundProxies
  alias Backplane.Settings
  alias Backplane.Settings.Credentials

  @services [
    %{
      module: Backplane.Services.Day,
      name: "Day",
      prefix: "day"
    },
    %{
      module: Backplane.Services.Web,
      name: "Web",
      prefix: "web"
    },
    %{
      module: Backplane.Services.Math,
      name: "Math",
      prefix: "math"
    }
  ]

  @search_backends [
    %{id: "exa", label: "Exa", default_enabled: true, base_url: "https://api.exa.ai"},
    %{id: "tavily", label: "Tavily", default_enabled: true, base_url: "https://api.tavily.com"},
    %{id: "ollama", label: "Ollama", default_enabled: false, base_url: "https://ollama.com"},
    %{
      id: "minimax",
      label: "MiniMax",
      default_enabled: false,
      base_url: "https://api.minimaxi.com"
    }
  ]
  @fetch_backends [%{id: "direct"}, %{id: "firecrawl"}]
  @proxy_backends Enum.map(@fetch_backends, &("web_fetch." <> &1.id)) ++
                    Enum.map(@search_backends, &("web_search." <> &1.id)) ++ ["web_x_search"]
  @firecrawl_base_url "https://api.firecrawl.dev"

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       current_path: "/mcp/managed",
       loading: true,
       active_tab: "debug",
       service: nil,
       tools: [],
       tool_options: [],
       debug_tool_name: nil,
       debug_arguments: "",
       debug_result_text: nil,
       debug_error: nil,
       debug_backend: nil,
       debug_query: "",
       debug_result: nil
     )}
  end

  @impl true
  def handle_params(%{"prefix" => prefix} = params, _uri, socket) do
    case find_service(prefix) do
      nil ->
        {:noreply,
         socket
         |> put_flash(
           :error,
           dgettext("errors", "Unknown managed service: %{prefix}", prefix: prefix)
         )
         |> push_navigate(to: ~p"/mcp/managed")}

      service ->
        {:noreply,
         socket
         |> assign(service: service, current_path: "/mcp/managed/#{prefix}")
         |> assign(active_tab: active_tab(params["tab"], service))
         |> load_settings()}
    end
  end

  @impl true
  def handle_event(
        "save",
        %{"settings" => params},
        %{assigns: %{service: %{prefix: "web"}}} = socket
      ) do
    case save_web_search_settings(params) do
      :ok ->
        Backplane.Admin.Audit.record("managed_service.update", "managed_service", "web")

        {:noreply,
         socket
         |> put_flash(:info, dgettext("admin", "Web settings saved"))
         |> load_settings()}

      {:error, message} ->
        {:noreply, put_flash(socket, :error, message)}
    end
  end

  def handle_event("select_debug_tool", %{"debug" => params}, socket) do
    tool_names = Enum.map(socket.assigns.tools, & &1.name)
    selected_name = selected_tool_name(params["tool_name"], tool_names)

    arguments =
      if selected_name == socket.assigns.debug_tool_name do
        params["arguments"] || socket.assigns.debug_arguments
      else
        sample_arguments(selected_name)
      end

    {:noreply,
     assign(socket,
       debug_tool_name: selected_name,
       debug_arguments: arguments
     )}
  end

  def handle_event("debug_tool", %{"debug" => params}, socket) do
    tool_name = params["tool_name"]
    arguments = params["arguments"] || "{}"

    with {:ok, tool} <- find_tool(socket.assigns.tools, tool_name),
         {:ok, decoded_arguments} <- decode_arguments(arguments),
         {:ok, result} <- call_tool(tool, decoded_arguments) do
      {:noreply,
       assign(socket,
         debug_tool_name: tool.name,
         debug_arguments: arguments,
         debug_result_text: format_value(result),
         debug_error: nil
       )}
    else
      {:error, message} ->
        {:noreply,
         assign(socket,
           debug_tool_name: tool_name,
           debug_arguments: arguments,
           debug_result_text: nil,
           debug_error: to_string(message)
         )}
    end
  end

  defp load_settings(%{assigns: %{service: service}} = socket) do
    tools = service.module.tools()
    tool_names = Enum.map(tools, & &1.name)
    debug_tool_name = selected_tool_name(socket.assigns[:debug_tool_name], tool_names)
    debug_arguments = debug_arguments_for_load(socket, debug_tool_name, tool_names)

    socket
    |> assign(
      loading: false,
      tools: tools,
      tool_options: Enum.map(tools, &{&1.name, &1.name}),
      debug_tool_name: debug_tool_name,
      debug_arguments: debug_arguments
    )
    |> maybe_load_web_search_settings()
  end

  defp maybe_load_web_search_settings(%{assigns: %{service: %{prefix: "web"}}} = socket) do
    configured_backend =
      Settings.get("services.web_search.default_backend")
      |> normalize_search_backend()

    default_backend =
      if configured_backend in search_backend_ids() do
        configured_backend
      else
        "exa"
      end

    credentials = Credentials.list()
    credential_names = credentials |> Enum.map(& &1.name) |> MapSet.new()
    x_search_credential = configured_x_search_credential() || ""
    firecrawl_credential = configured_setting("services.web_fetch.firecrawl.credential") || ""
    firecrawl_configured? = credential_exists?(firecrawl_credential, credential_names)

    x_search_configured? = credential_exists?(x_search_credential, credential_names)

    assign(socket,
      proxy_options: Enum.map(OutboundProxies.list(), &{&1.id, &1.name}),
      proxy_ids:
        Map.new(@proxy_backends, fn backend ->
          {backend, OutboundProxies.binding_id(proxy_binding_key(backend))}
        end),
      fetch_default_backend:
        configured_choice("services.web_fetch.default_backend", fetch_backend_ids(), "direct"),
      fetch_backend_options: Enum.map(@fetch_backends, &{&1.id, fetch_backend_label(&1.id)}),
      firecrawl_base_url:
        configured_setting("services.web_fetch.firecrawl.base_url") || @firecrawl_base_url,
      firecrawl_credential: firecrawl_credential,
      firecrawl_configured?: firecrawl_configured?,
      firecrawl_credential_options:
        credential_options(credentials, firecrawl_credential, firecrawl_configured?),
      default_backend: default_backend,
      backend_options: search_backend_options(),
      debug_backend: socket.assigns[:debug_backend] || default_backend,
      backends:
        Enum.map(@search_backends, &load_search_backend(&1, credentials, credential_names)),
      x_search_credential: x_search_credential,
      x_search_configured?: x_search_configured?,
      x_search_credential_options:
        credential_options(credentials, x_search_credential, x_search_configured?),
      x_search_model: configured_x_search_model()
    )
  end

  defp maybe_load_web_search_settings(socket), do: socket

  defp load_search_backend(backend, credentials, credential_names) do
    credential = configured_credential(backend.id) || ""
    exists? = credential_exists?(credential, credential_names)

    backend
    |> Map.put(:enabled, configured_backend_enabled?(backend))
    |> Map.put(
      :configured_base_url,
      configured_setting("services.web_search.#{backend.id}.base_url") || backend.base_url
    )
    |> Map.put(:configured_credential, credential)
    |> Map.put(:configured?, exists?)
    |> Map.put(:credential_options, credential_options(credentials, credential, exists?))
  end

  defp save_web_search_settings(params) do
    selections = Map.get(params, "proxies", %{})

    with {:ok, settings} <- validate_web_settings(params),
         true <- is_map(selections),
         :ok <- Settings.set_with_proxy_bindings(settings, proxy_bindings(selections)) do
      :ok
    else
      {:error, message} when is_binary(message) ->
        {:error, message}

      {:error, :outbound_proxy_unavailable} ->
        {:error, dgettext("errors", "Selected outbound proxy is unavailable")}

      _ ->
        {:error, dgettext("errors", "Could not save web settings")}
    end
  end

  defp validate_web_settings(params) do
    with {:ok, fetch_settings} <- validate_fetch_settings(params["fetch"] || %{}),
         {:ok, default_backend} <- parse_search_backend(params["default_backend"]),
         {:ok, backend_settings} <- validate_search_backends(params["backends"] || %{}),
         :ok <- validate_default_backend_enabled(default_backend, backend_settings),
         {:ok, x_search_settings} <- validate_x_search_settings(params["x_search"] || %{}) do
      {:ok,
       fetch_settings ++
         [{"services.web_search.default_backend", default_backend}] ++
         backend_settings ++ x_search_settings}
    end
  end

  defp validate_fetch_settings(params) when is_map(params) do
    firecrawl = params["firecrawl"] || %{}

    with {:ok, default_backend} <-
           parse_choice(params["default_backend"], fetch_backend_ids()),
         {:ok, base_url} <- parse_base_url(firecrawl["base_url"], "Firecrawl"),
         {:ok, credential} <- parse_credential(firecrawl["credential"], "Firecrawl") do
      {:ok,
       [
         {"services.web_fetch.default_backend", default_backend},
         {"services.web_fetch.firecrawl.base_url", base_url},
         {"services.web_fetch.firecrawl.credential", credential}
       ]}
    end
  end

  defp validate_fetch_settings(_params),
    do: {:error, dgettext("errors", "Fetch settings were not submitted correctly")}

  defp parse_search_backend(value) do
    backend = normalize_search_backend(value)

    if backend in search_backend_ids() do
      {:ok, backend}
    else
      {:error, dgettext("errors", "Choose a supported web search backend")}
    end
  end

  defp validate_search_backends(params) when is_map(params) do
    Enum.reduce_while(@search_backends, {:ok, []}, fn backend, {:ok, settings} ->
      backend_params = params[backend.id] || %{}

      with {:ok, base_url} <- parse_base_url(backend_params["base_url"], backend.label),
           {:ok, credential} <- parse_credential(backend_params["credential"], backend.label) do
        backend_settings = [
          {"services.web_search.#{backend.id}.enabled", truthy?(backend_params["enabled"])},
          {"services.web_search.#{backend.id}.base_url", base_url},
          {"services.web_search.#{backend.id}.credential", credential}
        ]

        {:cont, {:ok, settings ++ backend_settings}}
      else
        {:error, message} -> {:halt, {:error, message}}
      end
    end)
  end

  defp validate_search_backends(_params),
    do: {:error, dgettext("errors", "Search backend settings were not submitted correctly")}

  defp validate_default_backend_enabled(default_backend, settings) do
    key = "services.web_search.#{default_backend}.enabled"

    enabled? =
      case List.keyfind(settings, key, 0) do
        {^key, value} -> value
        nil -> false
      end

    if enabled?,
      do: :ok,
      else: {:error, dgettext("errors", "The default web search backend must be enabled")}
  end

  defp validate_x_search_settings(params) when is_map(params) do
    with {:ok, credential} <- parse_credential(params["credential"], "xAI X Search") do
      model = empty_to_nil(params["model"])

      {:ok,
       [
         {"services.web_x_search.credential", credential},
         {"services.web_x_search.model", model}
       ]}
    end
  end

  defp validate_x_search_settings(_params),
    do: {:error, dgettext("errors", "X Search settings were not submitted correctly")}

  defp proxy_binding_key(backend), do: "services.#{backend}.outbound_proxy_id"

  defp proxy_bindings(selections) do
    selections
    |> Map.take(@proxy_backends)
    |> Map.new(fn {backend, id} -> {proxy_binding_key(backend), id} end)
  end

  defp parse_choice(value, choices) do
    normalized = normalize_search_backend(value)

    if normalized in choices,
      do: {:ok, normalized},
      else: {:error, dgettext("errors", "Choose a supported web fetch backend")}
  end

  defp parse_base_url(value, label) do
    base_url = normalize_credential(value)

    case URI.parse(base_url) do
      %URI{scheme: scheme, host: host}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        {:ok, String.trim_trailing(base_url, "/")}

      _ ->
        {:error,
         dgettext("errors", "%{label} base URL must be an absolute HTTP(S) URL", label: label)}
    end
  end

  defp parse_credential(value, label) do
    credential = normalize_credential(value)

    cond do
      credential == "" ->
        {:ok, nil}

      Credentials.exists?(credential) ->
        {:ok, credential}

      true ->
        {:error,
         dgettext("errors", "%{label} credential is not in the credential store", label: label)}
    end
  end

  defp configured_choice(key, choices, fallback) do
    value = configured_setting(key)
    if value in choices, do: value, else: fallback
  end

  defp configured_setting(key) do
    case Settings.get(key) do
      value when is_binary(value) and value != "" -> String.trim(value)
      _ -> nil
    end
  end

  defp configured_backend_enabled?(backend) do
    case Settings.get("services.web_search.#{backend.id}.enabled") do
      nil -> backend.default_enabled
      true -> true
      _ -> false
    end
  end

  defp credential_exists?(credential, credential_names),
    do: credential != "" and MapSet.member?(credential_names, credential)

  defp truthy?(value), do: value in [true, "true", "on", "1"]

  defp empty_to_nil(value) do
    case normalize_credential(value) do
      "" -> nil
      normalized -> normalized
    end
  end

  defp credential_options(credentials, selected, selected_exists?) do
    options =
      [{"", dgettext("admin", "Select a credential...")}] ++
        Enum.map(credentials, fn credential -> {credential.name, credential.name} end)

    if selected != "" and not selected_exists? do
      options ++ [{selected, dgettext("admin", "%{name} (missing)", name: selected)}]
    else
      options
    end
  end

  defp configured_credential(backend) do
    case Settings.get("services.web_search.#{backend}.credential") do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> nil
          trimmed -> trimmed
        end

      _ ->
        nil
    end
  end

  defp configured_x_search_credential do
    case Settings.get("services.web_x_search.credential") do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> nil
          trimmed -> trimmed
        end

      _ ->
        nil
    end
  end

  defp configured_x_search_model do
    case Settings.get("services.web_x_search.model") do
      value when is_binary(value) and value != "" -> String.trim(value)
      _ -> "grok-4.3"
    end
  end

  defp find_tool(tools, tool_name) do
    case Enum.find(tools, &(&1.name == tool_name)) do
      nil -> {:error, dgettext("errors", "Choose a managed tool")}
      tool -> {:ok, tool}
    end
  end

  defp decode_arguments(arguments) do
    case Formata.JSON.decode(arguments) do
      {:ok, decoded} when is_map(decoded) ->
        {:ok, decoded}

      {:ok, _decoded} ->
        {:error, dgettext("errors", "Arguments must be a JSON object")}

      {:error, [error | _]} ->
        {:error,
         dgettext("errors", "Invalid JSON arguments: %{reason}", reason: Exception.message(error))}
    end
  end

  defp call_tool(%{handler: handler}, arguments) when is_function(handler, 1) do
    case handler.(arguments) do
      {:ok, result} -> {:ok, result}
      {:error, %{message: message}} -> {:error, message}
      {:error, reason} -> {:error, inspect(reason)}
      other -> {:ok, other}
    end
  end

  defp selected_tool_name(current, tool_names) do
    cond do
      current in tool_names -> current
      tool_names != [] -> List.first(tool_names)
      true -> nil
    end
  end

  defp debug_arguments_for_load(socket, debug_tool_name, tool_names) do
    if socket.assigns[:debug_tool_name] in tool_names and
         is_binary(socket.assigns[:debug_arguments]) do
      socket.assigns.debug_arguments
    else
      sample_arguments(debug_tool_name)
    end
  end

  defp selected_tool(tools, tool_name) do
    Enum.find(tools, &(&1.name == tool_name)) || List.first(tools)
  end

  defp tool_schema_text(nil), do: "{}"

  defp tool_schema_text(tool) do
    tool
    |> Map.get(:input_schema, %{})
    |> format_value()
  end

  defp sample_arguments("day::now"), do: format_value(%{"timezone" => "Etc/UTC"})

  defp sample_arguments("day::format"),
    do:
      format_value(%{
        "datetime" => "2026-05-11T00:00:00Z",
        "format" => "YYYY-MM-DD",
        "timezone" => "Etc/UTC"
      })

  defp sample_arguments("day::parse"), do: format_value(%{"input" => "2026-05-11T00:00:00Z"})

  defp sample_arguments("day::diff"),
    do:
      format_value(%{
        "from" => "2026-05-11T00:00:00Z",
        "to" => "2026-05-12T00:00:00Z",
        "unit" => "day"
      })

  defp sample_arguments("web::fetch"), do: format_value(%{"url" => "https://example.com"})

  defp sample_arguments("web::search"),
    do: format_value(%{"query" => "elixir programming language", "max_results" => 5})

  defp sample_arguments("web::x_search"),
    do: format_value(%{"query" => "What are people saying about xAI on X?"})

  defp sample_arguments("math::evaluate"), do: format_value(%{"expr" => "2 * (3 + 4)"})
  defp sample_arguments(_tool_name), do: "{}"

  defp format_value(value) do
    Formata.JSON.encode!(value, pretty: true)
  rescue
    _ -> inspect(value, pretty: true, limit: :infinity)
  end

  defp normalize_search_backend(value) when is_binary(value) do
    value
    |> String.downcase()
    |> String.replace("-", "_")
  end

  defp normalize_search_backend(_value), do: nil

  defp normalize_credential(value) when is_binary(value), do: String.trim(value)
  defp normalize_credential(_value), do: ""

  defp active_tab("settings", %{prefix: "web"}), do: "settings"
  defp active_tab("debug", _service), do: "debug"
  defp active_tab(_tab, %{prefix: "web"}), do: "settings"
  defp active_tab(_tab, _service), do: "debug"

  defp service_description("day"), do: dgettext("admin", "Date/time utilities")

  defp service_description("web"),
    do: dgettext("admin", "Fetch HTTP(S) pages, search the web, and search X")

  defp service_description("math"),
    do: dgettext("admin", "Evaluate math expressions with the native math engine")

  defp fetch_backend_label("direct"), do: dgettext("admin", "Direct")
  defp fetch_backend_label("firecrawl"), do: "Firecrawl"

  defp find_service(prefix), do: Enum.find(@services, &(&1.prefix == prefix))
  defp fetch_backend_ids, do: Enum.map(@fetch_backends, & &1.id)
  defp search_backend_ids, do: Enum.map(@search_backends, & &1.id)
  defp search_backend_options, do: Enum.map(@search_backends, &{&1.id, &1.label})

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <div class="mb-6 flex items-center gap-3">
        <.dm_btn variant="link" size="sm" phx-click={JS.navigate(~p"/mcp/managed")}>
          <.dm_icon name="ui:arrow-left" class="size-4" />
          {dgettext("navigation", "Managed Services")}
        </.dm_btn>
        <div>
          <h1 class="text-2xl font-bold">{dgettext("admin", "%{name} Settings", name: @service.name)}</h1>
          <p class="text-sm text-on-surface-variant">{service_description(@service.prefix)}</p>
        </div>
      </div>

      <div class="tabs tabs-lifted mb-4" role="tablist">
        <.link
          :if={@service.prefix == "web"}
          patch={~p"/mcp/managed/#{@service.prefix}?tab=settings"}
          class={["tab tab-lg", @active_tab == "settings" && "tab-active"]}
          role="tab"
          aria-selected={@active_tab == "settings"}
        >
          {dgettext("common", "Settings")}
        </.link>
        <.link
          patch={~p"/mcp/managed/#{@service.prefix}?tab=debug"}
          class={["tab tab-lg", @active_tab == "debug" && "tab-active"]}
          role="tab"
          aria-selected={@active_tab == "debug"}
        >
          {dgettext("common", "Debug")}
        </.link>
      </div>

      <.render_web_search_settings_tab :if={@active_tab == "settings"} {assigns} />
      <.render_debug_tab :if={@active_tab == "debug"} {assigns} />
    </div>
    """
  end

  defp render_web_search_settings_tab(assigns) do
    ~H"""
    <form id="web-search-settings-form" phx-submit="save" class="space-y-4">
      <.dm_settings_list id="web-search-settings">
        <.dm_settings_section id="web-fetch-settings" title={dgettext("admin", "Fetch Backend")}>
          <.dm_settings_tile title={dgettext("admin", "Default Backend")}>
            <.dm_select id="web-fetch-default-backend" name="settings[fetch][default_backend]"
              label={dgettext("admin", "Default Backend")} label_class="sr-only"
              options={@fetch_backend_options} value={@fetch_default_backend} />
          </.dm_settings_tile>
          <.dm_settings_tile title={dgettext("admin", "Direct fetch outbound proxy")}>
            <.outbound_proxy_select id="web-fetch-direct-proxy" name="settings[proxies][web_fetch.direct]"
              label={dgettext("admin", "Direct fetch outbound proxy")} label_class="sr-only"
              value={@proxy_ids["web_fetch.direct"]} options={@proxy_options} />
          </.dm_settings_tile>
          <.dm_settings_tile title={dgettext("admin", "Firecrawl Base URL")} stacked>
            <div class="w-full min-w-0">
              <.dm_input id="web-fetch-firecrawl-base-url" name="settings[fetch][firecrawl][base_url]"
                label={dgettext("admin", "Firecrawl Base URL")} label_class="sr-only" value={@firecrawl_base_url} />
            </div>
          </.dm_settings_tile>
          <.dm_settings_tile title={dgettext("admin", "Firecrawl Credential")}>
            <.dm_select id="web-fetch-firecrawl-credential" name="settings[fetch][firecrawl][credential]"
              label={dgettext("admin", "Firecrawl Credential")} label_class="sr-only"
              options={@firecrawl_credential_options} value={@firecrawl_credential} />
          </.dm_settings_tile>
          <.dm_settings_tile title={dgettext("admin", "Firecrawl outbound proxy")}>
            <.outbound_proxy_select id="web-fetch-firecrawl-proxy" name="settings[proxies][web_fetch.firecrawl]"
              label={dgettext("admin", "Firecrawl outbound proxy")} label_class="sr-only"
              value={@proxy_ids["web_fetch.firecrawl"]} options={@proxy_options} />
          </.dm_settings_tile>
        </.dm_settings_section>

        <.dm_settings_section id="web-search-defaults" title={dgettext("admin", "Search Backends")}>
          <:description_content>
            {dgettext("admin", "Exa and Tavily provide advanced search. Ollama and MiniMax are disabled-by-default backup backends.")}
            {dgettext("admin", "Add or rotate API keys in")}
            <.link navigate={~p"/system/credentials"} class="link">{dgettext("navigation", "System > Credentials")}</.link>.
          </:description_content>
          <.dm_settings_tile title={dgettext("admin", "Default Backend")}>
            <.dm_select id="web-search-default-backend" name="settings[default_backend]"
              label={dgettext("admin", "Default Backend")} label_class="sr-only"
              options={@backend_options} value={@default_backend} />
          </.dm_settings_tile>
        </.dm_settings_section>

        <.dm_settings_section :for={backend <- @backends} id={"web-search-settings-#{backend.id}"} title={backend.label} heading_level={3}>
          <.dm_settings_switch_tile id={"web-search-enabled-#{backend.id}"}
            title={dgettext("admin", "Enable %{backend}", backend: backend.label)}
            description={dgettext("admin", "Changes apply when you save settings.")}
            name={"settings[backends][#{backend.id}][enabled]"} checked={backend.enabled} />
          <.dm_settings_tile title={dgettext("admin", "Credential status")}>
            <.dm_badge variant={if backend.configured?, do: "success", else: "ghost"}>
              {if backend.configured?, do: dgettext("admin", "Configured"), else: dgettext("admin", "No credential")}
            </.dm_badge>
          </.dm_settings_tile>
          <.dm_settings_tile title={dgettext("admin", "Base URL")} stacked>
            <div class="w-full min-w-0">
              <.dm_input id={"web-search-base-url-#{backend.id}"} name={"settings[backends][#{backend.id}][base_url]"}
                label={dgettext("admin", "Base URL")} label_class="sr-only" value={backend.configured_base_url} />
            </div>
          </.dm_settings_tile>
          <.dm_settings_tile title={dgettext("admin", "Credential")}>
            <.dm_select id={"web-search-credential-#{backend.id}"} name={"settings[backends][#{backend.id}][credential]"}
              label={dgettext("admin", "Credential")} label_class="sr-only"
              options={backend.credential_options} value={backend.configured_credential} />
          </.dm_settings_tile>
          <.dm_settings_tile title={dgettext("admin", "Outbound proxy")}>
            <.outbound_proxy_select id={"web-search-proxy-#{backend.id}"} name={"settings[proxies][web_search.#{backend.id}]"}
              label={dgettext("admin", "%{backend} outbound proxy", backend: backend.label)} label_class="sr-only"
              value={@proxy_ids["web_search.#{backend.id}"]} options={@proxy_options} />
          </.dm_settings_tile>
        </.dm_settings_section>

        <.dm_settings_section id="web-x-search-settings" title={dgettext("admin", "X Search")}>
          <:description_content>
            {dgettext("admin", "Uses xAI Grok's built-in X Search tool. Select a plain xAI API key credential or a Grok OAuth credential from")}
            <.link navigate={~p"/system/credentials"} class="link">{dgettext("navigation", "System > Credentials")}</.link>.
          </:description_content>
          <.dm_settings_tile title={dgettext("admin", "Credential status")}>
            <.dm_badge variant={if @x_search_configured?, do: "success", else: "ghost"}>
              {if @x_search_configured?, do: dgettext("admin", "Configured"), else: dgettext("admin", "No credential")}
            </.dm_badge>
          </.dm_settings_tile>
          <.dm_settings_tile title={dgettext("admin", "xAI Credential")}>
            <.dm_select id="web-x-search-credential" name="settings[x_search][credential]"
              label={dgettext("admin", "xAI Credential")} label_class="sr-only"
              options={@x_search_credential_options} value={@x_search_credential} />
          </.dm_settings_tile>
          <.dm_settings_tile title={dgettext("admin", "Model")}>
            <.dm_input id="web-x-search-model" name="settings[x_search][model]"
              label={dgettext("admin", "Model")} label_class="sr-only" value={@x_search_model} placeholder="grok-4.3" />
          </.dm_settings_tile>
          <.dm_settings_tile title={dgettext("admin", "xAI outbound proxy")}>
            <.outbound_proxy_select id="web-x-search-proxy" name="settings[proxies][web_x_search]"
              label={dgettext("admin", "xAI outbound proxy")} label_class="sr-only"
              value={@proxy_ids["web_x_search"]} options={@proxy_options} />
          </.dm_settings_tile>
        </.dm_settings_section>
      </.dm_settings_list>

      <div class="flex gap-2 pt-2">
        <.dm_btn type="submit" variant="primary" phx-disable-with={dgettext("common", "Saving...")}>{dgettext("admin", "Save Settings")}</.dm_btn>
        <.dm_btn navigate={~p"/mcp/managed"}>{dgettext("common", "Cancel")}</.dm_btn>
      </div>
    </form>
    """
  end

  defp render_debug_tab(assigns) do
    ~H"""
    <div class="space-y-4">
      <.dm_card variant="bordered">
        <:title>{dgettext("admin", "%{name} Debug", name: @service.name)}</:title>
        <form
          id="managed-tool-debug-form"
          phx-change="select_debug_tool"
          phx-submit="debug_tool"
          class="space-y-4"
        >
          <div class="grid grid-cols-1 gap-4 lg:grid-cols-[minmax(16rem,22rem)_minmax(0,1fr)]">
            <.dm_select
              id="managed-tool-debug-name"
              name="debug[tool_name]"
              label={dgettext("admin", "Tool")}
              options={@tool_options}
              value={@debug_tool_name}
            />
            <.dm_textarea
              id="managed-tool-debug-arguments"
              name="debug[arguments]"
              label={dgettext("admin", "Arguments JSON")}
              rows={8}
              value={@debug_arguments}
              class="font-mono"
            />
          </div>

          <.dm_btn type="submit" variant="primary">{dgettext("admin", "Call Tool")}</.dm_btn>
        </form>
      </.dm_card>

      <.render_tool_schema_docs {assigns} />

      <.dm_card :if={@debug_error} variant="bordered">
        <:title>{dgettext("admin", "Tool Error")}</:title>
        <p class="text-sm text-error">{@debug_error}</p>
      </.dm_card>

      <.dm_card :if={@debug_result_text} variant="bordered">
        <:title>{dgettext("admin", "Tool Result")}</:title>
        <pre class="overflow-x-auto rounded-md bg-surface-container-high p-4 text-sm"><code>{@debug_result_text}</code></pre>
      </.dm_card>
    </div>
    """
  end

  defp render_tool_schema_docs(assigns) do
    tool = selected_tool(assigns.tools, assigns.debug_tool_name)

    assigns =
      assigns
      |> assign(:schema_tool, tool)
      |> assign(:schema_text, tool_schema_text(tool))

    ~H"""
    <.dm_card :if={@schema_tool} variant="bordered">
      <:title>{dgettext("admin", "JSON Argument Schema")}</:title>
      <div class="grid grid-cols-1 gap-4 lg:grid-cols-[minmax(16rem,22rem)_minmax(0,1fr)]">
        <div>
          <h3 class="font-medium">{@schema_tool.name}</h3>
          <p class="mt-1 text-sm text-on-surface-variant">{@schema_tool.description}</p>
          <p class="mt-3 text-xs text-on-surface-variant">
            {dgettext("admin", "Arguments must be a JSON object matching this schema.")}
          </p>
        </div>
        <pre class="overflow-x-auto rounded-md bg-surface-container-high p-4 text-sm"><code>{@schema_text}</code></pre>
      </div>
    </.dm_card>
    """
  end
end
