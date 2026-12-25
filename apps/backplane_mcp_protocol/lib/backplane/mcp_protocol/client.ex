defmodule Backplane.McpProtocol.Client do
  @moduledoc """
  MCP (Model Context Protocol) client for connecting to MCP servers.

  This module provides a fully functional MCP client with automatic supervision,
  transport management, and all standard MCP operations. No macros needed — just
  add it to your supervision tree with the desired configuration.

  ## Usage

  Add the client to your supervision tree:

      children = [
        {Backplane.McpProtocol.Client,
         name: MyApp.MCPClient,
         transport: {:stdio, command: "uvx", args: ["mcp-server-anthropic"]},
         client_info: %{"name" => "MyApp", "version" => "1.0.0"},
         capabilities: %{"roots" => %{}},
         protocol_version: :auto}
      ]

  Use the client by passing the registered name:

      {:ok, tools} = Backplane.McpProtocol.Client.list_tools(MyApp.MCPClient)
      {:ok, result} = Backplane.McpProtocol.Client.call_tool(MyApp.MCPClient, "search", %{query: "elixir"})

  ## Capabilities

  Capabilities are passed as a map with string keys:

      %{"roots" => %{}, "sampling" => %{}}

  For convenience, use `parse_capability/2` to build from atoms:

      capabilities =
        [:roots, {:sampling, list_changed?: true}]
        |> Enum.reduce(%{}, &Backplane.McpProtocol.Client.parse_capability/2)

  ## Transport Configuration

  When starting the client, provide transport configuration:

    * `{:stdio, command: "cmd", args: ["arg1", "arg2"]}`
    * `{:sse, base_url: "http://localhost:8000"}`
    * `{:websocket, url: "ws://localhost:8000/ws"}`
    * `{:streamable_http, url: "http://localhost:8000/mcp"}`

  ## Process Naming

  The `:name` option controls process registration. You can use any valid
  `GenServer.name()` — an atom, a PID, or a `{:via, module, term}` tuple:

      # Atom name
      {Backplane.McpProtocol.Client, name: MyApp.MCPClient, transport: ...}

      # For distributed systems with registries (e.g., Horde)
      {Backplane.McpProtocol.Client,
       name: {:via, Horde.Registry, {MyCluster, "client_1"}},
       transport_name: {:via, Horde.Registry, {MyCluster, "transport_1"}},
       transport: ...}

  When using via tuples or other non-atom names, you must explicitly provide
  the `:transport_name` option. For atom names, the transport is automatically
  named as `Module.concat(ClientName, "Transport")`.

  ## Dynamic Client Management

  For applications that need to manage multiple client connections dynamically
  (e.g., user-configured MCP servers), use a `DynamicSupervisor`:

      DynamicSupervisor.start_child(
        MyApp.DynamicSupervisor,
        {Backplane.McpProtocol.Client,
         name: {:via, Registry, {MyApp.Registry, client_id}},
         transport_name: {:via, Registry, {MyApp.Registry, {client_id, :transport}}},
         transport: {:streamable_http, base_url: url},
         client_info: %{"name" => "MyApp", "version" => "1.0.0"},
         capabilities: %{},
         protocol_version: :auto}
      )
  """

  use GenServer
  use Backplane.McpProtocol.Logging

  import Formata.NativeSchema

  alias Backplane.McpProtocol.Client.Cache
  alias Backplane.McpProtocol.Client.Catalog
  alias Backplane.McpProtocol.Client.Elicitation
  alias Backplane.McpProtocol.Client.Handlers
  alias Backplane.McpProtocol.Client.InputHandler
  alias Backplane.McpProtocol.Client.Metadata
  alias Backplane.McpProtocol.Client.MRTR
  alias Backplane.McpProtocol.Client.Negotiation
  alias Backplane.McpProtocol.Client.Operation
  alias Backplane.McpProtocol.Client.Request
  alias Backplane.McpProtocol.Client.ResultRouter
  alias Backplane.McpProtocol.Client.Sampling
  alias Backplane.McpProtocol.Client.State
  alias Backplane.McpProtocol.Client.Subscription

  alias Backplane.McpProtocol.Client.{
    EventCancellation,
    EventRequest,
    OwnedRequest,
    ResourceCancellation,
    ResourceRequest,
    ToolCall,
    TrackedRetirement
  }

  alias Backplane.McpProtocol.MCP.Error
  alias Backplane.McpProtocol.MCP.ID
  alias Backplane.McpProtocol.MCP.Message
  alias Backplane.McpProtocol.MCP.Response
  alias Backplane.McpProtocol.Protocol
  alias Backplane.McpProtocol.Protocol.Profile
  alias Backplane.McpProtocol.Protocol.Registry
  alias Backplane.McpProtocol.Telemetry
  alias Backplane.McpProtocol.Transport.RequestContext
  alias Backplane.McpProtocol.Transport.StreamableHTTP

  require Message

  @client_capabilities ~w(roots sampling elicitation)a

  @default_protocol_version :auto
  @default_operation_timeout to_timeout(second: 30)
  @cancellation_worker_timeout to_timeout(second: 1)
  @subscription_call_buffer to_timeout(second: 1)
  @subscription_cleanup_timeout 100
  @tool_validator_compile_timeout 500
  @tool_validator_supervisor Backplane.McpProtocol.Client.ValidatorSupervisor
  @operation_supervisor Backplane.McpProtocol.Client.OperationSupervisor
  @tool_call_registration_timeout to_timeout(second: 5)

  @type t :: GenServer.server()

  @type capability :: :roots | :sampling | :elicitation
  @type capability_opts :: [list_changed?: boolean()]
  @type capabilities_input :: [capability() | {capability(), capability_opts()} | map()]

  @typedoc """
  Progress callback function type.

  Called when progress notifications are received for a specific progress token.

  ## Parameters
    - `progress_token` - String or integer identifier for the progress operation
    - `progress` - Current progress value
    - `total` - Total expected value (nil if unknown)

  ## Returns
    - The return value is ignored
  """
  @type progress_callback ::
          (progress_token :: String.t() | integer(),
           progress :: number(),
           total :: number() | nil ->
             any())

  @typedoc """
  Log callback function type.

  Called when log message notifications are received from the server.

  ## Parameters
    - `level` - Log level as a string (e.g., "debug", "info", "warning", "error")
    - `data` - Log message data, typically a map with message details
    - `logger` - Optional logger name identifying the source

  ## Returns
    - The return value is ignored
  """
  @type log_callback ::
          (level :: String.t(), data :: term(), logger :: String.t() | nil -> any())

  @typedoc """
  Root directory specification.

  Represents a root directory that the client has access to.

  ## Fields
    - `:uri` - File URI for the root directory (e.g., "file:///home/user/project")
    - `:name` - Optional human-readable name for the root
  """
  @type root :: %{
          uri: String.t(),
          name: String.t() | nil
        }

  @typedoc """
  MCP client transport options

  - `:layer` - The transport layer to use, either `Backplane.McpProtocol.Transport.STDIO`, `Backplane.McpProtocol.Transport.SSE`, `Backplane.McpProtocol.Transport.WebSocket`, or `Backplane.McpProtocol.Transport.StreamableHTTP` (required)
  - `:name` - The transport optional custom name
  """
  @type transport ::
          list(
            {:layer,
             Backplane.McpProtocol.Transport.STDIO
             | Backplane.McpProtocol.Transport.SSE
             | Backplane.McpProtocol.Transport.WebSocket
             | Backplane.McpProtocol.Transport.StreamableHTTP}
            | {:name, GenServer.server()}
          )

  @typedoc """
  MCP client metadata info

  - `:name` - The name of the client (required)
  - `:version` - The version of the client
  """
  @type client_info :: %{
          required(:name | String.t()) => String.t(),
          optional(:version | String.t()) => String.t()
        }

  @typedoc """
  MCP client capabilities

  - `:roots` - Capabilities related to the roots resource
    - `:listChanged` - Whether the client can handle listChanged notifications
  - `:sampling` - Capabilities related to sampling
  - `:elicitation` - Capabilities related to elicitation (server-initiated user input requests, 2025-06-18)

  MCP describes these client capabilities on its [specification](https://spec.modelcontextprotocol.io/specification/2025-06-18/client/)
  """
  @type capabilities :: %{
          optional(:roots | String.t()) => %{
            optional(:listChanged | String.t()) => boolean
          },
          optional(:sampling | String.t()) => %{},
          optional(:elicitation | String.t()) => %{}
        }

  @typedoc """
  MCP client initialization options

  - `:name` - Following the `GenServer` patterns described on "Name registration".
  - `:transport` - The MCP transport options
  - `:client_info` - Information about the client
  - `:capabilities` - Client capabilities to advertise to the MCP server
  - `:protocol_version` - Protocol preference (`:auto` by default, or an explicit version string)

  Any other option support by `GenServer`.
  """
  @type option ::
          {:name, GenServer.name()}
          | {:transport, transport}
          | {:client_info, map}
          | {:capabilities, map}
          | {:protocol_version, String.t() | :auto}
          | GenServer.option()

  defschema(:parse_options, [
    {:name, {{:custom, &Backplane.McpProtocol.genserver_name/1}, {:default, __MODULE__}}},
    {:transport, {:required, {:custom, &Backplane.McpProtocol.client_transport/1}}},
    {:client_info, {:required, :map}},
    {:capabilities, {:required, :map}},
    {:protocol_version,
     {{:oneof, [:string, {:enum, [:auto]}]}, {:default, @default_protocol_version}}},
    {:timeout, {:integer, {:default, @default_operation_timeout}}}
  ])

  @doc "Returns the protocol preference used when a client does not explicitly pin a version."
  @spec default_protocol_preference() :: :auto
  def default_protocol_preference, do: @default_protocol_version

  @doc """
  Guard to check if an atom is a valid client capability.
  """
  defguard is_client_capability(capability) when capability in @client_capabilities

  @doc """
  Guard to check if a capability is supported by checking map keys.
  """
  defguard is_supported_capability(capabilities, capability)
           when is_map_key(capabilities, capability)

  @doc """
  Converts a capability atom or tuple into a map entry.

  Useful for building capability maps from ergonomic shorthand:

      capabilities =
        [:roots, {:sampling, list_changed?: true}]
        |> Enum.reduce(%{}, &Backplane.McpProtocol.Client.parse_capability/2)
      # => %{"roots" => %{}, "sampling" => %{}}
  """

  @spec parse_capability(capability() | {capability(), capability_opts()}, map()) :: map()
  def parse_capability(capability, %{} = capabilities) when is_client_capability(capability) do
    Map.put(capabilities, to_string(capability), %{})
  end

  def parse_capability({capability, opts}, %{} = capabilities)
      when is_client_capability(capability) do
    list_changed? = opts[:list_changed?]

    capabilities
    |> Map.put(to_string(capability), %{})
    |> then(
      &if(is_nil(list_changed?),
        do: &1,
        else: Map.put(&1, "listChanged", list_changed?)
      )
    )
  end

  # Supervision integration

  @doc """
  Returns a child specification for starting the client under a supervisor.

  This starts a supervision tree containing both the client GenServer and
  the configured transport process, linked with a `:one_for_all` strategy.
  """
  def child_spec(opts) do
    id = opts[:name] || __MODULE__

    %{
      id: id,
      start: {Backplane.McpProtocol.Client.Supervisor, :start_link, [opts]},
      type: :supervisor,
      restart: if(Keyword.get(opts, :one_shot, false), do: :temporary, else: :permanent)
    }
  end

  @doc """
  Starts the client supervision tree (client + transport).

  This is the primary entry point for starting a client. It creates a supervisor
  that manages both the client GenServer and the transport process.
  """
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    Backplane.McpProtocol.Client.Supervisor.start_link(opts)
  end

  @doc false
  @spec start_link_server(Enumerable.t(option)) :: GenServer.on_start()
  def start_link_server(opts) do
    opts = parse_options!(opts)

    protocol_version = opts[:protocol_version]
    layer = opts[:transport][:layer]

    with :ok <- validate_protocol_preference(protocol_version, layer) do
      GenServer.start_link(__MODULE__, Map.new(opts), name: opts[:name])
    end
  end

  # Public API

  @doc """
  Sends a legacy ping request to the server to check connection health.

  Returns `:pong` if successful. Modern `2026-07-28` peers return a local
  `:unsupported_operation` error because that revision removed `ping`.

  ## Options

    * `:timeout` - Request timeout in milliseconds (default: 30s)
    * `:meta` - Additional request metadata; protocol-reserved fields are supplied by the client
    * `:progress` - Progress tracking options
      * `:token` - A unique token to track progress (string or integer)
      * `:callback` - A function to call when progress updates are received
  """
  @spec ping(t, keyword) :: :pong | {:error, Error.t()}
  def ping(client, opts \\ []) when is_list(opts) do
    operation =
      Operation.new(%{
        method: "ping",
        params: %{},
        extra_meta: Keyword.get(opts, :meta, %{}),
        progress_opts: Keyword.get(opts, :progress),
        timeout: Keyword.get(opts, :timeout, @default_operation_timeout)
      })

    buffer_timeout = operation.timeout + to_timeout(second: 1)
    GenServer.call(client, {:operation, operation}, buffer_timeout)
  end

  @doc """
  Lists available resources from the server.

  ## Options

    * `:cursor` - Pagination cursor for continuing a previous request
    * `:timeout` - Request timeout in milliseconds
    * `:meta` - Additional request metadata; protocol-reserved fields are supplied by the client
    * `:progress` - Progress tracking options
      * `:token` - A unique token to track progress (string or integer)
      * `:callback` - A function to call when progress updates are received
  """
  @spec list_resources(t, keyword) :: {:ok, Response.t()} | {:error, Error.t()}
  def list_resources(client, opts \\ []) do
    cursor = Keyword.get(opts, :cursor)
    params = if cursor, do: %{"cursor" => cursor}, else: %{}

    operation =
      Operation.new(%{
        method: "resources/list",
        params: params,
        extra_meta: Keyword.get(opts, :meta, %{}),
        progress_opts: Keyword.get(opts, :progress),
        timeout: Keyword.get(opts, :timeout, @default_operation_timeout)
      })

    buffer_timeout = operation.timeout + to_timeout(second: 1)
    GenServer.call(client, {:operation, operation}, buffer_timeout)
  end

  @doc """
  Lists available resource templates from the server.

  ## Options

    * `:cursor` - Pagination cursor for continuing a previous request
    * `:timeout` - Request timeout in milliseconds
    * `:meta` - Additional request metadata; protocol-reserved fields are supplied by the client
    * `:progress` - Progress tracking options
      * `:token` - A unique token to track progress (string or integer)
      * `:callback` - A function to call when progress updates are received
  """
  @spec list_resource_templates(t, keyword) :: {:ok, Response.t()} | {:error, Error.t()}
  def list_resource_templates(client, opts \\ []) do
    cursor = Keyword.get(opts, :cursor)
    params = if cursor, do: %{"cursor" => cursor}, else: %{}

    operation =
      Operation.new(%{
        method: "resources/templates/list",
        params: params,
        extra_meta: Keyword.get(opts, :meta, %{}),
        progress_opts: Keyword.get(opts, :progress),
        timeout: Keyword.get(opts, :timeout, @default_operation_timeout)
      })

    buffer_timeout = operation.timeout + to_timeout(second: 1)
    GenServer.call(client, {:operation, operation}, buffer_timeout)
  end

  @doc """
  Reads a specific resource from the server.

  ## Options

    * `:timeout` - Request timeout in milliseconds
    * `:meta` - Additional request metadata; protocol-reserved fields are supplied by the client
    * `:progress` - Progress tracking options
      * `:token` - A unique token to track progress (string or integer)
      * `:callback` - A function to call when progress updates are received
  """
  @spec read_resource(t, String.t(), keyword) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def read_resource(client, uri, opts \\ []) do
    operation =
      Operation.new(%{
        method: "resources/read",
        params: %{"uri" => uri},
        extra_meta: Keyword.get(opts, :meta, %{}),
        progress_opts: Keyword.get(opts, :progress),
        timeout: Keyword.get(opts, :timeout, @default_operation_timeout)
      })

    buffer_timeout = operation.timeout + to_timeout(second: 1)
    GenServer.call(client, {:operation, operation}, buffer_timeout)
  end

  @doc """
  Starts a caller-owned resource listing. Accepts the synchronous list options
  plus a finite `:registration_timeout` (default 5,000 ms).
  """
  @spec start_list_resources(t(), keyword()) :: {:ok, ResourceRequest.t()} | {:error, Error.t()}
  def start_list_resources(client, opts \\ []),
    do: start_resource_request(client, "resources/list", cursor_params(opts), opts)

  @doc "Starts a caller-owned resource-template listing with the same list options."
  @spec start_list_resource_templates(t(), keyword()) ::
          {:ok, ResourceRequest.t()} | {:error, Error.t()}
  def start_list_resource_templates(client, opts \\ []),
    do: start_resource_request(client, "resources/templates/list", cursor_params(opts), opts)

  @doc "Starts a caller-owned read using the original resource URI and read options."
  @spec start_read_resource(t(), String.t(), keyword()) ::
          {:ok, ResourceRequest.t()} | {:error, Error.t()}
  def start_read_resource(client, uri, opts \\ []),
    do: start_resource_request(client, "resources/read", %{"uri" => uri}, opts)

  @doc "Waits for one resource result; observation timeout does not cancel it."
  @spec await_resource_request(ResourceRequest.t(), timeout()) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def await_resource_request(%ResourceRequest{} = handle, timeout \\ :infinity),
    do: OwnedRequest.await(handle, timeout)

  @doc "Returns the original registered resource identity to its owner, including after completion."
  @spec resource_request_identity(ResourceRequest.t()) :: {:ok, map()} | {:error, Error.t()}
  def resource_request_identity(%ResourceRequest{owner: owner, identity: identity})
      when owner == self() and is_map(identity),
      do: {:ok, identity}

  def resource_request_identity(_), do: {:error, Error.transport(:request_owner_mismatch)}

  @doc """
  Retires an already terminal tracked resource request without replay or cancellation.

  Tracking is opted into at start with `track_retirement: true`. The finite
  `timeout` defaults to 5,000ms; `deadline` can further shorten the enrollment
  deadline. Only confirmed cleanup releases tracked capacity. Remote outcome
  remains unknown, and an unavailable receipt never proves cleanup.
  """
  @spec retire_resource_request(ResourceRequest.t(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def retire_resource_request(%ResourceRequest{} = handle, opts \\ []),
    do: TrackedRetirement.request(handle, opts)

  @doc "Creates a cancellation control in the actual resource request owner."
  @spec resource_cancellation_control() :: ResourceCancellation.t()
  def resource_cancellation_control, do: ResourceCancellation.new()

  @doc "Signals a controlled wait; :ok acknowledges the signal, not request cleanup."
  @spec cancel_resource_wait(ResourceCancellation.t(), String.t(), keyword()) ::
          :ok | {:error, Error.t()}
  def cancel_resource_wait(control, reason, opts \\ []),
    do: ResourceCancellation.signal(control, reason, opts)

  @doc "Waits with an explicit owner-bound cancellation control; returns {:cancelled, report}."
  @spec await_resource_request(ResourceRequest.t(), timeout(), keyword()) ::
          {:ok, Response.t()} | {:error, Error.t()} | {:cancelled, map()}
  def await_resource_request(handle, timeout, opts),
    do: ResourceCancellation.await(handle, timeout, Keyword.get(opts, :cancellation))

  @doc "Cancels only this owner's resource operation, with the tool cancellation delivery report."
  @spec cancel_resource_request(ResourceRequest.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def cancel_resource_request(
        %ResourceRequest{} = handle,
        reason \\ "client_cancelled",
        opts \\ []
      ),
      do: cancel_owned_request(handle, reason, opts)

  @doc "Starts one modern caller-owned events/list page without projecting its result."
  @spec start_list_events(t(), keyword()) :: {:ok, EventRequest.t()} | {:error, Error.t()}
  def start_list_events(client, opts \\ []) do
    start_owned_request(
      client,
      %{
        method: "events/list",
        params: cursor_params(opts),
        extra_meta: Keyword.get(opts, :meta, %{}),
        progress_opts: Keyword.get(opts, :progress),
        timeout: Keyword.get(opts, :timeout, @default_operation_timeout)
      },
      opts,
      EventRequest
    )
  end

  @doc "Awaits one raw events response; observation timeout does not cancel it."
  @spec await_event_request(EventRequest.t(), timeout()) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def await_event_request(%EventRequest{} = handle, timeout \\ :infinity),
    do: OwnedRequest.await(handle, timeout)

  @doc "Returns the original registered Events identity to its owner, including after completion."
  @spec event_request_identity(EventRequest.t()) :: {:ok, map()} | {:error, Error.t()}
  def event_request_identity(%EventRequest{owner: owner, identity: identity})
      when owner == self() and is_map(identity),
      do: {:ok, identity}

  def event_request_identity(_), do: {:error, Error.transport(:request_owner_mismatch)}

  @doc "Creates a typed cancellation control in the actual Events request owner."
  @spec event_cancellation_control() :: EventCancellation.t()
  def event_cancellation_control, do: EventCancellation.new()

  @doc "Signals a controlled Events wait; :ok acknowledges the signal, not cleanup."
  @spec cancel_event_wait(EventCancellation.t(), String.t(), keyword()) ::
          :ok | {:error, Error.t()}
  def cancel_event_wait(control, reason, opts \\ []),
    do: EventCancellation.signal(control, reason, opts)

  @doc "Waits with an explicit typed owner-bound Events cancellation control."
  @spec await_event_request(EventRequest.t(), timeout(), keyword()) ::
          {:ok, Response.t()} | {:error, Error.t()} | {:cancelled, map()}
  def await_event_request(handle, timeout, opts),
    do: EventCancellation.await(handle, timeout, Keyword.get(opts, :cancellation))

  @doc """
  Retires an already terminal tracked Events page without replay or cancellation.

  Start with `track_retirement: true`. The finite query timeout and optional
  deadline can only shorten the fixed enrollment deadline. Confirmed retirement
  covers every MRTR wire obligation; remote outcome remains unknown.
  """
  @spec retire_event_request(EventRequest.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def retire_event_request(%EventRequest{} = handle, opts \\ []),
    do: TrackedRetirement.request(handle, opts)

  @doc "Cancels only the event request owned by this caller."
  @spec cancel_event_request(EventRequest.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def cancel_event_request(%EventRequest{} = handle, reason \\ "client_cancelled", opts \\ []),
    do: cancel_owned_request(handle, reason, opts)

  defp cursor_params(opts) do
    case Keyword.get(opts, :cursor) do
      nil -> %{}
      cursor -> %{"cursor" => cursor}
    end
  end

  defp start_resource_request(client, method, params, opts) do
    operation_attrs = %{
      method: method,
      params: params,
      extra_meta: Keyword.get(opts, :meta, %{}),
      progress_opts: Keyword.get(opts, :progress),
      timeout: Keyword.get(opts, :timeout, @default_operation_timeout)
    }

    start_owned_request(client, operation_attrs, opts, ResourceRequest)
  end

  @doc """
  Subscribes to updates for a specific resource URI.

  After a successful subscribe, the server may send `notifications/resources/updated`
  notifications for this URI. The server must declare the `resources.subscribe`
  capability for this method to succeed.

  ## Options

    * `:timeout` - Request timeout in milliseconds
    * `:meta` - Additional request metadata; protocol-reserved fields are supplied by the client
  """
  @spec subscribe_resource(t, String.t(), keyword) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def subscribe_resource(client, uri, opts \\ []) do
    operation =
      Operation.new(%{
        method: "resources/subscribe",
        params: %{"uri" => uri},
        extra_meta: Keyword.get(opts, :meta, %{}),
        timeout: Keyword.get(opts, :timeout, @default_operation_timeout)
      })

    buffer_timeout = operation.timeout + to_timeout(second: 1)
    GenServer.call(client, {:operation, operation}, buffer_timeout)
  end

  @doc """
  Unsubscribes from updates for a previously-subscribed resource URI.

  ## Options

    * `:timeout` - Request timeout in milliseconds
    * `:meta` - Additional request metadata; protocol-reserved fields are supplied by the client
  """
  @spec unsubscribe_resource(t, String.t(), keyword) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def unsubscribe_resource(client, uri, opts \\ []) do
    operation =
      Operation.new(%{
        method: "resources/unsubscribe",
        params: %{"uri" => uri},
        extra_meta: Keyword.get(opts, :meta, %{}),
        timeout: Keyword.get(opts, :timeout, @default_operation_timeout)
      })

    buffer_timeout = operation.timeout + to_timeout(second: 1)
    GenServer.call(client, {:operation, operation}, buffer_timeout)
  end

  @doc """
  Opens a modern `subscriptions/listen` stream and waits for its acknowledgement.

  A list of notification method names is accepted as shorthand for the frozen
  subscription filter. Pass the wire filter map directly when subscribing to
  individual resource URIs.

  The returned handle receives matched notifications in the subscriber process
  as `{:mcp_subscription, handle, notification}`. If the client connection is
  lost, the handle closes; call this function again to open a new subscription
  with a new ID after reconnecting.
  """
  @spec listen_subscriptions(t(), list(String.t()) | map(), keyword()) ::
          {:ok, Subscription.t()} | {:error, Error.t()}
  def listen_subscriptions(client, filters, opts \\ []) when is_list(opts) do
    timeout = Keyword.get(opts, :timeout, @default_operation_timeout)
    subscriber = Keyword.get(opts, :subscriber, self())

    if valid_subscription_timeout?(timeout) do
      GenServer.call(
        client,
        {:listen_subscriptions, filters, subscriber, opts},
        timeout + @subscription_call_buffer
      )
    else
      {:error, Error.protocol(:invalid_params, %{field: "timeout"})}
    end
  end

  @doc "Closes a modern subscription with the cancellation mechanism required by its transport."
  @spec close_subscription(t(), Subscription.t(), keyword()) :: :ok | {:error, Error.t()}
  def close_subscription(client, %Subscription{} = subscription, opts \\ []) when is_list(opts) do
    timeout = Keyword.get(opts, :timeout, to_timeout(second: 5))
    reason = Keyword.get(opts, :reason, "subscription closed")

    if valid_subscription_timeout?(timeout) do
      GenServer.call(
        client,
        {:close_subscription, subscription, reason, timeout},
        timeout + @subscription_call_buffer
      )
    else
      {:error, Error.protocol(:invalid_params, %{field: "timeout"})}
    end
  end

  @doc """
  Lists available prompts from the server.

  ## Options

    * `:cursor` - Pagination cursor for continuing a previous request
    * `:timeout` - Request timeout in milliseconds
    * `:meta` - Additional request metadata; protocol-reserved fields are supplied by the client
    * `:progress` - Progress tracking options
      * `:token` - A unique token to track progress (string or integer)
      * `:callback` - A function to call when progress updates are received
  """
  @spec list_prompts(t, keyword) :: {:ok, Response.t()} | {:error, Error.t()}
  def list_prompts(client, opts \\ []) do
    cursor = Keyword.get(opts, :cursor)
    params = if cursor, do: %{"cursor" => cursor}, else: %{}

    operation =
      Operation.new(%{
        method: "prompts/list",
        params: params,
        extra_meta: Keyword.get(opts, :meta, %{}),
        progress_opts: Keyword.get(opts, :progress),
        timeout: Keyword.get(opts, :timeout, @default_operation_timeout)
      })

    buffer_timeout = operation.timeout + to_timeout(second: 1)
    GenServer.call(client, {:operation, operation}, buffer_timeout)
  end

  @doc """
  Gets a specific prompt from the server.

  ## Options

    * `:timeout` - Request timeout in milliseconds
    * `:meta` - Additional request metadata; protocol-reserved fields are supplied by the client
    * `:progress` - Progress tracking options
      * `:token` - A unique token to track progress (string or integer)
      * `:callback` - A function to call when progress updates are received
  """
  @spec get_prompt(t, String.t(), map() | nil, keyword) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def get_prompt(client, name, arguments \\ nil, opts \\ []) do
    params = %{"name" => name}
    params = if arguments, do: Map.put(params, "arguments", arguments), else: params

    operation =
      Operation.new(%{
        method: "prompts/get",
        params: params,
        extra_meta: Keyword.get(opts, :meta, %{}),
        progress_opts: Keyword.get(opts, :progress),
        timeout: Keyword.get(opts, :timeout, @default_operation_timeout)
      })

    buffer_timeout = operation.timeout + to_timeout(second: 1)
    GenServer.call(client, {:operation, operation}, buffer_timeout)
  end

  @doc """
  Lists available tools from the server.

  If a stateful Streamable HTTP session expires, this returns
  `{:error, %Backplane.McpProtocol.MCP.Error{reason: :session_expired}}`.
  The client starts one fresh legacy handshake. After `await_ready/2` returns
  `:ok`, discard the old pages and restart without a cursor. The client never
  replays a request, including `tools/call`, on session expiry.

  ## Options

    * `:cursor` - Pagination cursor for continuing a previous request
    * `:timeout` - Request timeout in milliseconds
    * `:meta` - Additional request metadata; protocol-reserved fields are supplied by the client
    * `:progress` - Progress tracking options
      * `:token` - A unique token to track progress (string or integer)
      * `:callback` - A function to call when progress updates are received
  """
  @spec list_tools(t, keyword) :: {:ok, Response.t()} | {:error, Error.t()}
  def list_tools(client, opts \\ []) do
    cursor = Keyword.get(opts, :cursor)
    params = if cursor, do: %{"cursor" => cursor}, else: %{}

    operation =
      Operation.new(%{
        method: "tools/list",
        params: params,
        extra_meta: Keyword.get(opts, :meta, %{}),
        progress_opts: Keyword.get(opts, :progress),
        timeout: Keyword.get(opts, :timeout, @default_operation_timeout)
      })

    buffer_timeout = operation.timeout + to_timeout(second: 1)
    GenServer.call(client, {:operation, operation}, buffer_timeout)
  end

  @doc """
  Calls a tool on the server.

  ## Options

    * `:timeout` - Request timeout in milliseconds
    * `:meta` - Additional request metadata; protocol-reserved fields are supplied by the client
    * `:progress` - Progress tracking options
      * `:token` - A unique token to track progress (string or integer)
      * `:callback` - A function to call when progress updates are received
  """
  @spec call_tool(t, String.t(), map() | nil, keyword) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def call_tool(client, name, arguments \\ nil, opts \\ []) do
    params = %{"name" => name}
    params = if arguments, do: Map.put(params, "arguments", arguments), else: params

    operation =
      Operation.new(%{
        method: "tools/call",
        params: params,
        extra_meta: Keyword.get(opts, :meta, %{}),
        progress_opts: Keyword.get(opts, :progress),
        timeout: Keyword.get(opts, :timeout, @default_operation_timeout)
      })

    buffer_timeout = operation.timeout + to_timeout(second: 1)
    GenServer.call(client, {:operation, operation}, buffer_timeout)
  end

  @doc """
  Starts a caller-owned asynchronous tool call.

  Registration is acknowledged before the returned handle can be used. Wire
  dispatch runs separately from the client process, so cancellation and owner
  death remain responsive while a transport send is blocked.

  `:registration_timeout` bounds registration only. The existing `:timeout`
  option remains the end-to-end operation deadline, including registration wait.
  An optional absolute monotonic `:deadline` can shorten this budget.
  A coordinating caller may supply `:admission_owner` to fence registration and
  activation after the original caller exits, while retaining handle ownership.
  """
  @spec start_tool_call(t, String.t(), map() | nil, keyword()) ::
          {:ok, ToolCall.t()} | {:error, Error.t()}
  def start_tool_call(client, name, arguments \\ nil, opts \\ []) do
    params = %{"name" => name}
    params = if arguments, do: Map.put(params, "arguments", arguments), else: params

    operation_attrs = %{
      method: "tools/call",
      params: params,
      extra_meta: Keyword.get(opts, :meta, %{}),
      progress_opts: Keyword.get(opts, :progress),
      timeout: Keyword.get(opts, :timeout, @default_operation_timeout)
    }

    start_owned_request(client, operation_attrs, opts, ToolCall)
  end

  defp start_owned_request(client, operation_attrs, opts, handle_module) do
    registration_timeout =
      Keyword.get(opts, :registration_timeout, @tool_call_registration_timeout)

    client_pid = GenServer.whereis(client)
    handle = if is_pid(client_pid), do: OwnedRequest.new(handle_module, client_pid, self())

    cond do
      not is_pid(client_pid) ->
        {:error, Error.transport(:client_not_found)}

      not (is_integer(registration_timeout) and registration_timeout > 0) ->
        {:error, Error.protocol(:invalid_params, %{field: "registration_timeout"})}

      not is_integer(Keyword.get(opts, :deadline, 0)) ->
        {:error, Error.protocol(:invalid_params, %{field: "deadline"})}

      not is_pid(Keyword.get(opts, :admission_owner, self())) ->
        {:error, Error.protocol(:invalid_params, %{field: "admission_owner"})}

      not (is_integer(operation_attrs.timeout) and operation_attrs.timeout > 0) ->
        {:error, Error.protocol(:invalid_params, %{field: "timeout"})}

      true ->
        with {:ok, handle, retirement_deadline} <-
               TrackedRetirement.prepare(handle, opts, operation_attrs.timeout) do
          now = System.monotonic_time(:millisecond)

          operation_timeout =
            if retirement_deadline,
              do: min(operation_attrs.timeout, max(retirement_deadline - now, 1)),
              else: operation_attrs.timeout

          operation_deadline =
            min(Keyword.get(opts, :deadline, now + operation_timeout), now + operation_timeout)

          operation =
            operation_attrs
            |> Map.put(:deadline, operation_deadline)
            |> Map.put(:admission_owner, Keyword.get(opts, :admission_owner, self()))
            |> Operation.new()

          deadline = min(operation_deadline, now + registration_timeout)

          registration_timeout = max(deadline - now, 1)

          try do
            case GenServer.call(
                   client_pid,
                   {:register_tool_call, handle, operation, deadline},
                   registration_timeout
                 ) do
              {:ok, registered_handle} = result ->
                GenServer.cast(
                  OwnedRequest.client(registered_handle),
                  {:activate_tool_call, registered_handle}
                )

                result

              other ->
                other
            end
          catch
            :exit, {:timeout, _call} ->
              GenServer.cast(client_pid, {:abandon_tool_call, handle})
              {:error, Error.transport(:registration_timeout)}

            :exit, reason ->
              GenServer.cast(client_pid, {:abandon_tool_call, handle})
              {:error, Error.transport(:registration_failed, %{reason: reason})}
          end
        end
    end
  end

  @doc """
  Waits for a tool call result in the handle owner's mailbox.

  An await timeout does not cancel the underlying operation.
  """
  @spec await_tool_call(ToolCall.t(), timeout()) :: {:ok, Response.t()} | {:error, Error.t()}
  def await_tool_call(handle, timeout \\ :infinity) do
    ToolCall.await(handle, timeout)
  end

  @doc """
  Cancels one caller-owned tool call and returns a delivery report.

  Local settlement always precedes notification delivery. `:accepted` means
  only that the local transport accepted the message; the remote outcome is
  always `:unknown`.
  """
  @spec cancel_tool_call(ToolCall.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def cancel_tool_call(handle, reason \\ "client_cancelled", opts \\ [])

  def cancel_tool_call(handle, reason, opts) when is_binary(reason) do
    if ToolCall.handle?(handle),
      do: cancel_owned_request(handle, reason, opts),
      else: {:error, Error.transport(:request_owner_mismatch)}
  end

  @doc """
  Requests asynchronous cancellation of one caller-owned tool call.

  Local settlement and best-effort transport/protocol cancellation run
  asynchronously so the caller never blocks on notification delivery.
  """
  @spec cancel_tool_call_async(ToolCall.t(), String.t(), keyword()) ::
          :ok | {:error, Error.t()}
  def cancel_tool_call_async(handle, reason \\ "client_cancelled", opts \\ [])

  def cancel_tool_call_async(handle, reason, opts) when is_binary(reason) and is_list(opts) do
    if ToolCall.handle?(handle) and OwnedRequest.owned_by?(handle, self()) do
      timeout = Keyword.get(opts, :notification_timeout, @cancellation_worker_timeout)

      if is_integer(timeout) and timeout > 0 do
        GenServer.cast(
          OwnedRequest.client(handle),
          {:cancel_tool_call_async, handle, self(), reason, timeout}
        )

        :ok
      else
        {:error, Error.protocol(:invalid_params, %{field: "notification_timeout"})}
      end
    else
      {:error, Error.transport(:request_owner_mismatch)}
    end
  end

  defp cancel_owned_request(handle, reason, opts) when is_binary(reason) do
    if OwnedRequest.owned_by?(handle, self()) do
      timeout = Keyword.get(opts, :notification_timeout, @cancellation_worker_timeout)

      if is_integer(timeout) and timeout > 0 do
        GenServer.call(
          OwnedRequest.client(handle),
          if(
            Keyword.get(opts, :verified, false) and
              (match?(%ResourceRequest{}, handle) or match?(%EventRequest{}, handle)),
            do:
              {:cancel_verified_request, handle, reason,
               min(
                 System.monotonic_time(:millisecond) + timeout,
                 Keyword.get(opts, :deadline, System.monotonic_time(:millisecond) + timeout)
               )},
            else: {:cancel_tool_call, handle, reason, timeout}
          ),
          timeout + 250
        )
      else
        {:error, Error.protocol(:invalid_params, %{field: "notification_timeout"})}
      end
    else
      {:error, Error.transport(:request_owner_mismatch)}
    end
  catch
    :exit, {:timeout, _call} -> {:error, Error.transport(:cancellation_timeout)}
    :exit, reason -> {:error, Error.transport(:cancellation_failed, %{reason: reason})}
  end

  @doc """
  Merges additional capabilities into the client's capabilities.
  """
  @spec merge_capabilities(t, map(), opts :: Keyword.t()) :: map()
  def merge_capabilities(client, additional_capabilities, opts \\ []) do
    timeout = opts[:timeout] || to_timeout(second: 5)
    GenServer.call(client, {:merge_capabilities, additional_capabilities}, timeout)
  end

  @doc """
  Gets the server's capabilities as reported during initialization.

  Returns `nil` if the client has not been initialized yet.
  """
  @spec get_server_capabilities(t, opts :: Keyword.t()) :: map() | nil
  def get_server_capabilities(client, opts \\ []) do
    timeout = opts[:timeout] || to_timeout(second: 5)
    GenServer.call(client, :get_server_capabilities, timeout)
  end

  @doc """
  Gets the server's information as reported during initialization.

  Returns `nil` if the client has not been initialized yet.
  """
  @spec get_server_info(t, opts :: Keyword.t()) :: map() | nil
  def get_server_info(client, opts \\ []) do
    timeout = opts[:timeout] || to_timeout(second: 5)
    GenServer.call(client, :get_server_info, timeout)
  end

  @doc "Returns the negotiated protocol version, era, peer metadata, and negotiation status."
  @spec get_protocol_info(t, opts :: Keyword.t()) :: map()
  def get_protocol_info(client, opts \\ []) do
    timeout = opts[:timeout] || to_timeout(second: 5)
    GenServer.call(client, :get_protocol_info, timeout)
  end

  @doc """
  Blocks until the client has completed protocol negotiation.

  Returns `:ok` once modern discovery or legacy initialization succeeds, and
  `{:error, error}` after a terminal negotiation failure. Otherwise, the caller
  is parked until negotiation completes or the GenServer call times out.

  ## Options

    * `:timeout` - Maximum time to wait in milliseconds (default: 30s)

  ## Examples

      {:ok, _supervisor} = Backplane.McpProtocol.Client.start_link(opts)
      :ok = Backplane.McpProtocol.Client.await_ready(MyApp.MCPClient, timeout: 10_000)
      {:ok, tools} = Backplane.McpProtocol.Client.list_tools(MyApp.MCPClient)
  """
  @spec await_ready(t, keyword()) :: :ok | {:error, Error.t()}
  def await_ready(client, opts \\ []) do
    timeout = opts[:timeout] || @default_operation_timeout
    GenServer.call(client, :await_ready, timeout)
  end

  @doc """
  Sets the minimum log level for a legacy server to send log messages.

  Modern `2026-07-28` peers return a local `:unsupported_operation` error
  because that revision removed `logging/setLevel`.

  ## Parameters

    * `client` - The client process
    * `level` - The minimum log level (debug, info, notice, warning, error, critical, alert, emergency)

  Returns {:ok, result} if successful, {:error, reason} otherwise.
  """
  @spec set_log_level(t, String.t()) :: {:ok, Response.t()} | {:error, Error.t()}
  def set_log_level(client, level)
      when level in ~w(debug info notice warning error critical alert emergency) do
    operation =
      Operation.new(%{
        method: "logging/setLevel",
        params: %{"level" => level},
        timeout: @default_operation_timeout
      })

    buffer_timeout = operation.timeout + to_timeout(second: 1)
    GenServer.call(client, {:operation, operation}, buffer_timeout)
  end

  @doc """
  Requests autocompletion suggestions for prompt arguments or resource URIs.

  ## Parameters

    * `client` - The client process
    * `ref` - Reference to what is being completed (required)
      * For prompts: `%{"type" => "ref/prompt", "name" => prompt_name}`
      * For resources: `%{"type" => "ref/resource", "uri" => resource_uri}`
    * `argument` - The argument being completed (required)
      * `%{"name" => arg_name, "value" => current_value}`
    * `opts` - Additional options
      * `:timeout` - Request timeout in milliseconds
      * `:meta` - Additional request metadata; protocol-reserved fields are supplied by the client
      * `:progress` - Progress tracking options
        * `:token` - A unique token to track progress (string or integer)
        * `:callback` - A function to call when progress updates are received

  ## Returns

  Returns `{:ok, response}` with completion suggestions if successful, or `{:error, reason}` if an error occurs.

  The response result contains a "completion" object with:
  * `values` - List of completion suggestions (maximum 100)
  * `total` - Optional total number of matching items
  * `hasMore` - Boolean indicating if more results are available
  """
  @spec complete(t, map(), map(), keyword()) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def complete(client, ref, argument, opts \\ []) do
    params = %{
      "ref" => ref,
      "argument" => argument
    }

    operation =
      Operation.new(%{
        method: "completion/complete",
        params: params,
        extra_meta: Keyword.get(opts, :meta, %{}),
        progress_opts: Keyword.get(opts, :progress),
        timeout: Keyword.get(opts, :timeout, @default_operation_timeout)
      })

    buffer_timeout = operation.timeout + to_timeout(second: 1)
    GenServer.call(client, {:operation, operation}, buffer_timeout)
  end

  @doc """
  Registers a callback function to be called when log messages are received.

  ## Parameters

    * `client` - The client process
    * `callback` - A function that takes three arguments: level, data, and logger name

  The callback function will be called whenever a log message notification is received.
  """
  @spec register_log_callback(t, log_callback(), opts :: Keyword.t()) :: :ok
  def register_log_callback(client, callback, opts \\ []) when is_function(callback, 3) do
    timeout = opts[:timeout] || to_timeout(second: 5)
    GenServer.call(client, {:register_log_callback, callback}, timeout)
  end

  @doc """
  Unregisters a previously registered log callback.

  ## Parameters

    * `client` - The client process
    * `callback` - The callback function to unregister
  """
  @spec unregister_log_callback(t, opts :: Keyword.t()) :: :ok
  def unregister_log_callback(client, opts \\ []) do
    timeout = opts[:timeout] || to_timeout(second: 5)
    GenServer.call(client, :unregister_log_callback, timeout)
  end

  @doc """
  Registers a callback function to be called when progress notifications are received
  for the specified progress token.

  ## Parameters

    * `client` - The client process
    * `progress_token` - The progress token to watch for (string or integer)
    * `callback` - A function that takes three arguments: progress_token, progress, and total

  The callback function will be called whenever a progress notification with the
  matching token is received.
  """
  @spec register_progress_callback(
          t,
          String.t() | integer(),
          progress_callback(),
          opts :: Keyword.t()
        ) ::
          :ok
  def register_progress_callback(client, progress_token, callback, opts \\ [])
      when is_function(callback, 3) and (is_binary(progress_token) or is_integer(progress_token)) do
    timeout = opts[:timeout] || to_timeout(second: 5)

    GenServer.call(
      client,
      {:register_progress_callback, progress_token, callback},
      timeout
    )
  end

  @doc """
  Unregisters a previously registered progress callback for the specified token.

  ## Parameters

    * `client` - The client process
    * `progress_token` - The progress token to stop watching (string or integer)
  """
  @spec unregister_progress_callback(t, String.t() | integer(), opts :: Keyword.t()) ::
          :ok
  def unregister_progress_callback(client, progress_token, opts \\ [])
      when is_binary(progress_token) or is_integer(progress_token) do
    timeout = opts[:timeout] || to_timeout(second: 5)
    GenServer.call(client, {:unregister_progress_callback, progress_token}, timeout)
  end

  @doc """
  Sends a progress notification to the server for a long-running operation.

  ## Parameters

    * `client` - The client process
    * `progress_token` - The progress token provided in the original request (string or integer)
    * `progress` - The current progress value (number)
    * `total` - The optional total value for the operation (number)

  Returns `:ok` if notification was sent successfully, or `{:error, reason}` otherwise.
  """
  @spec send_progress(
          t,
          String.t() | integer(),
          number(),
          number() | nil,
          opts :: Keyword.t()
        ) ::
          :ok | {:error, term()}
  def send_progress(client, progress_token, progress, total \\ nil, opts \\ [])
      when is_number(progress) and (is_binary(progress_token) or is_integer(progress_token)) do
    timeout = opts[:timeout] || to_timeout(second: 5)

    GenServer.call(
      client,
      {:send_progress, progress_token, progress, total},
      timeout
    )
  end

  @doc """
  Cancels an in-progress request.

  ## Parameters

    * `client` - The client process
    * `request_id` - The ID of the request to cancel
    * `reason` - Optional reason for cancellation

  ## Returns

    * `:ok` if the cancellation was successful
    * `{:error, reason}` if an error occurred
    * `{:not_found, request_id}` if the request ID was not found
  """
  @spec cancel_request(t, String.t(), String.t(), opts :: Keyword.t()) ::
          :ok | {:error, Error.t()}
  def cancel_request(client, request_id, reason \\ "client_cancelled", opts \\ []) do
    timeout = opts[:timeout] || to_timeout(second: 5)
    GenServer.call(client, {:cancel_request, request_id, reason}, timeout)
  end

  @doc """
  Cancels all pending requests.

  ## Parameters

    * `client` - The client process
    * `reason` - Optional reason for cancellation (defaults to "client_cancelled")

  ## Returns

    * `{:ok, requests}` - A list of the Request structs that were cancelled
    * `{:error, reason}` - If an error occurred
  """

  @spec cancel_all_requests(t, String.t(), opts :: Keyword.t()) ::
          {:ok, list(Request.t())} | {:error, Error.t()}
  def cancel_all_requests(client, reason \\ "client_cancelled", opts \\ []) do
    timeout = opts[:timeout] || to_timeout(second: 5)
    GenServer.call(client, {:cancel_all_requests, reason}, timeout)
  end

  @doc """
  Adds a root directory to the client's roots list.

  ## Parameters

    * `client` - The client process
    * `uri` - The URI of the root directory (must start with "file://")
    * `name` - Optional human-readable name for the root
    * `opts` - Additional options
      * `:timeout` - Request timeout in milliseconds
  """
  @spec add_root(t, String.t(), String.t() | nil, opts :: Keyword.t()) :: :ok
  def add_root(client, uri, name \\ nil, opts \\ []) when is_binary(uri) do
    timeout = opts[:timeout] || to_timeout(second: 5)
    GenServer.call(client, {:add_root, uri, name}, timeout)
  end

  @doc """
  Removes a root directory from the client's roots list.

  ## Parameters

    * `client` - The client process
    * `uri` - The URI of the root directory to remove
    * `opts` - Additional options
      * `:timeout` - Request timeout in milliseconds
  """
  @spec remove_root(t, String.t(), opts :: Keyword.t()) :: :ok
  def remove_root(client, uri, opts \\ []) when is_binary(uri) do
    timeout = opts[:timeout] || to_timeout(second: 5)
    GenServer.call(client, {:remove_root, uri}, timeout)
  end

  @doc """
  Gets a list of all root directories.

  ## Parameters

    * `client` - The client process
    * `opts` - Additional options
      * `:timeout` - Request timeout in milliseconds
  """
  @spec list_roots(t, opts :: Keyword.t()) :: [map()]
  def list_roots(client, opts \\ []) do
    timeout = opts[:timeout] || to_timeout(second: 5)
    GenServer.call(client, :list_roots, timeout)
  end

  @doc """
  Clears all root directories.

  ## Parameters

    * `client` - The client process
    * `opts` - Additional options
      * `:timeout` - Request timeout in milliseconds
  """
  @spec clear_roots(t, opts :: Keyword.t()) :: :ok
  def clear_roots(client, opts \\ []) do
    timeout = opts[:timeout] || to_timeout(second: 5)
    GenServer.call(client, :clear_roots, timeout)
  end

  @doc """
  Registers a callback function to handle sampling requests from the server.

  The callback function will be called when the server sends a `sampling/createMessage` request.
  The callback should implement user approval and return the LLM response.

  ## Callback Function

  The callback receives the sampling parameters and must return:
  - `{:ok, response_map}` - Where response_map contains:
    - `"role"` - Usually "assistant"
    - `"content"` - Message content (text, image, or audio)
    - `"model"` - The model that was used
    - `"stopReason"` - Why generation stopped (e.g., "endTurn")
  - `{:error, reason}` - If the user rejects or an error occurs
  """
  @spec register_sampling_callback(
          t,
          (map() -> {:ok, map()} | {:error, String.t()})
        ) :: :ok
  def register_sampling_callback(client, callback) when is_function(callback, 1) do
    GenServer.call(client, {:register_sampling_callback, callback})
  end

  @doc """
  Unregisters the sampling callback.
  """
  @spec unregister_sampling_callback(t) :: :ok
  def unregister_sampling_callback(client) do
    GenServer.call(client, :unregister_sampling_callback)
  end

  @typedoc """
  Elicitation callback function type.

  Called when the server sends an `elicitation/create` request. The callback
  receives the human-readable `message` and the `requestedSchema` (a restricted
  JSON Schema subset). It must return one of:

    * `{:accept, content}` — user submitted `content` (a flat map matching the schema)
    * `:decline` — user explicitly declined
    * `:cancel` — user dismissed without an explicit choice
    * `{:error, reason}` — internal error; sent back as a JSON-RPC error
  """
  @type elicitation_callback ::
          (message :: String.t(), requested_schema :: map() ->
             {:accept, map()} | :decline | :cancel | {:error, String.t()})

  @doc """
  Registers a callback function to handle elicitation requests from the server.

  The client must advertise the `elicitation` capability during initialization
  for servers to send `elicitation/create` requests.

  Per the MCP specification, the client SHOULD present the request to the user
  with clear UI, allow them to review and modify their response, and provide
  decline/cancel options.
  """
  @spec register_elicitation_callback(t, elicitation_callback) :: :ok
  def register_elicitation_callback(client, callback) when is_function(callback, 2) do
    GenServer.call(client, {:register_elicitation_callback, callback})
  end

  @doc """
  Unregisters the elicitation callback.
  """
  @spec unregister_elicitation_callback(t) :: :ok
  def unregister_elicitation_callback(client) do
    GenServer.call(client, :unregister_elicitation_callback)
  end

  @doc """
  Closes the client connection and terminates the process.
  """
  @spec close(t) :: :ok
  def close(client) do
    GenServer.cast(client, :close)
  end

  @doc """
  Closes an owned connection tree within one finite budget. The result keeps
  transport-resource, client-worker and supervisor termination outcomes separate.
  A dead process without retained transport evidence is unconfirmed.
  """
  @spec close_connection(pid(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def close_connection(supervisor, opts \\ []),
    do: Backplane.McpProtocol.Client.Connection.close(supervisor, opts)

  # GenServer Callbacks

  @impl true
  def init(%{} = opts) do
    layer = opts.transport[:layer]
    name = opts.transport[:name] || layer
    protocol_version = opts.protocol_version
    transport = %{layer: layer, name: name}

    transport_parse_state =
      if function_exported?(layer, :transport_init, 1) do
        {:ok, ps} = layer.transport_init()
        ps
      end

    state =
      State.new(%{
        client_info: opts.client_info,
        capabilities: opts.capabilities,
        protocol_version: protocol_version,
        transport: transport,
        timeout: opts.timeout,
        transport_parse_state: transport_parse_state
      })

    client_name = get_in(opts, [:client_info, "name"])

    Logger.metadata(
      mcp_client: opts.name,
      mcp_client_name: client_name,
      mcp_transport: opts.transport
    )

    Logging.client_event("initializing", %{
      protocol_version: protocol_version,
      capabilities: opts.capabilities,
      transport: layer
    })

    Telemetry.execute(
      Telemetry.event_client_init(),
      %{system_time: System.system_time()},
      %{
        client_name: client_name,
        transport: transport,
        protocol_version: protocol_version,
        capabilities: opts.capabilities
      }
    )

    {:ok, state, :hibernate}
  end

  @impl true
  def handle_call({:seal_connection, deadline}, _from, state) do
    {report, state} = seal_connection(state, deadline)
    {:reply, {:ok, report}, state}
  end

  def handle_call({:register_tool_call, _, _, _}, _from, %{closing?: true} = state),
    do: {:reply, {:error, Error.transport(:connection_closed)}, state}

  def handle_call({:operation, _}, _from, %{closing?: true} = state),
    do: {:reply, {:error, Error.transport(:connection_closed)}, state}

  def handle_call({:listen_subscriptions, _, _, _}, _from, %{closing?: true} = state),
    do: {:reply, {:error, Error.transport(:connection_closed)}, state}

  def handle_call(
        {:register_tool_call, handle, %Operation{} = operation, deadline},
        {owner, _tag},
        state
      ) do
    cond do
      not OwnedRequest.owned_by?(handle, owner) ->
        {:reply, {:error, Error.transport(:request_owner_mismatch)}, state}

      (match?(%ResourceRequest{}, handle) or match?(%EventRequest{}, handle)) and
        is_integer(handle.retirement_deadline) and
          handle.retirement_deadline <= System.monotonic_time(:millisecond) ->
        {:reply, {:error, TrackedRetirement.error(handle, :unavailable)}, state}

      System.monotonic_time(:millisecond) >= deadline ->
        {:reply, {:error, Error.transport(:registration_timeout)}, state}

      not Process.alive?(owner) or
          (is_pid(operation.admission_owner) and not Process.alive?(operation.admission_owner)) ->
        {:reply, {:error, Error.transport(:request_owner_down)}, state}

      true ->
        case register_tool_call(state, OwnedRequest.bind_client(handle, self()), operation) do
          {:ok, registered_handle, updated_state} ->
            {:reply, {:ok, registered_handle}, updated_state}

          {:error, %Error{} = error, unchanged_state} ->
            {:reply, {:error, error}, unchanged_state}
        end
    end
  end

  def handle_call({:retire_tracked_request, handle, due}, {caller, _} = from, state),
    do: TrackedRetirement.retire(state, handle, caller, due, from)

  def handle_call({:operation, %Operation{method: method}}, _from, %{era: :modern} = state)
      when method in ["ping", "logging/setLevel"] do
    {:reply,
     {:error,
      Error.transport(:unsupported_operation, %{
        method: method,
        era: :modern
      })}, state}
  end

  def handle_call({:operation, %Operation{method: method}}, _from, %{era: :modern} = state)
      when method in ["resources/subscribe", "resources/unsubscribe"] do
    {:reply,
     {:error,
      Error.transport(:unsupported_operation, %{
        method: method,
        replacement: "subscriptions/listen"
      })}, state}
  end

  def handle_call({:operation, %Operation{method: method} = operation}, from, state)
      when method in ["ping", "tools/list"] do
    case State.validate_capability(state, method) do
      :ok ->
        {request_id, state} = State.add_request_from_operation(state, operation, from)
        state = retain_operation(state, request_id, operation)
        request = State.get_request(state, request_id)
        request = %{request | owner_monitor: Process.monitor(elem(from, 0))}
        state = put_pending_request(state, request_id, request)
        {:noreply, start_tool_call_dispatch(state, request_id, request)}

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  def handle_call({:operation, %Operation{} = operation}, from, state) do
    method = operation.method

    with :ok <- State.validate_capability(state, method),
         {request_id, pending_state} =
           State.add_request_from_operation(state, operation, from),
         pending_state = retain_operation(pending_state, request_id, operation),
         {:ok, request_data, request_context} <-
           prepare_request(operation, pending_state, request_id),
         :ok <-
           send_to_transport(state.transport, request_data,
             timeout: operation.timeout,
             request_context: request_context
           ) do
      Telemetry.execute(
        Telemetry.event_client_request(),
        %{system_time: System.system_time()},
        %{method: method, request_id: request_id}
      )

      {:noreply, pending_state}
    else
      err -> {:reply, err, state}
    end
  end

  def handle_call({:listen_subscriptions, filters, subscriber, opts}, from, state) do
    cond do
      not modern_state?(state) ->
        {:reply,
         {:error,
          Error.transport(:unsupported_operation, %{
            method: "subscriptions/listen",
            era: state.era
          })}, state}

      not is_pid(subscriber) ->
        {:reply, {:error, Error.protocol(:invalid_params, %{field: "subscriber"})}, state}

      not function_exported?(state.transport.layer, :open_stream, 3) or
          not function_exported?(state.transport.layer, :close_stream, 3) ->
        {:reply,
         {:error,
          Error.transport(:unsupported_operation, %{
            method: "subscriptions/listen",
            transport: state.transport.layer
          })}, state}

      true ->
        start_subscription(filters, subscriber, opts, from, state)
    end
  end

  def handle_call(
        {:close_subscription, %Subscription{id: id, client: client, pid: pid}, reason, timeout},
        _from,
        state
      )
      when client == self() and is_pid(pid) and is_binary(reason) do
    if Subscription.registered?(id, pid) do
      {:reply, Subscription.close(pid, reason, timeout), state}
    else
      {:reply, :ok, state}
    end
  end

  def handle_call({:close_subscription, %Subscription{}, _reason, _timeout}, _from, state) do
    {:reply, {:error, Error.transport(:subscription_not_found)}, state}
  end

  def handle_call({:merge_capabilities, additional_capabilities}, _from, state) do
    updated = State.merge_capabilities(state, additional_capabilities)
    {:reply, updated.capabilities, updated}
  end

  def handle_call(:get_server_capabilities, _from, state) do
    {:reply, State.get_server_capabilities(state), state}
  end

  def handle_call(:get_server_info, _from, state) do
    {:reply, State.get_server_info(state), state}
  end

  def handle_call(:get_protocol_info, _from, state) do
    {:reply, State.protocol_context(state), state}
  end

  def handle_call(:await_ready, _from, %{negotiation_status: :ready} = state) do
    {:reply, :ok, state}
  end

  def handle_call(
        :await_ready,
        _from,
        %{negotiation_status: :failed, negotiation_error: %Error{} = error} = state
      ) do
    {:reply, {:error, error}, state}
  end

  def handle_call(:await_ready, from, state) do
    {:noreply, %{state | ready_waiters: [from | state.ready_waiters]}}
  end

  def handle_call({:register_log_callback, callback}, _from, state) do
    {:reply, :ok, State.set_log_callback(state, callback)}
  end

  def handle_call(:unregister_log_callback, _from, state) do
    {:reply, :ok, State.clear_log_callback(state)}
  end

  def handle_call({:register_sampling_callback, callback}, _from, state) do
    {:reply, :ok, State.set_sampling_callback(state, callback)}
  end

  def handle_call(:unregister_sampling_callback, _from, state) do
    {:reply, :ok, State.clear_sampling_callback(state)}
  end

  def handle_call({:register_elicitation_callback, callback}, _from, state) do
    {:reply, :ok, State.set_elicitation_callback(state, callback)}
  end

  def handle_call(:unregister_elicitation_callback, _from, state) do
    {:reply, :ok, State.clear_elicitation_callback(state)}
  end

  def handle_call({:register_progress_callback, token, callback}, _from, state) do
    {:reply, :ok, State.register_progress_callback(state, token, callback)}
  end

  def handle_call({:unregister_progress_callback, token}, _from, state) do
    {:reply, :ok, State.unregister_progress_callback(state, token)}
  end

  def handle_call({:send_progress, progress_token, progress, total}, _from, state) do
    {:reply,
     with {:ok, notification} <-
            Message.encode_progress_notification(%{
              "progressToken" => progress_token,
              "progress" => progress,
              "total" => total
            }) do
       send_to_transport(state.transport, notification, timeout: state.timeout)
     end, state}
  end

  def handle_call({:add_root, uri, name}, _from, state) do
    {:reply, :ok, State.add_root(state, uri, name), {:continue, :roots_list_changed}}
  end

  def handle_call({:remove_root, uri}, _from, state) do
    {:reply, :ok, State.remove_root(state, uri), {:continue, :roots_list_changed}}
  end

  def handle_call(:list_roots, _from, state) do
    {:reply, State.list_roots(state), state}
  end

  def handle_call(:clear_roots, _from, state) do
    {:reply, :ok, State.clear_roots(state), {:continue, :roots_list_changed}}
  end

  def handle_call({:cancel_request, request_id, reason}, _from, state) do
    case find_request(state, request_id) do
      {active_request_id, %Request{} = request} ->
        if negotiation_request?(request) do
          {:reply, Error.transport(:request_not_found), state}
        else
          cancel_pending_request(state, active_request_id, request, reason)
        end

      nil ->
        {:reply, Error.transport(:request_not_found), state}
    end
  end

  def handle_call(
        {:cancel_verified_request, %{__struct__: family} = handle, reason, deadline},
        {caller, _} = from,
        state
      )
      when family in [ResourceRequest, EventRequest] do
    with true <- OwnedRequest.owned_by?(handle, caller),
         {request_id, %Request{} = request} <-
           find_request(state, OwnedRequest.logical_id(handle)),
         true <- matching_tool_call?(request, handle) do
      delivery = request_delivery(request)
      {_request, next} = State.remove_request(state, request_id)
      next = TrackedRetirement.mark(next, request, :cancelled)
      Request.reply(request, {:error, Error.transport(:request_cancelled, %{reason: reason})})
      timeout = max(deadline - System.monotonic_time(:millisecond), 0)

      report =
        Map.merge(cancellation_report(delivery), %{
          logical_id: request.logical_id,
          request_id: request.id,
          client_incarnation: state.client_incarnation,
          method: request.method,
          local_cleanup: :uncertain,
          cleanup_evidence: %{workers_down: false, transport: :uncertain}
        })

      case start_operation_task(fn ->
             cleanup =
               Backplane.McpProtocol.Client.RequestCleanup.release(
                 request,
                 state.transport,
                 deadline
               )

             notification =
               cond do
                 delivery == :not_sent ->
                   :not_needed

                 not cancellation_supported?(state) ->
                   :unsupported

                 System.monotonic_time(:millisecond) >= deadline ->
                   :timeout

                 true ->
                   case safe_send_cancellation(state, request.id, reason, deadline) do
                     :ok -> :accepted
                     _ -> :failed
                   end
               end

             report |> Map.merge(cleanup) |> Map.put(:notification_delivery, notification)
           end) do
        {:ok, task} ->
          timer_ref =
            Process.send_after(self(), {:cancellation_worker_timeout, task.ref}, timeout)

          worker = %{
            task: task,
            timer_ref: timer_ref,
            from: from,
            report: report,
            request_id: request.id,
            kind: :verified
          }

          {:noreply,
           %{next | cancellation_workers: Map.put(next.cancellation_workers, task.ref, worker)}}

        {:error, _} ->
          {:reply, {:ok, %{report | notification_delivery: :failed}}, next}
      end
    else
      false -> {:reply, {:error, Error.transport(:request_owner_mismatch)}, state}
      nil -> {:reply, {:error, Error.transport(:request_not_found)}, state}
    end
  end

  def handle_call(
        {:cancel_tool_call, handle, reason, notification_timeout},
        {caller, _tag} = from,
        state
      ) do
    with true <- OwnedRequest.owned_by?(handle, caller),
         {active_request_id, %Request{} = request} <-
           find_request(state, OwnedRequest.logical_id(handle)),
         true <- matching_tool_call?(request, handle) do
      cancel_owned_tool_call(
        state,
        active_request_id,
        request,
        reason,
        notification_timeout,
        from
      )
    else
      false -> {:reply, {:error, Error.transport(:request_owner_mismatch)}, state}
      nil -> {:reply, {:error, Error.transport(:request_not_found)}, state}
      _mismatch -> {:reply, {:error, Error.transport(:request_not_found)}, state}
    end
  end

  def handle_call({:cancel_all_requests, reason}, _from, state) do
    {_negotiation_requests, pending_requests} =
      state
      |> State.list_pending_requests()
      |> Enum.split_with(&negotiation_request?/1)

    if Enum.empty?(pending_requests) do
      {:reply, {:ok, []}, state}
    else
      {cancelled_requests, updated_state} =
        Enum.reduce(pending_requests, {[], state}, fn request, {cancelled, current_state} ->
          {_removed, current_state} = State.remove_request(current_state, request.id)
          current_state = TrackedRetirement.mark(current_state, request, :cancelled)
          stop_request_dispatch(request)
          stop_request_resolver(request)

          error =
            Error.transport(:request_cancelled, %{
              message: "Request cancelled by client",
              reason: reason
            })

          Request.reply(request, {:error, error})

          {[request | cancelled], current_state}
        end)

      cancelled_requests = Enum.reverse(cancelled_requests)

      updated_state =
        Enum.reduce(cancelled_requests, updated_state, fn request, current_state ->
          if Request.async?(request) do
            maybe_notify_terminal_async(current_state, request, reason)
          else
            best_effort_cancellation(current_state, request.id, reason)
            current_state
          end
        end)

      {:reply, {:ok, cancelled_requests}, updated_state}
    end
  end

  @impl true
  def handle_continue(:roots_list_changed, state) do
    if roots_list_changed_supported?(state) do
      Task.start(fn -> send_roots_list_changed_notification(state) end)
    end

    {:noreply, state}
  end

  @impl true
  def handle_cast(:close, state) do
    {:stop, :normal, state}
  end

  def handle_cast(:seal_admission, state), do: {:noreply, %{state | closing?: true}}

  def handle_cast(message, %{closing?: true} = state)
      when message in [:initialize, :negotiate],
      do: {:noreply, state}

  def handle_cast({:activate_tool_call, handle}, state) do
    case find_request(state, OwnedRequest.logical_id(handle)) do
      {request_id, %Request{dispatch_status: :registered} = request} ->
        if matching_tool_call?(request, handle) do
          {:noreply, activate_tool_call(state, request_id, request)}
        else
          {:noreply, state}
        end

      _missing_or_started ->
        {:noreply, state}
    end
  end

  def handle_cast({:abandon_tool_call, handle}, state) do
    case find_request(state, OwnedRequest.logical_id(handle)) do
      {request_id, %Request{} = request} ->
        if matching_tool_call?(request, handle) do
          {:noreply, settle_abandoned_tool_call(state, request_id, request)}
        else
          {:noreply, state}
        end

      nil ->
        {:noreply, state}
    end
  end

  def handle_cast({:cancel_tool_call_async, handle, caller, reason, timeout}, state) do
    with true <- OwnedRequest.owned_by?(handle, caller),
         {active_request_id, %Request{} = request} <-
           find_request(state, OwnedRequest.logical_id(handle)),
         true <- matching_tool_call?(request, handle) do
      delivery = request_delivery(request)
      updated_state = settle_owned_tool_call(state, active_request_id, request, reason, false)

      if delivery == :not_sent or not cancellation_supported?(state) do
        {:noreply, updated_state}
      else
        case start_cancellation_worker(
               updated_state,
               request.id,
               reason,
               timeout,
               nil,
               cancellation_report(delivery)
             ) do
          {:noreply, worker_state} -> {:noreply, worker_state}
          {:reply, _reply, worker_state} -> {:noreply, worker_state}
        end
      end
    else
      _missing_or_mismatch -> {:noreply, state}
    end
  end

  def handle_cast(:initialize, state) do
    Logging.client_event("handshake", "Making initial client <> server handshake")
    {:noreply, state |> Negotiation.begin() |> advance_negotiation()}
  end

  def handle_cast(:negotiate, state) do
    Logging.client_event("negotiating", %{preference: state.protocol_preference})
    {:noreply, state |> Negotiation.begin() |> advance_negotiation()}
  end

  def handle_cast({:session_expired, request_id}, state) do
    # Answer a dispatched caller before the synchronous initialize can block.
    # Direct sends receive the same error from the transport call itself.
    state =
      case State.get_request(state, request_id) do
        %Request{dispatch_status: :dispatching} = request ->
          fail_pending_request(request_id, request, Error.transport(:session_expired), state)

        _ ->
          state
      end

    handle_cast(:session_expired, state)
  end

  def handle_cast(
        :session_expired,
        %{era: :legacy, negotiation_status: :ready, closing?: false} = state
      ) do
    state = stop_tool_validator_task(state)
    Cache.clear_tool_validators(state.client_info["name"])
    {:noreply, state |> Negotiation.reinitialize() |> advance_negotiation()}
  end

  # A 404 on notifications/initialized has already failed the handshake.
  def handle_cast(:session_expired, state), do: {:noreply, state}

  @impl true
  def handle_cast({:response, response_data}, state) do
    case parse_response(response_data, state) do
      {:ok, messages, state} ->
        state =
          Enum.reduce(messages, state, fn message, acc ->
            handle_message(message, acc)
          end)

        {:noreply, state}

      {:error, error} ->
        Logging.client_event("decode_failed", %{error: error}, level: :warning)
        {:noreply, state}
    end
  rescue
    e ->
      err = Exception.format(:error, e, __STACKTRACE__)
      Logging.client_event("response_handling_failed", %{error: err}, level: :error)

      {:noreply, state}
  end

  defp parse_response(data, %{transport_parse_state: nil} = state) do
    case Message.decode(data) do
      {:ok, messages} -> {:ok, messages, state}
      {:error, _} = error -> error
    end
  end

  defp parse_response(data, %{transport: %{layer: layer}} = state) do
    case layer.parse(data, state.transport_parse_state) do
      {:ok, messages, new_parse_state} ->
        {:ok, messages, %{state | transport_parse_state: new_parse_state}}

      {:error, _} = error ->
        error
    end
  end

  # Server request handling

  defp handle_server_request(%{"method" => method, "id" => _id} = request, state)
       when method in ["roots/list", "sampling/createMessage", "elicitation/create"] do
    if modern_state?(state) do
      {:noreply, state}
    else
      dispatch_legacy_input_request(request, state)
    end
  end

  defp handle_server_request(%{"method" => "ping", "id" => id}, state) do
    with {:ok, response_data} <- Message.encode_response(%{"result" => %{}}, id),
         :ok <- send_to_transport(state.transport, response_data, timeout: state.timeout) do
      {:noreply, state}
    else
      err ->
        Logging.client_event("ping_response_error", %{id: id, error: err}, level: :error)

        Telemetry.execute(
          Telemetry.event_client_error(),
          %{system_time: System.system_time()},
          %{method: "ping", request_id: id, error: err}
        )

        {:noreply, state}
    end
  end

  defp handle_legacy_roots_request(%{"id" => id}, state) do
    roots = State.list_roots(state)
    roots_result = %{"roots" => roots}
    roots_count = Enum.count(roots)

    with {:ok, response_data} <-
           Message.encode_response(%{"result" => roots_result}, id),
         :ok <- send_to_transport(state.transport, response_data, timeout: state.timeout) do
      Logging.client_event("roots_list_request", %{id: id, roots_count: roots_count})

      Telemetry.execute(
        Telemetry.event_client_roots(),
        %{system_time: System.system_time()},
        %{action: :list, count: roots_count, request_id: id}
      )

      {:noreply, state}
    else
      err ->
        Logging.client_event("roots_list_error", %{id: id, error: err}, level: :error)

        Telemetry.execute(
          Telemetry.event_client_error(),
          %{system_time: System.system_time()},
          %{method: "roots/list", request_id: id, error: err}
        )

        {:noreply, state}
    end
  end

  defp handle_legacy_sampling_request(request, state) do
    {:noreply, Sampling.handle_request(request, state)}
  end

  defp handle_legacy_elicitation_request(request, state) do
    {:noreply, Elicitation.handle_request(request, state)}
  end

  defp dispatch_legacy_input_request(%{"method" => "roots/list"} = request, state),
    do: handle_legacy_roots_request(request, state)

  defp dispatch_legacy_input_request(%{"method" => "sampling/createMessage"} = request, state),
    do: handle_legacy_sampling_request(request, state)

  defp dispatch_legacy_input_request(%{"method" => "elicitation/create"} = request, state),
    do: handle_legacy_elicitation_request(request, state)

  def handle_info({:resource_retirement_result, id, token, report, from}, state),
    do: {:noreply, TrackedRetirement.finish(state, id, token, report, from)}

  def handle_info({:resource_retirement_timeout, id, token}, state),
    do: {:noreply, TrackedRetirement.timeout(state, id, token)}

  def handle_info({:resource_retirement_expired, id}, state),
    do: {:noreply, TrackedRetirement.expired(state, id)}

  @impl true
  def handle_info({:DOWN, monitor, :process, owner, _reason}, state)
      when is_reference(monitor) and is_pid(owner) do
    case find_request_by_owner_monitor(state, monitor, owner) do
      {request_id, request} ->
        {:noreply, cancel_owner_down_tool_call(state, request_id, request)}

      nil ->
        case TrackedRetirement.owner_down(state, monitor) do
          {true, next} ->
            {:noreply, next}

          {false, _} ->
            case TrackedRetirement.cleanup_down(state, monitor) do
              {true, next} -> {:noreply, next}
              {false, _} -> handle_unmatched_down(monitor, owner, state)
            end
        end
    end
  end

  def handle_info({:request_timeout, request_id}, state) do
    case State.handle_request_timeout(state, request_id) do
      {nil, state} ->
        {:noreply, state}

      {request, updated_state} ->
        updated_state = TrackedRetirement.mark(updated_state, request, :timed_out)
        stop_request_dispatch(request)
        best_effort_transport_cancel(updated_state, request)
        stop_request_resolver(request)
        elapsed_ms = Request.elapsed_time(request)

        error =
          Error.transport(:request_timeout, %{
            message: "Request timed out after #{elapsed_ms}ms"
          })

        if negotiation_request?(request) do
          {:noreply,
           updated_state
           |> Negotiation.handle_error(request, error)
           |> advance_negotiation()}
        else
          Request.reply(request, {:error, error})

          if Request.async?(request) do
            {:noreply, maybe_notify_terminal_async(updated_state, request, "timeout")}
          else
            best_effort_cancellation(updated_state, request_id, "timeout")
            {:noreply, updated_state}
          end
        end
    end
  end

  def handle_info({task_ref, result}, state) when is_reference(task_ref) do
    cond do
      match?(%Task{ref: ^task_ref}, state.tool_validator_task) ->
        {:noreply, handle_tool_validator_result(state, task_ref, result)}

      worker = state.cancellation_workers[task_ref] ->
        {:noreply, finish_cancellation_worker(state, task_ref, worker, result)}

      dispatch = find_request_by_dispatch_ref(state, task_ref) ->
        {request_id, request} = dispatch
        Process.demonitor(task_ref, [:flush])
        {:noreply, finish_tool_call_dispatch(state, request_id, request, result)}

      true ->
        handle_resolution_result(task_ref, result, state)
    end
  end

  def handle_info({:cancellation_worker_timeout, task_ref}, state) when is_reference(task_ref) do
    case state.cancellation_workers[task_ref] do
      nil ->
        {:noreply, state}

      worker ->
        stop_supervised_task(worker.task)
        {:noreply, finish_cancellation_worker(state, task_ref, worker, {:error, :timeout})}
    end
  end

  def handle_info({:mcp_subscription_down, subscription_id, pid}, state) when is_pid(pid) do
    Subscription.unregister(subscription_id, pid)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp handle_resolution_result(task_ref, resolution, state) do
    case find_request_by_task_ref(state, task_ref) do
      nil ->
        {:noreply, state}

      {request_id, request} ->
        Process.demonitor(task_ref, [:flush])
        {:noreply, handle_input_resolution(request_id, request, resolution, state)}
    end
  end

  @impl true
  def terminate(reason, %{client_info: %{"name" => name}} = state) do
    Logging.client_event("terminating", %{
      name: name,
      reason: reason
    })

    pending_requests = State.list_pending_requests(state)
    pending_count = length(pending_requests)

    if pending_count > 0 do
      Logging.client_event("pending_requests", %{
        count: pending_count
      })
    end

    Telemetry.execute(
      Telemetry.event_client_terminate(),
      %{system_time: System.system_time()},
      %{
        client_name: name,
        reason: reason,
        pending_requests: pending_count
      }
    )

    for request <- pending_requests do
      stop_request_dispatch(request)
      stop_request_resolver(request)

      error =
        Error.transport(:request_cancelled, %{
          message: "Request cancelled by client",
          reason: "client closed"
        })

      if !negotiation_request?(request) do
        Request.reply(request, {:error, error})

        unless Request.async?(request) do
          send_notification(state, "notifications/cancelled", %{
            "requestId" => request.id,
            "reason" => "client closed"
          })
        end
      end
    end

    Enum.each(state.cancellation_workers, fn {_ref, worker} ->
      Process.cancel_timer(worker.timer_ref)
      stop_supervised_task(worker.task)
    end)

    for waiter <- state.ready_waiters do
      GenServer.reply(waiter, {:error, Error.transport(:client_terminated, %{reason: reason})})
    end

    Backplane.McpProtocol.Client.Connection.release_workers(
      TrackedRetirement.all_workers(state),
      System.monotonic_time(:millisecond) + 1_000
    )

    TrackedRetirement.clear(state)
    Subscription.client_closing_all(reason)
    stop_tool_validator_task(state)
    Catalog.cleanup(catalog_key(state))
    Cache.cleanup(state.client_info["name"])

    unless state.closing?, do: state.transport.layer.shutdown(state.transport.name)
  end

  # Message handling

  defp handle_message(message, state) do
    if modern_state?(state) and (Message.is_response(message) or Message.is_error(message)) and
         Subscription.dispatch(message) do
      state
    else
      do_handle_message(message, state)
    end
  end

  defp do_handle_message(message, state) do
    cond do
      Message.is_error(message) ->
        Logging.message("incoming", "error", message["id"], incoming_error_identity(message))
        handle_error_response(message, message["id"], state)

      Message.is_response(message) ->
        Logging.message(
          "incoming",
          "response",
          message["id"],
          incoming_response_identity(message)
        )

        handle_success_response(message, message["id"], state)

      Message.is_notification(message) ->
        Logging.message("incoming", "notification", nil, incoming_notification_identity(message))

        cond do
          modern_state?(state) and Subscription.routable?(message) ->
            _handled? = Subscription.dispatch(message)
            state

          message["method"] == "notifications/cancelled" ->
            handle_cancelled_notification(message, state)

          true ->
            Handlers.handle_notification(message, state)
        end

      Message.is_request(message) ->
        Logging.message("incoming", "request", message["id"], incoming_request_identity(message))
        {_, state} = handle_server_request(message, state)
        state

      true ->
        state
    end
  end

  # Response handling

  defp handle_error_response(%{"error" => json_error, "id" => id}, id, state) do
    case State.remove_request(state, id) do
      {nil, state} ->
        log_unknown_error_response(id, json_error)
        state

      {request, updated_state} ->
        updated_state = TrackedRetirement.mark(updated_state, request, :failed)
        stop_request_dispatch(request)
        stop_request_resolver(request)

        if negotiation_request?(request) do
          error = normalize_json_rpc_error(json_error)
          elapsed_ms = Request.elapsed_time(request)
          log_error_response(request, id, elapsed_ms, json_error)

          updated_state
          |> Negotiation.handle_error(request, error)
          |> advance_negotiation()
        else
          process_error_response(request, json_error, id, updated_state)
        end
    end
  end

  defp handle_cancelled_notification(%{"params" => params}, state) when is_map(params) do
    request_id = params["requestId"]
    reason = Map.get(params, "reason", "unknown")

    case State.remove_request(state, request_id) do
      {nil, updated_state} ->
        updated_state

      {request, updated_state} ->
        updated_state = TrackedRetirement.mark(updated_state, request, :cancelled)
        stop_request_dispatch(request)
        stop_request_resolver(request)

        Logging.client_event("request_cancelled", %{id: request_id, reason: reason})

        error =
          Error.transport(:request_cancelled, %{
            message: "Request cancelled by server",
            reason: reason
          })

        Request.reply(request, {:error, error})
        updated_state
    end
  end

  defp handle_cancelled_notification(_message, state), do: state

  defp log_unknown_error_response(id, json_error) do
    Logging.client_event(
      "unknown_error_response",
      Map.put(unknown_error_response_meta(json_error), :id, id)
    )
  end

  defp unknown_error_response_meta(%{} = error) do
    %{code: error["code"], message: error["message"]}
  end

  defp unknown_error_response_meta(_error), do: %{malformed_error: true}

  defp process_error_response(request, json_error, id, state) do
    error = normalize_json_rpc_error(json_error)
    elapsed_ms = Request.elapsed_time(request)

    log_error_response(request, id, elapsed_ms, json_error)
    Request.reply(request, {:error, error})

    state
  end

  defp log_error_response(request, id, elapsed_ms, error) do
    Logging.client_event("error_response", %{
      id: id,
      method: request.method
    })

    meta = error_response_meta(error)

    Telemetry.execute(
      Telemetry.event_client_error(),
      %{duration: elapsed_ms, system_time: System.system_time()},
      Map.merge(%{id: id, method: request.method}, meta)
    )
  end

  defp normalize_json_rpc_error(%{"code" => code, "message" => message} = error)
       when is_integer(code) and is_binary(message) do
    Error.from_json_rpc(error)
  end

  defp normalize_json_rpc_error(_error) do
    Error.transport(:malformed_response, %{message: "Malformed JSON-RPC error response"})
  end

  defp error_response_meta(%{"code" => code, "message" => message})
       when is_integer(code) and is_binary(message) do
    %{error_code: code, error_message: message}
  end

  defp error_response_meta(errors) when is_list(errors) do
    %{errors: Enum.map(errors, &validation_error_meta/1)}
  rescue
    _error -> %{malformed_error: true}
  end

  defp error_response_meta(_error), do: %{malformed_error: true}

  defp validation_error_meta(%Formata.Error{} = error),
    do: Map.take(error, [:kind, :code, :message, :path, :schema_path])

  defp validation_error_meta(%Formata.NativeSchema.Error{} = error),
    do: Formata.NativeSchema.Error.error_to_map(error)

  defp handle_success_response(%{"id" => id, "result" => result}, id, state) do
    case State.get_request(state, id) do
      nil ->
        Logging.client_event("unknown_response", %{id: id})
        state

      %Request{} = request ->
        if negotiation_request?(request) do
          {_request, updated_state} = State.remove_request(state, id)

          updated_state
          |> Negotiation.handle_result(request, result)
          |> advance_negotiation()
        else
          route_operation_result(request, result, id, state)
        end
    end
  end

  defp route_operation_result(request, result, id, state) do
    case ResultRouter.route(request, result, state) do
      {:complete, _response, _state} ->
        {_request, updated_state} = State.remove_request(state, id)
        stop_request_dispatch(request)
        stop_request_resolver(request)
        process_successful_response(request, result, id, updated_state)

      {:input_required, %MRTR{} = continuation, _state} ->
        if match?(%Task{}, request.resolver_task) do
          state
        else
          stop_request_dispatch(request)
          request = %{request | dispatch_task: nil, dispatch_status: :accepted}
          state = put_pending_request(state, id, request)
          start_input_resolution(id, request, continuation, state)
        end

      {:error, %Error{} = error, _state} ->
        fail_pending_request(id, request, error, state)
    end
  end

  defp start_input_resolution(request_id, request, continuation, state) do
    case Task.Supervisor.start_link() do
      {:ok, supervisor} ->
        case start_resolver_task(supervisor, continuation, state) do
          {:ok, task} ->
            request = %{
              request
              | continuation: continuation,
                resolver_supervisor: supervisor,
                resolver_task: task
            }

            put_pending_request(state, request_id, request)

          {:error, _reason} ->
            stop_resolver_supervisor(supervisor)
            fail_pending_request(request_id, request, input_resolution_error(), state)
        end

      {:error, _reason} ->
        fail_pending_request(request_id, request, input_resolution_error(), state)
    end
  end

  defp start_resolver_task(supervisor, continuation, state) do
    {:ok,
     Task.Supervisor.async_nolink(supervisor, fn ->
       InputHandler.resolve(continuation.input_requests, state)
     end)}
  rescue
    _exception -> {:error, :resolver_start_failed}
  catch
    _kind, _reason -> {:error, :resolver_start_failed}
  end

  defp handle_input_resolution(request_id, request, {:ok, input_responses}, state)
       when is_map(input_responses) do
    stop_request_resolver(request)

    if MapSet.new(Map.keys(input_responses)) ==
         MapSet.new(Map.keys(request.continuation.input_requests)) do
      retry_request(request_id, clear_request_resolver(request), input_responses, state)
    else
      fail_pending_request(request_id, request, input_resolution_error(), state)
    end
  end

  defp handle_input_resolution(request_id, request, {:error, %Error{} = error}, state) do
    updated_state = fail_pending_request(request_id, request, error, state)
    best_effort_cancellation(updated_state, request.id, "input resolution failed")
    updated_state
  end

  defp handle_input_resolution(request_id, request, _invalid, state) do
    updated_state = fail_pending_request(request_id, request, input_resolution_error(), state)
    best_effort_cancellation(updated_state, request.id, "input resolution failed")
    updated_state
  end

  defp retry_request(request_id, request, input_responses, state) do
    with :ok <- TrackedRetirement.continuation_admission(state, request) do
      case Request.remaining_time(request) do
        remaining when is_integer(remaining) and remaining > 0 ->
          continuation = request.continuation
          params = MRTR.retry_params(continuation, input_responses)

          operation =
            Operation.new(%{
              method: request.method,
              params: params,
              extra_meta: request.extra_meta,
              progress_opts: request.progress_opts,
              timeout: remaining
            })

          retry_with_fresh_id(request_id, request, operation, state)

        _expired ->
          timeout_pending_request(request_id, request, state)
      end
    else
      {:error, %Error{} = error} -> fail_pending_request(request_id, request, error, state)
    end
  end

  defp retry_with_fresh_id(request_id, request, operation, state) do
    if Request.async?(request) do
      retry_async_with_fresh_id(request_id, request, operation, state)
    else
      retry_sync_with_fresh_id(request_id, request, operation, state)
    end
  end

  defp retry_async_with_fresh_id(request_id, request, operation, state) do
    retry_id = ID.generate_request_id()

    case Request.remaining_time(request) do
      remaining when is_integer(remaining) and remaining > 0 ->
        Process.cancel_timer(request.timer_ref)
        timer_ref = Process.send_after(self(), {:request_timeout, retry_id}, remaining)

        request = %{
          request
          | id: retry_id,
            timer_ref: timer_ref,
            params: operation.params,
            continuation: nil,
            resolver_supervisor: nil,
            resolver_task: nil,
            dispatch_task: nil,
            dispatch_status: :registered
        }

        state = %{
          state
          | pending_requests:
              state.pending_requests
              |> Map.delete(request_id)
              |> Map.put(retry_id, request)
        }

        activate_tool_call(state, retry_id, request)

      _expired ->
        timeout_pending_request(request_id, request, state, retry_id)
    end
  end

  defp retry_sync_with_fresh_id(request_id, request, operation, state) do
    retry_id = ID.generate_request_id()

    result =
      with {:ok, request_data, request_context} <-
             prepare_request(operation, state, retry_id) do
        safe_send_to_transport(state.transport, request_data,
          timeout: operation.timeout,
          request_context: request_context
        )
      end

    case {result, Request.remaining_time(request)} do
      {:ok, remaining} when is_integer(remaining) and remaining > 0 ->
        Process.cancel_timer(request.timer_ref)
        timer_ref = Process.send_after(self(), {:request_timeout, retry_id}, remaining)

        request = %{
          request
          | id: retry_id,
            timer_ref: timer_ref,
            continuation: nil,
            resolver_supervisor: nil,
            resolver_task: nil
        }

        pending_requests =
          state.pending_requests
          |> Map.delete(request_id)
          |> Map.put(retry_id, request)

        Telemetry.execute(
          Telemetry.event_client_request(),
          %{system_time: System.system_time()},
          %{method: request.method, request_id: retry_id, retry: true}
        )

        %{state | pending_requests: pending_requests}

      {{:error, %Error{}}, _remaining} ->
        updated_state =
          fail_pending_request(
            request_id,
            request,
            sanitized_retry_send_error(),
            state
          )

        best_effort_cancellation(updated_state, request.id, "retry send failed")
        updated_state

      {{:error, _reason}, _remaining} ->
        updated_state =
          fail_pending_request(
            request_id,
            request,
            sanitized_retry_send_error(),
            state
          )

        best_effort_cancellation(updated_state, request.id, "retry send failed")
        updated_state

      {:ok, _expired} ->
        timeout_pending_request(request_id, request, state, retry_id)
    end
  end

  defp timeout_pending_request(request_id, request, state, cancellation_id \\ nil) do
    elapsed_ms = Request.elapsed_time(request)

    error =
      Error.transport(:request_timeout, %{
        message: "Request timed out after #{elapsed_ms}ms"
      })

    updated_state = fail_pending_request(request_id, request, error, state)
    best_effort_cancellation(updated_state, cancellation_id || request.id, "timeout")
    updated_state
  end

  defp fail_pending_request(request_id, request, %Error{} = error, state) do
    case State.get_request(state, request_id) do
      %Request{} ->
        {_request, updated_state} = State.remove_request(state, request_id)
        updated_state = TrackedRetirement.mark(updated_state, request, :failed)
        stop_request_dispatch(request)
        stop_request_resolver(request)
        Request.reply(request, {:error, error})

        Logging.client_event("operation_failed", %{
          id: request_id,
          method: request.method,
          reason: error.reason
        })

        updated_state

      nil ->
        state
    end
  end

  defp input_resolution_error do
    Error.protocol(:internal_error, %{message: "Input resolution failed"})
  end

  defp sanitized_retry_send_error do
    Error.transport(:send_failure, %{message: "MRTR retry send failed"})
  end

  defp process_successful_response(%{method: "tools/call"} = request, result, id, state) do
    response = Response.from_json_rpc(%{"result" => result, "id" => id})
    response = %{response | method: request.method}
    elapsed_ms = Request.elapsed_time(request)

    client = state.client_info["name"]
    structured = if is_map(result), do: Map.fetch(result, "structuredContent"), else: :error
    tool = request.params["name"]
    validator = Cache.get_tool_validator(client, tool)

    if match?({:ok, _}, structured) and is_function(validator, 1) do
      {:ok, structured} = structured

      case validator.(structured) do
        {:ok, _} ->
          Request.reply(request, {:ok, response})

        {:error, errors} ->
          log_error_response(request, id, elapsed_ms, errors)

          Request.reply(
            request,
            {:error,
             Error.protocol(:parse_error, %{
               errors: Enum.map(errors, &validation_error_meta/1),
               tool: tool,
               request_id: request.id,
               request_params: Map.drop(request.base_params, ["inputResponses", "requestState"]),
               request_method: request.method
             })}
          )
      end
    else
      log_success_response(request, id, elapsed_ms)
      Request.reply(request, {:ok, response})
    end

    state
  end

  defp process_successful_response(request, result, id, state) do
    result = maybe_replace_tool_catalog(request, result, state)
    response = Response.from_json_rpc(%{"result" => result, "id" => id})
    response = %{response | method: request.method}
    elapsed_ms = Request.elapsed_time(request)

    log_success_response(request, id, elapsed_ms)

    method = request.method

    if method == "ping",
      do: Request.reply(request, :pong),
      else: Request.reply(request, {:ok, response})

    if method == "tools/list" do
      refresh_tool_validators(state, response.result["tools"])
    else
      state
    end
  end

  defp refresh_tool_validators(state, tools) do
    state = stop_tool_validator_task(state)
    client = state.client_info["name"]
    Cache.clear_tool_validators(client)

    task =
      Task.Supervisor.async_nolink(@tool_validator_supervisor, fn ->
        validator_task =
          Task.async(fn ->
            Cache.compile_tool_validators(client, tools, state.protocol_version)
          end)

        case Task.yield(validator_task, @tool_validator_compile_timeout) ||
               Task.shutdown(validator_task, :brutal_kill) do
          {:ok, validators} -> {:ok, validators}
          {:exit, reason} -> {:error, reason}
          nil -> {:error, :compile_timeout}
        end
      end)

    %{state | tool_validator_task: task}
  rescue
    error ->
      Logging.client_event("schema_validation_disabled", %{
        client: state.client_info["name"],
        reason: Exception.message(error)
      })

      clear_tool_validator_task(state)
  catch
    :exit, reason ->
      Logging.client_event("schema_validation_disabled", %{
        client: state.client_info["name"],
        reason: reason
      })

      clear_tool_validator_task(state)
  end

  defp stop_tool_validator_task(%{tool_validator_task: %Task{} = task} = state) do
    Process.demonitor(task.ref, [:flush])

    if Process.alive?(task.pid) do
      Task.Supervisor.terminate_child(@tool_validator_supervisor, task.pid)
    end

    clear_tool_validator_task(state)
  rescue
    _error -> clear_tool_validator_task(state)
  catch
    :exit, _reason -> clear_tool_validator_task(state)
  end

  defp stop_tool_validator_task(state), do: clear_tool_validator_task(state)

  defp clear_tool_validator_task(state) do
    %{state | tool_validator_task: nil}
  end

  defp log_success_response(request, id, elapsed_ms) do
    Logging.client_event("success_response", %{id: id, method: request.method})

    Telemetry.execute(
      Telemetry.event_client_response(),
      %{duration: elapsed_ms, system_time: System.system_time()},
      %{
        id: id,
        method: request.method,
        status: :success
      }
    )
  end

  # Helper functions

  defp start_subscription(filters, subscriber, opts, from, state) do
    timeout = Keyword.get(opts, :timeout, @default_operation_timeout)

    with true <- valid_subscription_timeout?(timeout),
         transport_pid when is_pid(transport_pid) <- resolve_transport_pid(state.transport.name),
         {:ok, notifications} <- Subscription.normalize_filters(filters) do
      deadline = System.monotonic_time(:millisecond) + timeout

      operation =
        Operation.new(%{
          method: "subscriptions/listen",
          params: %{"notifications" => notifications},
          extra_meta: Keyword.get(opts, :meta, %{}),
          timeout: timeout
        })

      subscription_id = ID.generate_request_id()

      with {:ok, encoded_request, request_context} <-
             prepare_request(operation, state, subscription_id),
           {:ok, subscription_pid} <-
             Subscription.start(%{
               id: subscription_id,
               client: self(),
               subscriber: subscriber,
               waiter: from,
               requested_notifications: notifications,
               transport: state.transport,
               transport_pid: transport_pid,
               timeout: remaining_timeout(deadline)
             }) do
        Subscription.register(subscription_id, subscription_pid)

        open_opts = [
          owner: subscription_pid,
          request_context: request_context,
          subscription_id: subscription_id,
          timeout: remaining_timeout(deadline)
        ]

        case safe_open_stream(state.transport, transport_pid, encoded_request, open_opts) do
          {:ok, stream} ->
            case Subscription.attach_stream(subscription_pid, stream, remaining_timeout(deadline)) do
              :ok ->
                {:noreply, state}

              {:error, %Error{} = error} ->
                Subscription.unregister(subscription_id, subscription_pid)

                close_opened_stream(
                  state.transport.layer,
                  transport_pid,
                  stream,
                  subscription_id,
                  @subscription_cleanup_timeout
                )

                stop_subscription(subscription_pid)
                GenServer.reply(from, {:error, error})
                {:noreply, state}
            end

          {:error, reason} ->
            error = normalize_subscription_stream_error(reason)
            Subscription.unregister(subscription_id, subscription_pid)
            Subscription.fail(subscription_pid, error)
            {:noreply, state}
        end
      else
        {:error, %Error{} = error} -> {:reply, {:error, error}, state}
        {:error, reason} -> {:reply, {:error, normalize_subscription_stream_error(reason)}, state}
      end
    else
      false -> {:reply, {:error, Error.protocol(:invalid_params, %{field: "timeout"})}, state}
      {:error, %Error{} = error} -> {:reply, {:error, error}, state}
      nil -> {:reply, {:error, Error.transport(:subscription_transport_down)}, state}
    end
  end

  defp safe_open_stream(transport, transport_pid, encoded_request, opts) do
    transport.layer.open_stream(transport_pid, encoded_request, opts)
  rescue
    exception -> {:error, {:stream_open_exception, Exception.message(exception)}}
  catch
    :exit, reason -> {:error, {:stream_open_exit, reason}}
  end

  defp close_opened_stream(layer, transport_pid, stream, subscription_id, timeout) do
    result =
      try do
        layer.close_stream(transport_pid, stream,
          subscription_id: subscription_id,
          reason: "subscription attach failed",
          timeout: timeout
        )
      rescue
        _exception -> {:error, :stream_close_exception}
      catch
        :exit, _reason -> {:error, :stream_close_exit}
      end

    if result != :ok and is_pid(stream) and Process.alive?(stream) do
      Process.exit(stream, :kill)
    end

    :ok
  end

  defp stop_subscription(pid) when is_pid(pid) do
    if Process.alive?(pid), do: Process.exit(pid, :kill)
    :ok
  end

  defp normalize_subscription_stream_error(%Error{} = error), do: error

  defp normalize_subscription_stream_error(reason) do
    Error.transport(:subscription_stream_failed, %{reason: reason})
  end

  defp advance_negotiation({:send, %Operation{} = operation, state}) do
    {request_id, pending_state} =
      State.add_request_from_operation(state, operation, {self(), make_ref()})

    result =
      with {:ok, request_data, request_context} <-
             prepare_request(operation, pending_state, request_id) do
        safe_send_to_transport(
          pending_state.transport,
          request_data,
          timeout: operation.timeout,
          request_context: request_context
        )
      end

    case result do
      :ok ->
        pending_state

      {:error, reason} ->
        {request, cleaned_state} = State.remove_request(pending_state, request_id)
        error = normalize_negotiation_error(reason)

        cleaned_state
        |> Negotiation.handle_error(request, error)
        |> advance_negotiation()
    end
  end

  defp advance_negotiation({:ready, %{era: :legacy} = state}) do
    case safe_send_notification(state, "notifications/initialized") do
      :ok ->
        complete_negotiation(state)

      {:error, reason} ->
        # The peer's initialize result is provisional until it accepts this notification.
        state = %{
          state
          | server_capabilities: nil,
            server_info: nil,
            negotiated_version: nil,
            peer_versions: []
        }

        fail_negotiation(state, normalize_negotiation_error(reason))
    end
  end

  defp advance_negotiation({:ready, state}), do: complete_negotiation(state)
  defp advance_negotiation({:error, %Error{} = error, state}), do: fail_negotiation(state, error)

  defp complete_negotiation(state) do
    Logging.client_event("negotiated", %{
      era: state.era,
      protocol_version: state.negotiated_version,
      server_info: state.server_info,
      capabilities: state.server_capabilities
    })

    Enum.each(state.ready_waiters, &GenServer.reply(&1, :ok))
    %{state | ready_waiters: []}
  end

  defp fail_negotiation(state, error) do
    state = %{state | negotiation_status: :failed, negotiation_error: error}

    Logging.client_event("negotiation_failed", %{
      error: error,
      protocol_preference: state.protocol_preference,
      era: state.era
    })

    Enum.each(state.ready_waiters, &GenServer.reply(&1, {:error, error}))
    %{state | ready_waiters: []}
  end

  defp safe_send_to_transport(transport, data, opts) do
    send_to_transport(transport, data, opts)
  rescue
    error ->
      {:error,
       Error.transport(:send_failure, %{
         original_reason: Exception.format(:error, error, __STACKTRACE__)
       })}
  catch
    :exit, reason -> {:error, Error.transport(:send_failure, %{original_reason: reason})}
  end

  defp safe_send_notification(%{era: :legacy} = state, method, params \\ %{}) do
    with {:ok, notification_data} <- encode_notification(method, params) do
      opts = [
        timeout: state.timeout,
        request_context: RequestContext.new(method, params, state)
      ]

      safe_send_to_transport(state.transport, notification_data, opts)
    end
  end

  defp normalize_negotiation_error(%Error{} = error), do: error

  defp normalize_negotiation_error(reason) do
    Error.protocol(:internal_error, %{original_reason: reason})
  end

  defp negotiation_request?(%Request{method: method}) do
    method in ["initialize", "server/discover"]
  end

  defp prepare_request(%Operation{} = operation, state, request_id) do
    extra_meta = progress_metadata(operation.extra_meta, operation.progress_opts)
    params = Metadata.attach(operation.params, state, extra_meta)

    with {:ok, parameter_headers} <- catalog_parameter_headers(operation, state),
         request_context =
           RequestContext.new(operation.method, params, state,
             parameter_headers: parameter_headers
           ),
         {:ok, request_data} <-
           encode_prepared_request(operation.method, params, request_id, request_context) do
      {:ok, request_data, request_context}
    end
  end

  defp maybe_replace_tool_catalog(
         %{method: "tools/list"} = request,
         %{"tools" => tools} = result,
         state
       )
       when is_list(tools) do
    if modern_streamable_http?(state) do
      request_cursor = Map.get(request.base_params, "cursor")
      next_cursor = if is_binary(result["nextCursor"]), do: result["nextCursor"]

      {page_tools, _snapshot} =
        Catalog.put_page(catalog_key(state), request_cursor, next_cursor, tools)

      Map.put(result, "tools", page_tools)
    else
      result
    end
  end

  defp maybe_replace_tool_catalog(_request, result, _state), do: result

  defp catalog_parameter_headers(%Operation{method: "tools/call", params: params}, state) do
    if modern_streamable_http?(state) do
      snapshot = Catalog.current(catalog_key(state))
      tool_name = params["name"]
      arguments = Map.get(params, "arguments", %{})

      case Catalog.parameter_headers(snapshot, tool_name, arguments) do
        {:ok, headers} ->
          {:ok, headers}

        {:error, reason} ->
          {:error, Error.protocol(:invalid_params, %{field: "arguments", reason: reason})}
      end
    else
      {:ok, %{}}
    end
  end

  defp catalog_parameter_headers(%Operation{}, _state), do: {:ok, %{}}

  defp modern_streamable_http?(state) do
    modern_state?(state) and state.transport.layer == StreamableHTTP
  end

  defp catalog_key(state), do: state.client_info["name"]

  defp progress_metadata(extra_meta, progress_opts) do
    case progress_opts && Keyword.get(progress_opts, :token) do
      token when is_binary(token) or is_integer(token) ->
        Map.put(extra_meta, "progressToken", token)

      _invalid_or_missing ->
        extra_meta
    end
  end

  defp encode_prepared_request(method, params, request_id, %RequestContext{} = context) do
    if RequestContext.modern?(context) do
      encode_modern_request(method, params, request_id)
    else
      encode_request(method, params, request_id)
    end
  end

  defp encode_modern_request(method, params, request_id) do
    request = %{
      "jsonrpc" => "2.0",
      "id" => request_id,
      "method" => method,
      "params" => params
    }

    logged_request = Map.take(request, ["jsonrpc", "id", "method"])
    Logging.message("outgoing", "request", request_id, logged_request)
    {:ok, JSON.encode!(request) <> "\n"}
  rescue
    error -> {:error, error}
  end

  defp encode_request("server/discover" = method, params, request_id) do
    encode_modern_request(method, params, request_id)
  end

  defp encode_request(method, params, request_id) do
    request = %{"method" => method, "params" => params}
    logged_request = %{"method" => method}
    Logging.message("outgoing", "request", request_id, logged_request)
    Message.encode_request(request, request_id)
  end

  defp encode_notification(method, params) do
    notification = %{"method" => method, "params" => params}
    Logging.message("outgoing", "notification", nil, notification)
    Message.encode_notification(notification)
  end

  defp send_cancellation(state, request_id, reason) do
    params = %{
      "requestId" => request_id,
      "reason" => reason
    }

    send_notification(state, "notifications/cancelled", params)
  end

  defp safe_send_cancellation(state, request_id, reason, deadline \\ nil) do
    result =
      if is_nil(deadline) do
        send_cancellation(state, request_id, reason)
      else
        with {:ok, data} <-
               encode_notification("notifications/cancelled", %{
                 "requestId" => request_id,
                 "reason" => reason
               }) do
          send_to_transport(state.transport, data,
            timeout: max(deadline - System.monotonic_time(:millisecond), 1),
            deadline: deadline
          )
        end
      end

    case result do
      :ok -> :ok
      {:error, _reason} -> {:error, :send_failure}
      _unexpected -> {:error, :send_failure}
    end
  rescue
    _error -> {:error, :exception}
  catch
    :exit, _reason -> {:error, :exit}
    :throw, _reason -> {:error, :throw}
  end

  defp best_effort_cancellation(state, request_id, reason) do
    _ = Task.start(fn -> run_cancellation_worker(state, request_id, reason) end)
    :ok
  rescue
    _error -> record_cancellation_failure(request_id, :worker_start_failed)
  catch
    _kind, _reason -> record_cancellation_failure(request_id, :worker_start_failed)
  end

  defp run_cancellation_worker(state, request_id, reason) do
    task =
      Task.async(fn ->
        result = safe_send_cancellation(state, request_id, reason)
        record_cancellation_result(request_id, result)
        result
      end)

    case Task.yield(task, @cancellation_worker_timeout) do
      {:ok, _result} ->
        :ok

      nil ->
        _ = Task.shutdown(task, :brutal_kill)
        record_cancellation_failure(request_id, :timeout)
    end
  rescue
    _error -> record_cancellation_failure(request_id, :worker_failed)
  catch
    _kind, _reason -> record_cancellation_failure(request_id, :worker_failed)
  end

  defp record_cancellation_result(_request_id, :ok), do: :ok

  defp record_cancellation_result(request_id, {:error, failure}) do
    record_cancellation_failure(request_id, failure)
  end

  defp record_cancellation_failure(request_id, failure) do
    Logging.client_event(
      "cancellation_notification_failed",
      %{id: request_id, failure: failure},
      level: :warning
    )

    :ok
  end

  defp send_to_transport(transport, data, opts) do
    case transport.layer.send_message(transport.name, data, opts) do
      {:error, :session_expired} -> {:error, Error.transport(:session_expired)}
      {:error, reason} -> {:error, Error.transport(:send_failure, %{original_reason: reason})}
      result -> result
    end
  end

  defp send_notification(state, method, params \\ %{}) do
    with {:ok, notification_data} <- encode_notification(method, params) do
      send_to_transport(state.transport, notification_data, timeout: state.timeout)
    end
  end

  defp send_roots_list_changed_notification(state) do
    Logging.client_event("sending_roots_list_changed", nil)
    send_notification(state, "notifications/roots/list_changed")
  end

  defp roots_list_changed_supported?(%{era: era, negotiated_version: version})
       when era in [:legacy, :modern] and is_binary(version) do
    case Registry.profile(version) do
      {:ok, %Profile{era: ^era, notification_methods: methods}} ->
        "notifications/roots/list_changed" in methods

      _unsupported_profile ->
        false
    end
  end

  defp roots_list_changed_supported?(_state), do: false

  defp retain_operation(state, request_id, operation) do
    request =
      state.pending_requests
      |> Map.fetch!(request_id)
      |> Request.retain_operation(operation)

    put_pending_request(state, request_id, request)
  end

  defp put_pending_request(state, request_id, request) do
    state = TrackedRetirement.capture(state, request)
    %{state | pending_requests: Map.put(state.pending_requests, request_id, request)}
  end

  defp find_request(state, request_id) do
    case State.get_request(state, request_id) do
      %Request{} = request ->
        {request_id, request}

      nil ->
        Enum.find_value(state.pending_requests, fn {active_id, request} ->
          if request.logical_id == request_id, do: {active_id, request}
        end)
    end
  end

  defp find_request_by_task_ref(state, task_ref) do
    Enum.find_value(state.pending_requests, fn {request_id, request} ->
      case request.resolver_task do
        %Task{ref: ^task_ref} -> {request_id, request}
        _other -> nil
      end
    end)
  end

  defp validate_owned_capability(state, "events/list") do
    if state.negotiation_status == :ready and state.era == :modern and
         state.negotiated_version == "2026-07-28" do
      State.validate_capability(state, "events/list")
    else
      {:error,
       Error.transport(:unsupported_operation, %{
         method: "events/list",
         reason: :requires_ready_modern_client
       })}
    end
  end

  defp validate_owned_capability(state, method), do: State.validate_capability(state, method)

  defp register_tool_call(state, handle, %Operation{} = operation) do
    operation =
      case handle do
        %{__struct__: family, retirement_deadline: deadline}
        when family in [ResourceRequest, EventRequest] and is_integer(deadline) ->
          %{
            operation
            | timeout:
                min(operation.timeout, max(deadline - System.monotonic_time(:millisecond), 1))
          }

        _ ->
          operation
      end

    operation =
      if is_integer(operation.deadline) do
        %{
          operation
          | timeout:
              min(
                operation.timeout,
                max(operation.deadline - System.monotonic_time(:millisecond), 0)
              )
        }
      else
        operation
      end

    logical_id = OwnedRequest.logical_id(handle)

    with true <- OwnedRequest.handle?(handle),
         :ok <- validate_owned_capability(state, operation.method),
         :ok <- TrackedRetirement.admission(state, handle),
         false <- Map.has_key?(state.pending_requests, logical_id),
         {:ok, state, progress_owner} <-
           register_tool_call_progress(state, operation.progress_opts, logical_id) do
      timer_ref =
        Process.send_after(self(), {:request_timeout, logical_id}, operation.timeout)

      handle =
        if match?(%ResourceRequest{}, handle) or match?(%EventRequest{}, handle) do
          %{
            handle
            | identity: %{
                logical_id: logical_id,
                request_id: logical_id,
                client_incarnation: state.client_incarnation,
                method: operation.method
              }
          }
        else
          handle
        end

      request =
        %{
          id: logical_id,
          method: operation.method,
          timer_ref: timer_ref,
          params: operation.params
        }
        |> Request.new()
        |> Request.retain_operation(operation)
        |> Map.merge(%{
          tool_call: handle,
          owner_monitor: OwnedRequest.monitor_owner(handle),
          dispatch_status: :registered,
          progress_owner: progress_owner
        })

      state = TrackedRetirement.enroll(state, handle)
      updated_state = put_pending_request(state, logical_id, request)
      {:ok, handle, updated_state}
    else
      {:error, %Error{} = error} -> {:error, error, state}
      false -> {:error, Error.transport(:request_owner_mismatch), state}
      true -> {:error, Error.transport(:request_conflict), state}
    end
  end

  defp register_tool_call_progress(state, progress_opts, logical_id) do
    token = progress_opts && Keyword.get(progress_opts, :token)
    callback = progress_opts && Keyword.get(progress_opts, :callback)

    if (is_binary(token) or is_integer(token)) and is_function(callback, 3) do
      case State.register_managed_progress_callback(state, token, callback, logical_id) do
        {:ok, updated_state} -> {:ok, updated_state, {token, logical_id}}
        {:error, %Error{} = error} -> {:error, error}
      end
    else
      {:ok, state, nil}
    end
  end

  defp start_tool_call_dispatch(state, request_id, request) do
    remaining = Request.remaining_time(request) || request.timeout

    if is_integer(remaining) and remaining <= 0 do
      expire_registered_tool_call(state, request_id, request)
    else
      operation =
        Operation.new(%{
          method: request.method,
          params: request.params,
          extra_meta: request.extra_meta,
          progress_opts: request.progress_opts,
          timeout: remaining
        })

      with :ok <- TrackedRetirement.pin(state, request),
           {:ok, request_data, request_context} <-
             prepare_request(operation, state, request.id),
           send_opts =
             [
               timeout: operation.timeout,
               request_context: request_context
             ]
             |> maybe_put_deadline(request.deadline),
           {:ok, task} <-
             start_operation_task(fn ->
               safe_send_to_transport(state.transport, request_data, send_opts)
             end) do
        request = %{request | dispatch_task: task, dispatch_status: :dispatching}
        put_pending_request(state, request_id, request)
      else
        {:error, %Error{} = error} ->
          fail_pending_request(request_id, request, error, state)

        {:error, _reason} ->
          fail_pending_request(request_id, request, dispatch_start_error(), state)
      end
    end
  end

  defp maybe_put_deadline(opts, deadline) when is_integer(deadline),
    do: Keyword.put(opts, :deadline, deadline)

  defp maybe_put_deadline(opts, _deadline), do: opts

  defp activate_tool_call(state, request_id, request) do
    cond do
      not OwnedRequest.owner_alive?(request.tool_call) or
          (is_pid(request.admission_owner) and not Process.alive?(request.admission_owner)) ->
        settle_owned_tool_call(state, request_id, request, "owner_down", false)

      not positive_remaining_time?(request) ->
        expire_registered_tool_call(state, request_id, request)

      true ->
        start_tool_call_dispatch(state, request_id, request)
    end
  end

  defp positive_remaining_time?(request) do
    case Request.remaining_time(request) do
      remaining when is_integer(remaining) -> remaining > 0
      nil -> true
    end
  end

  defp expire_registered_tool_call(state, request_id, request) do
    {_request, updated_state} = State.remove_request(state, request_id)
    updated_state = TrackedRetirement.mark(updated_state, request, :timed_out)
    stop_request_dispatch(request)
    stop_request_resolver(request)

    error =
      Error.transport(:request_timeout, %{
        message: "Request timed out after #{Request.elapsed_time(request)}ms"
      })

    Request.reply(request, {:error, error})
    updated_state
  end

  defp finish_tool_call_dispatch(state, request_id, request, :ok) do
    case State.get_request(state, request_id) do
      %Request{} ->
        request = %{request | dispatch_task: nil, dispatch_status: :accepted}

        Telemetry.execute(
          Telemetry.event_client_request(),
          %{system_time: System.system_time()},
          %{method: request.method, request_id: request.id}
        )

        put_pending_request(state, request_id, request)

      _settled_or_replaced ->
        state
    end
  end

  defp finish_tool_call_dispatch(
         state,
         request_id,
         %Request{tool_call: nil} = request,
         {:error, %Error{} = error}
       ) do
    fail_pending_request(request_id, request, error, state)
  end

  defp finish_tool_call_dispatch(
         state,
         request_id,
         request,
         {:error, %Error{reason: :session_expired} = error}
       ) do
    fail_pending_request(request_id, request, error, state)
  end

  defp finish_tool_call_dispatch(state, request_id, request, _error) do
    fail_pending_request(request_id, request, dispatch_send_error(), state)
  end

  defp dispatch_start_error do
    Error.transport(:send_failure, %{message: "Tool call dispatch could not start"})
  end

  defp dispatch_send_error do
    Error.transport(:send_failure, %{message: "Tool call dispatch failed"})
  end

  defp start_operation_task(fun) do
    {:ok, Task.Supervisor.async_nolink(@operation_supervisor, fun)}
  rescue
    _error -> {:error, :task_start_failed}
  catch
    _kind, _reason -> {:error, :task_start_failed}
  end

  defp find_request_by_owner_monitor(state, monitor, owner) do
    Enum.find_value(state.pending_requests, fn {request_id, request} ->
      case request do
        %Request{owner_monitor: ^monitor, tool_call: handle} when not is_nil(handle) ->
          if OwnedRequest.owned_by?(handle, owner), do: {request_id, request}

        %Request{owner_monitor: ^monitor, from: {^owner, _tag}, tool_call: nil} ->
          {request_id, request}

        _other ->
          nil
      end
    end)
  end

  defp find_request_by_dispatch_ref(state, task_ref) do
    Enum.find_value(state.pending_requests, fn {request_id, request} ->
      case request.dispatch_task do
        %Task{ref: ^task_ref} -> {request_id, request}
        _other -> nil
      end
    end)
  end

  defp matching_tool_call?(%Request{tool_call: stored}, handle) do
    OwnedRequest.equal?(stored, handle)
  end

  defp settle_abandoned_tool_call(state, request_id, request) do
    {_request, updated_state} = State.remove_request(state, request_id)
    stop_request_dispatch(request)
    best_effort_transport_cancel(updated_state, request)
    stop_request_resolver(request)
    updated_state
  end

  defp cancel_owned_tool_call(state, request_id, request, reason, timeout, from) do
    delivery = request_delivery(request)
    updated_state = settle_owned_tool_call(state, request_id, request, reason, true)
    report = cancellation_report(delivery)

    if delivery == :not_sent or not cancellation_supported?(state) do
      notification = if delivery == :not_sent, do: :not_needed, else: :unsupported
      {:reply, {:ok, %{report | notification_delivery: notification}}, updated_state}
    else
      start_cancellation_worker(updated_state, request.id, reason, timeout, from, report)
    end
  end

  defp cancel_owner_down_tool_call(state, request_id, request) do
    delivery = request_delivery(request)
    updated_state = settle_owned_tool_call(state, request_id, request, "owner_down", false)

    if delivery == :not_sent or not cancellation_supported?(state) do
      updated_state
    else
      case start_cancellation_worker(
             updated_state,
             request.id,
             "owner_down",
             @cancellation_worker_timeout,
             nil,
             cancellation_report(delivery)
           ) do
        {:noreply, worker_state} -> worker_state
        {:reply, _reply, worker_state} -> worker_state
      end
    end
  end

  defp maybe_notify_terminal_async(state, request, reason) do
    delivery = request_delivery(request)

    if delivery == :not_sent or not cancellation_supported?(state) do
      state
    else
      case start_cancellation_worker(
             state,
             request.id,
             reason,
             @cancellation_worker_timeout,
             nil,
             cancellation_report(delivery)
           ) do
        {:noreply, worker_state} -> worker_state
        {:reply, _reply, worker_state} -> worker_state
      end
    end
  end

  defp settle_owned_tool_call(state, request_id, request, reason, notify_owner?) do
    {_request, updated_state} = State.remove_request(state, request_id)
    updated_state = TrackedRetirement.mark(updated_state, request, :cancelled)
    stop_request_dispatch(request)
    best_effort_transport_cancel(updated_state, request)
    stop_request_resolver(request)

    if notify_owner? do
      error =
        Error.transport(:request_cancelled, %{
          message: "Request cancelled by client",
          reason: reason
        })

      Request.reply(request, {:error, error})
    end

    updated_state
  end

  defp best_effort_transport_cancel(
         %{transport: %{layer: StreamableHTTP, name: transport_name}} = state,
         %Request{id: request_id, logical_id: logical_id, dispatch_status: status}
       )
       when not is_nil(request_id) and status != :registered do
    if Map.has_key?(state.resource_retirements, logical_id) do
      :ok
    else
      deadline = System.monotonic_time(:millisecond) + @cancellation_worker_timeout

      _ =
        Task.Supervisor.start_child(@operation_supervisor, fn ->
          try do
            StreamableHTTP.cancel_request(transport_name, request_id,
              timeout: @cancellation_worker_timeout,
              deadline: deadline
            )
          rescue
            _error -> :ok
          catch
            :exit, _reason -> :ok
          end
        end)

      :ok
    end
  rescue
    _error -> :ok
  catch
    :exit, _reason -> :ok
  end

  defp best_effort_transport_cancel(_state, _request), do: :ok

  defp request_delivery(%Request{dispatch_status: :registered}), do: :not_sent
  defp request_delivery(%Request{dispatch_status: :accepted}), do: :accepted
  defp request_delivery(%Request{}), do: :unknown

  defp cancellation_report(request_delivery) do
    %{
      local: :cancelled,
      request_delivery: request_delivery,
      notification_delivery: :pending,
      remote: :unknown
    }
  end

  defp start_cancellation_worker(state, request_id, reason, timeout, from, report)
       when is_integer(timeout) and timeout > 0 do
    case start_operation_task(fn -> safe_send_cancellation(state, request_id, reason) end) do
      {:ok, task} ->
        timer_ref = Process.send_after(self(), {:cancellation_worker_timeout, task.ref}, timeout)

        worker = %{
          task: task,
          timer_ref: timer_ref,
          from: from,
          report: report,
          request_id: request_id
        }

        {:noreply,
         %{state | cancellation_workers: Map.put(state.cancellation_workers, task.ref, worker)}}

      {:error, _reason} ->
        report = %{report | notification_delivery: :failed}
        if from, do: {:reply, {:ok, report}, state}, else: {:noreply, state}
    end
  end

  defp start_cancellation_worker(state, _request_id, _reason, _timeout, from, report) do
    report = %{report | notification_delivery: :failed}
    if from, do: {:reply, {:ok, report}, state}, else: {:noreply, state}
  end

  defp finish_cancellation_worker(state, task_ref, %{kind: :verified} = worker, result) do
    Process.cancel_timer(worker.timer_ref)
    Process.demonitor(task_ref, [:flush])

    report =
      if is_map(result), do: result, else: %{worker.report | notification_delivery: :timeout}

    if worker.from, do: GenServer.reply(worker.from, {:ok, report})
    %{state | cancellation_workers: Map.delete(state.cancellation_workers, task_ref)}
  end

  defp finish_cancellation_worker(state, task_ref, worker, result) do
    Process.cancel_timer(worker.timer_ref)
    Process.demonitor(task_ref, [:flush])

    notification_delivery =
      case result do
        :ok -> :accepted
        {:error, :timeout} -> :timeout
        _error -> :failed
      end

    report = %{worker.report | notification_delivery: notification_delivery}
    if worker.from, do: GenServer.reply(worker.from, {:ok, report})

    if notification_delivery in [:failed, :timeout] do
      record_cancellation_failure(worker.request_id, notification_delivery)
    end

    %{state | cancellation_workers: Map.delete(state.cancellation_workers, task_ref)}
  end

  defp cancellation_supported?(state) do
    case Registry.profile(state.protocol_version) do
      {:ok, %Profile{notification_methods: methods}} -> "notifications/cancelled" in methods
      _unknown_profile -> false
    end
  end

  defp stop_request_dispatch(%Request{dispatch_task: %Task{} = task}) do
    stop_supervised_task(task)
  end

  defp stop_request_dispatch(%Request{}), do: :ok

  defp seal_connection(%{close_report: report} = state, _deadline) when is_map(report),
    do: {report, state}

  defp seal_connection(state, deadline) do
    requests = Map.values(state.pending_requests)

    tasks = [
      state.tool_validator_task | Enum.map(state.cancellation_workers, fn {_, w} -> w.task end)
    ]

    tasks = tasks ++ Enum.flat_map(requests, &[&1.dispatch_task, &1.resolver_task])
    pids = for %Task{pid: pid} <- tasks, do: pid

    pids =
      pids ++
        Enum.map(requests, & &1.resolver_supervisor) ++
        Subscription.take_owned_pids() ++ TrackedRetirement.all_workers(state)

    report = Backplane.McpProtocol.Client.Connection.release_workers(pids, deadline)

    state =
      Enum.reduce(requests, state, fn request, acc ->
        {_request, next} = State.remove_request(acc, request.id)

        unless negotiation_request?(request) do
          Request.reply(
            request,
            {:error, Error.transport(:request_cancelled, %{reason: "connection closed"})}
          )
        end

        next
      end)

    Enum.each(state.cancellation_workers, fn {_ref, worker} ->
      Process.cancel_timer(worker.timer_ref)
    end)

    Enum.each(
      state.ready_waiters,
      &GenServer.reply(&1, {:error, Error.transport(:connection_closed)})
    )

    state = TrackedRetirement.clear(state)

    {report,
     %{
       state
       | closing?: true,
         close_report: report,
         cancellation_workers: %{},
         ready_waiters: [],
         tool_validator_task: nil
     }}
  end

  defp stop_supervised_task(%Task{pid: pid, ref: ref}) do
    Process.demonitor(ref, [:flush])
    if Process.alive?(pid), do: Process.exit(pid, :kill)
    :ok
  rescue
    _error -> :ok
  catch
    :exit, _reason -> :ok
  end

  defp handle_unmatched_down(task_ref, pid, state) do
    cond do
      match?(%Task{ref: ^task_ref}, state.tool_validator_task) ->
        Logging.client_event("schema_validation_disabled", %{
          client: state.client_info["name"],
          reason: :task_down
        })

        {:noreply, clear_tool_validator_task(state)}

      worker = state.cancellation_workers[task_ref] ->
        {:noreply, finish_cancellation_worker(state, task_ref, worker, {:error, :worker_failed})}

      dispatch = find_request_by_dispatch_ref(state, task_ref) ->
        {request_id, request} = dispatch
        {:noreply, fail_pending_request(request_id, request, dispatch_send_error(), state)}

      resolver = find_request_by_task_ref(state, task_ref) ->
        {request_id, request} = resolver
        error = input_resolution_error()
        updated_state = fail_pending_request(request_id, request, error, state)
        best_effort_cancellation(updated_state, request.id, "input resolution failed")
        {:noreply, updated_state}

      true ->
        _ = pid
        {:noreply, state}
    end
  end

  defp handle_tool_validator_result(state, task_ref, {:ok, validators})
       when is_list(validators) do
    Process.demonitor(task_ref, [:flush])
    Cache.replace_tool_validators(state.client_info["name"], validators)
    clear_tool_validator_task(state)
  end

  defp handle_tool_validator_result(state, task_ref, {:error, reason}) do
    Process.demonitor(task_ref, [:flush])

    Logging.client_event("schema_validation_disabled", %{
      client: state.client_info["name"],
      reason: reason
    })

    clear_tool_validator_task(state)
  end

  defp handle_tool_validator_result(state, task_ref, _invalid) do
    handle_tool_validator_result(state, task_ref, {:error, :invalid_result})
  end

  defp mrtr_request?(%Request{} = request) do
    not is_nil(request.continuation) or match?(%Task{}, request.resolver_task) or
      request.logical_id != request.id
  end

  defp cancel_pending_request(state, request_id, request, reason) do
    if mrtr_request?(request) do
      updated_state = locally_cancel_request(state, request_id, request, reason)
      best_effort_cancellation(updated_state, request_id, reason)
      {:reply, :ok, updated_state}
    else
      case send_cancellation(state, request_id, reason) do
        :ok ->
          updated_state = locally_cancel_request(state, request_id, request, reason)
          {:reply, :ok, updated_state}

        send_error ->
          {:reply, send_error, state}
      end
    end
  end

  defp locally_cancel_request(state, request_id, request, reason) do
    {_request, updated_state} = State.remove_request(state, request_id)
    updated_state = TrackedRetirement.mark(updated_state, request, :cancelled)
    stop_request_dispatch(request)
    best_effort_transport_cancel(updated_state, request)
    stop_request_resolver(request)

    error =
      Error.transport(:request_cancelled, %{
        message: "Request cancelled by client",
        reason: reason
      })

    Request.reply(request, {:error, error})
    updated_state
  end

  defp clear_request_resolver(request) do
    %{request | resolver_supervisor: nil, resolver_task: nil}
  end

  defp stop_request_resolver(%Request{} = request) do
    if Request.async?(request) do
      stop_owned_resolver(request)
    else
      stop_legacy_resolver(request)
    end
  end

  defp stop_owned_resolver(%Request{} = request) do
    if match?(%Task{}, request.resolver_task) do
      Process.demonitor(request.resolver_task.ref, [:flush])

      if Process.alive?(request.resolver_task.pid),
        do: Process.exit(request.resolver_task.pid, :kill)
    end

    case request.resolver_supervisor do
      supervisor when is_pid(supervisor) ->
        Process.unlink(supervisor)
        if Process.alive?(supervisor), do: Process.exit(supervisor, :kill)

      _inactive ->
        :ok
    end

    :ok
  rescue
    _exception -> :ok
  catch
    :exit, _reason -> :ok
  end

  defp stop_legacy_resolver(%Request{} = request) do
    case {request.resolver_supervisor, request.resolver_task} do
      {supervisor, %Task{pid: task_pid}} when is_pid(supervisor) ->
        if Process.alive?(supervisor) and Process.alive?(task_pid) do
          _ = Task.Supervisor.terminate_child(supervisor, task_pid)
        end

      _inactive ->
        :ok
    end

    case request.resolver_supervisor do
      supervisor when is_pid(supervisor) ->
        stop_resolver_supervisor(supervisor)

      _inactive ->
        :ok
    end

    :ok
  rescue
    _exception -> :ok
  catch
    :exit, _reason -> :ok
  end

  defp stop_resolver_supervisor(supervisor) when is_pid(supervisor) do
    if Process.alive?(supervisor), do: Supervisor.stop(supervisor, :normal, 1_000)
    :ok
  rescue
    _exception -> :ok
  catch
    :exit, _reason -> :ok
  end

  defp incoming_response_identity(message) do
    result_type =
      case message["result"] do
        %{"resultType" => result_type} when is_binary(result_type) -> result_type
        _other -> nil
      end

    %{
      "jsonrpc" => message["jsonrpc"],
      "id" => message["id"],
      "resultType" => result_type
    }
  end

  defp incoming_error_identity(message) do
    error = if is_map(message["error"]), do: message["error"], else: %{}

    %{
      "jsonrpc" => message["jsonrpc"],
      "id" => message["id"],
      "error" => %{"code" => error["code"], "message" => error["message"]}
    }
  end

  defp incoming_request_identity(message) do
    Map.take(message, ["jsonrpc", "id", "method"])
  end

  defp incoming_notification_identity(message) do
    Map.take(message, ["jsonrpc", "method"])
  end

  defp modern_state?(%{era: :modern}), do: true
  defp modern_state?(%{negotiated_version: "2026-07-28"}), do: true
  defp modern_state?(_state), do: false

  defp valid_subscription_timeout?(timeout), do: is_integer(timeout) and timeout > 0

  defp remaining_timeout(deadline) do
    max(deadline - System.monotonic_time(:millisecond), 1)
  end

  defp resolve_transport_pid(name) do
    case GenServer.whereis(name) do
      pid when is_pid(pid) -> pid
      _missing -> nil
    end
  rescue
    _exception -> nil
  catch
    :exit, _reason -> nil
  end

  defp validate_protocol_preference(:auto, layer) do
    supported_versions = layer.supported_protocol_versions()

    if supported_versions == :all or
         Enum.any?(supported_versions, fn version ->
           match?({:ok, %Profile{era: :modern}}, Registry.profile(version))
         end) do
      :ok
    else
      {:error,
       Error.transport(:incompatible_transport, %{
         version: :auto,
         transport: layer,
         supported_versions: supported_versions
       })}
    end
  end

  defp validate_protocol_preference(version, layer) do
    with :ok <- Protocol.validate_version(version) do
      Protocol.validate_transport(version, layer)
    end
  end
end
