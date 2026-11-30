defmodule Backplane.Admin.LogsComponents do
  @moduledoc false

  use Backplane.Admin, :html

  alias Backplane.Admin.Components.Pagination
  alias Backplane.Memory.Privacy.Filter
  alias Backplane.Observability.Redaction
  alias Phoenix.LiveView.JS

  @default_range_hours 24
  @page_size 50
  @metadata_limit 512
  @error_limit 1024

  attr(:title, :string, required: true)
  attr(:message, :string, required: true)

  def error_state(assigns) do
    ~H"""
    <.dm_alert variant="error" title={@title}>
      {@message}
    </.dm_alert>
    """
  end

  attr(:message, :string, default: nil)

  def loading_state(assigns) do
    ~H"""
    <p class="text-sm text-on-surface-variant">{@message || dgettext("admin", "Loading records…")}</p>
    """
  end

  attr(:id, :string, required: true)
  attr(:client, :string, required: true)
  attr(:source_ip, :string, required: true)

  def client_cell(assigns) do
    assigns =
      assign(assigns, :source_ip, if(assigns.source_ip == "", do: nil, else: assigns.source_ip))

    ~H"""
    <.dm_popover :if={@client} id={@id} placement="bottom-start" class="max-w-[calc(100vw-2rem)]">
      <:trigger :let={trigger_attrs}>
        <button {trigger_attrs} type="button" class="cursor-pointer break-all text-left text-primary underline">
          {@client}
        </button>
      </:trigger>
      <dl class="space-y-2 text-sm">
        <div>
          <dt class="text-on-surface-variant">{dgettext("admin", "Client")}</dt>
          <dd class="break-all">{@client}</dd>
        </div>
        <div>
          <dt class="text-on-surface-variant">{dgettext("admin", "Source IP")}</dt>
          <dd class="break-all font-mono">{@source_ip || dgettext("admin", "Unavailable")}</dd>
        </div>
      </dl>
    </.dm_popover>
    <span :if={!@client} class="font-mono">{@source_ip || "-"}</span>
    """
  end

  attr(:label, :string, required: true)
  attr(:value, :string, default: nil)

  def copy_field(assigns) do
    ~H"""
    <div class="flex items-center gap-2">
      <code class="truncate text-xs">{@value || "-"}</code>
      <.dm_btn
        :if={@value}
        type="button"
        size="sm"
        phx-click={JS.push("copy_text", value: %{text: @value})}
      >
        {dgettext("common", "Copy")}
      </.dm_btn>
    </div>
    """
  end

  def metadata_summary(metadata) when metadata in [nil, %{}], do: dgettext("admin", "none")

  def metadata_summary(metadata) when is_map(metadata) do
    metadata
    |> Redaction.sanitize_attributes()
    |> Formata.JSON.encode!()
    |> then(fn json ->
      {:ok, bounded} = Filter.apply_bounded(json, @metadata_limit)
      bounded
    end)
  rescue
    _ -> dgettext("admin", "[unavailable]")
  end

  def metadata_summary(_), do: dgettext("admin", "none")

  def bounded_error(nil), do: nil

  def bounded_error(text) when is_binary(text) do
    {:ok, bounded} = Filter.apply_bounded(text, @error_limit)
    bounded
  end

  def bounded_error(text), do: to_string(text)

  def payload_status(record) do
    cond do
      record_has_bytes?(record) -> dgettext("admin", "bytes only")
      true -> dgettext("admin", "none")
    end
  end

  def page_size, do: @page_size

  def log_page(params, total) do
    size = Pagination.page_size(params["page_size"], @page_size)
    page = Pagination.page(params["page"], total, size)
    {page, size, (page - 1) * size}
  end

  def patch_log_page(socket, params), do: patch_log_page(socket, params, socket.assigns.filters)

  def patch_log_page(socket, params, filters, path \\ nil) do
    %{page: page, page_size: size, total: total} = socket.assigns
    requested_size = Pagination.page_size(params["page_size"], size)

    requested_page =
      if requested_size == size,
        do: Pagination.page(params["current"], total, size, page),
        else: 1

    if {requested_page, requested_size} == {page, size} do
      socket
    else
      query =
        filters
        |> Map.delete(:category)
        |> filter_query_params(%{page: requested_page, page_size: requested_size})

      patch_log_query(socket, query, path)
    end
  end

  def default_since do
    DateTime.utc_now()
    |> DateTime.add(-@default_range_hours * 3600, :second)
  end

  def default_until do
    DateTime.utc_now() |> DateTime.add(60, :second)
  end

  def parse_time_range(params) when is_map(params) do
    %{
      since: parse_datetime(params["since"]) || default_since(),
      until: parse_datetime(params["until"]) || default_until()
    }
  end

  def grid_timestamp(%DateTime{} = datetime) do
    datetime |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()
  end

  def grid_timestamp(nil), do: nil

  def log_grid_filter_values(filters, fields) do
    filters
    |> filter_query_params()
    |> Map.take(fields)
    |> Map.put("time_range", [grid_timestamp(filters[:since]), grid_timestamp(filters[:until])])
  end

  def patch_grid_filters(socket, params, fields) do
    filters =
      params
      |> Map.take(fields)
      |> Map.filter(fn {_name, value} -> is_binary(value) and value != "" end)
      |> Map.merge(grid_range(params["time_range"], socket.assigns.filters))

    size = socket.assigns.page_size
    query = if size == @page_size, do: filters, else: Map.put(filters, "page_size", size)
    patch_log_query(socket, query)
  end

  defp grid_range([since, until], current) do
    filter_query_params(%{
      since: grid_bound(since, current[:since]),
      until: grid_bound(until, current[:until])
    })
  end

  defp grid_range(_, _), do: %{}

  # The browser's timestamp validator supports milliseconds. Keep the original
  # bound when the operator adjusts another condition without changing this one.
  defp grid_bound(value, previous) when is_binary(value) and byte_size(value) <= 64 do
    if value == grid_timestamp(previous), do: previous, else: parse_datetime(value)
  end

  defp grid_bound(_, _), do: nil

  defp patch_log_query(socket, params, path \\ nil) do
    query = URI.encode_query(params)
    path = path || socket.assigns.current_path
    Phoenix.LiveView.push_patch(socket, to: if(query == "", do: path, else: path <> "?" <> query))
  end

  def parse_llm_filters(params) do
    time = parse_time_range(params)

    %{
      since: time.since,
      until: time.until,
      model: blank_to_nil(params["model"]),
      outcome: blank_to_nil(params["outcome"]),
      trace_id: blank_to_nil(params["trace_id"]),
      request_id: blank_to_nil(params["request_id"]),
      provider_id: blank_to_nil(params["provider_id"])
    }
    |> drop_nil_values()
  end

  def parse_mcp_filters(params) do
    time = parse_time_range(params)

    %{
      since: time.since,
      until: time.until,
      rpc_method: blank_to_nil(params["rpc_method"]),
      operation: blank_to_nil(params["operation"]),
      outcome: blank_to_nil(params["outcome"]),
      trace_id: blank_to_nil(params["trace_id"]),
      request_id: blank_to_nil(params["request_id"]),
      auth_kind: blank_to_nil(params["auth_kind"]),
      tool_name: blank_to_nil(params["tool_name"]),
      upstream_name: blank_to_nil(params["upstream_name"])
    }
    |> drop_nil_values()
  end

  def parse_audit_filters(params) do
    time = parse_time_range(params)

    %{
      since: time.since,
      until: time.until,
      tool_name: blank_to_nil(params["tool_name"]),
      skill_name: blank_to_nil(params["skill_name"]),
      status: blank_to_nil(params["status"]),
      client_id: blank_to_nil(params["client_id"])
    }
    |> drop_nil_values()
  end

  def parse_cursor(nil), do: nil
  def parse_cursor(""), do: nil

  def parse_cursor(cursor) when is_binary(cursor) do
    case String.split(cursor, "|", parts: 2) do
      [iso, id] ->
        case DateTime.from_iso8601(iso) do
          {:ok, dt, _} -> {dt, id}
          _ -> nil
        end

      _ ->
        nil
    end
  end

  def encode_cursor(%{inserted_at: inserted_at, id: id}) do
    "#{DateTime.to_iso8601(inserted_at)}|#{id}"
  end

  def filter_query_params(filters, extra \\ %{}) do
    filters
    |> Map.merge(extra)
    |> Enum.reject(fn {_key, value} -> is_nil(value) or value == "" end)
    |> Map.new(fn
      {:since, %DateTime{} = dt} -> {"since", DateTime.to_iso8601(dt)}
      {:until, %DateTime{} = dt} -> {"until", DateTime.to_iso8601(dt)}
      {key, value} -> {to_string(key), to_string(value)}
    end)
  end

  def outcome_badge_variant("success"), do: "success"
  def outcome_badge_variant("ok"), do: "success"
  def outcome_badge_variant("error"), do: "error"
  def outcome_badge_variant("failure"), do: "error"
  def outcome_badge_variant(_), do: "neutral"

  defp record_has_bytes?(%{request_bytes: rb, response_bytes: rsp})
       when is_integer(rb) or is_integer(rsp) do
    (is_integer(rb) and rb > 0) or (is_integer(rsp) and rsp > 0)
  end

  defp record_has_bytes?(_), do: false

  defp parse_datetime(nil), do: nil
  defp parse_datetime(""), do: nil

  defp parse_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _} ->
        dt

      {:error, :missing_offset} ->
        parse_picker_datetime(value)

      {:error, :invalid_format} when byte_size(value) == 16 ->
        parse_picker_datetime(value <> ":00")

      _ ->
        nil
    end
  end

  defp parse_picker_datetime(value) do
    with {:ok, naive} <- NaiveDateTime.from_iso8601(value),
         {:ok, datetime} <- DateTime.from_naive(naive, "Etc/UTC") do
      datetime
    else
      _ -> nil
    end
  end

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value) when is_binary(value), do: String.trim(value)
  defp blank_to_nil(value), do: value

  defp drop_nil_values(map) do
    map
    |> Enum.reject(fn {_key, value} -> is_nil(value) or value == "" end)
    |> Map.new()
  end
end
