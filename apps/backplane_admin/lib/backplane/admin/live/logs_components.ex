defmodule Backplane.Admin.LogsComponents do
  @moduledoc false

  use Backplane.Admin, :html

  alias Backplane.Admin.Components.{GridQuery, Pagination}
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
    with {:ok, since} <- url_bound(params["since"], &default_since/0),
         {:ok, until} <- url_bound(params["until"], &default_until/0) do
      time_range(since, until)
    end
  end

  defp url_bound(nil, default), do: {:ok, default.()}
  defp url_bound("open", _default), do: {:ok, nil}

  defp url_bound(value, _default) when is_binary(value) and byte_size(value) <= 64 do
    case parse_datetime(value) do
      %DateTime{} = datetime -> {:ok, datetime}
      nil -> :error
    end
  end

  defp url_bound(_, _), do: :error

  def invalid_log_range(socket) do
    Phoenix.LiveView.put_flash(
      socket,
      :error,
      dgettext(
        "errors",
        "Enter a valid time range with at least one endpoint and a start no later than the end."
      )
    )
  end

  def grid_timestamp(%DateTime{} = datetime) do
    datetime |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()
  end

  def grid_timestamp(nil), do: nil

  def log_grid_filter_values(filters, fields) do
    filters
    |> filter_query_params()
    |> Map.take(fields)
    |> then(fn values ->
      if filters[:since] || filters[:until],
        do:
          Map.put(values, "time_range", [
            grid_timestamp(filters[:since]),
            grid_timestamp(filters[:until])
          ]),
        else: values
    end)
  end

  def patch_grid_filters(socket, params, fields, enum_fields \\ []) do
    with {:ok, range} <- grid_range(Map.fetch(params, "time_range"), socket.assigns.filters) do
      filters =
        params
        |> GridQuery.filters(fields -- enum_fields, enum_fields)
        |> Map.merge(filter_query_params(range))

      size = socket.assigns.page_size
      query = if size == @page_size, do: filters, else: Map.put(filters, "page_size", size)
      patch_log_query(socket, query)
    else
      :error -> invalid_log_range(socket)
    end
  end

  defp grid_range(:error, _current), do: {:ok, %{}}

  defp grid_range({:ok, [since, until]}, current) do
    with {:ok, since} <- grid_bound(since, current[:since]),
         {:ok, until} <- grid_bound(until, current[:until]) do
      time_range(since, until)
    end
  end

  defp grid_range(_, _), do: :error

  defp time_range(nil, nil), do: :error

  defp time_range(since, until) do
    if since && until && DateTime.after?(since, until),
      do: :error,
      else: {:ok, %{since: since, until: until}}
  end

  # The browser supports milliseconds. Preserve an unchanged URL bound's original precision.
  @grid_timestamp ~r/^\d{4}-\d{2}-\d{2}T(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d{1,3})?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)$/
  defp grid_bound(nil, _previous), do: {:ok, nil}

  defp grid_bound(value, previous) when is_binary(value) and byte_size(value) <= 29 do
    with true <- Regex.match?(@grid_timestamp, value),
         {:ok, datetime, _offset} <- DateTime.from_iso8601(value) do
      {:ok, if(value == grid_timestamp(previous), do: previous, else: datetime)}
    else
      _ -> :error
    end
  end

  defp grid_bound(_, _), do: :error

  defp patch_log_query(socket, params, path \\ nil) do
    query = Plug.Conn.Query.encode(params)
    path = path || socket.assigns.current_path
    Phoenix.LiveView.push_patch(socket, to: if(query == "", do: path, else: path <> "?" <> query))
  end

  def parse_llm_filters(params) do
    with {:ok, time} <- parse_time_range(params) do
      %{
        model: blank_to_nil(params["model"]),
        outcome: enum_param(params["outcome"]),
        trace_id: blank_to_nil(params["trace_id"]),
        request_id: blank_to_nil(params["request_id"]),
        provider_id: blank_to_nil(params["provider_id"])
      }
      |> drop_nil_values()
      |> Map.merge(time)
    end
  end

  def parse_mcp_filters(params) do
    with {:ok, time} <- parse_time_range(params) do
      %{
        rpc_method: blank_to_nil(params["rpc_method"]),
        operation: blank_to_nil(params["operation"]),
        outcome: enum_param(params["outcome"]),
        trace_id: blank_to_nil(params["trace_id"]),
        request_id: blank_to_nil(params["request_id"]),
        auth_kind: enum_param(params["auth_kind"]),
        tool_name: blank_to_nil(params["tool_name"]),
        upstream_name: blank_to_nil(params["upstream_name"])
      }
      |> drop_nil_values()
      |> Map.merge(time)
    end
  end

  def parse_audit_filters(params) do
    with {:ok, time} <- parse_time_range(params) do
      %{
        tool_name: blank_to_nil(params["tool_name"]),
        skill_name: blank_to_nil(params["skill_name"]),
        status: blank_to_nil(params["status"]),
        client_id: blank_to_nil(params["client_id"])
      }
      |> drop_nil_values()
      |> Map.merge(time)
    end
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
    |> Enum.reject(fn {key, value} ->
      (is_nil(value) and key not in [:since, :until]) or value == ""
    end)
    |> Map.new(fn
      {key, nil} when key in [:since, :until] -> {to_string(key), "open"}
      {:since, %DateTime{} = dt} -> {"since", DateTime.to_iso8601(dt)}
      {:until, %DateTime{} = dt} -> {"until", DateTime.to_iso8601(dt)}
      {key, values} when is_list(values) -> {to_string(key), values}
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
  defp blank_to_nil(_value), do: nil

  defp enum_param(value) when is_binary(value), do: blank_to_nil(value)
  defp enum_param(value), do: GridQuery.enum_values(value)

  defp drop_nil_values(map) do
    map
    |> Enum.reject(fn {_key, value} -> value in [nil, "", []] end)
    |> Map.new()
  end
end
