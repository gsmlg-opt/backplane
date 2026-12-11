defmodule Backplane.Admin.AuthAuditLive do
  use Backplane.Admin, :live_view

  alias Backplane.Admin.Components.GridQuery
  alias Backplane.Auth

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       current_path: "/auth/audit",
       events: [],
       filters: empty_filters()
     )}
  end

  @impl true
  def handle_params(params, uri, socket) do
    filters = audit_filters(params)

    {:noreply,
     socket
     |> assign(current_path: URI.parse(uri).path, filters: filters)
     |> assign(events: Auth.Audit.list_events(filters))}
  end

  @impl true
  def handle_event("refresh_grid", _params, socket),
    do: {:noreply, assign(socket, events: Auth.Audit.list_events(socket.assigns.filters))}

  def handle_event("filter", params, socket) do
    filters = params |> audit_filters() |> Map.reject(fn {_key, value} -> value == "" end)
    {:noreply, push_patch(socket, to: ~p"/auth/audit?#{filters}")}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="space-y-4">
      <div>
        <h1 class="text-2xl font-bold">{dgettext("user", "Auth Audit")}</h1>
        <p class="mt-1 text-sm text-on-surface-variant">
          {dgettext("user", "Persisted security events from the Backplane Auth provider.")}
        </p>
      </div>

      <.dm_card variant="bordered">
        <:title>{dgettext("user", "Audit Events")}</:title>

        <div :if={@events == []} class="py-8 text-center text-on-surface-variant">
          {dgettext("user", "No Auth audit events recorded.")}
        </div>

        <.admin_data_grid id="auth-audit-table" data={@events} hover zebra keyword_field="search" filter_event="filter" filter_values={@filters}>
          <:col :let={event} label={dgettext("user", "Event")} filter_field="event_type">
            <div class="font-medium">{event.event_type}</div>
            <code class="text-xs text-on-surface-variant">{event.id}</code>
          </:col>
          <:col :let={event} label={dgettext("user", "Severity")} filter_field="severity"
            filter_options={for severity <- ~w(info warning error), do: %{value: severity, label: severity}}>
            <.dm_badge variant={severity_variant(event.severity)}>{event.severity}</.dm_badge>
          </:col>
          <:col :let={event} label={dgettext("user", "Actor")}>
            <span class="text-sm">{actor_label(event)}</span>
          </:col>
          <:col :let={event} label={dgettext("user", "Target")} filter_field="target_type">
            <span class="text-sm">{target_label(event)}</span>
          </:col>
          <:col :let={event} label={dgettext("user", "Metadata")}>
            <span class="text-sm text-on-surface-variant">{metadata_summary(event.metadata)}</span>
          </:col>
          <:col :let={event} label={dgettext("user", "Recorded")}>
            <span class="text-sm text-on-surface-variant">{format_datetime(event.inserted_at)}</span>
          </:col>
        </.admin_data_grid>
      </.dm_card>
    </div>
    """
  end

  defp actor_label(%{actor_type: nil}), do: dgettext("user", "system")
  defp actor_label(%{actor_type: type, actor_id: nil}), do: type
  defp actor_label(%{actor_type: type, actor_id: id}), do: "#{type}:#{id}"

  defp target_label(%{target_type: nil}), do: dgettext("common", "none")
  defp target_label(%{target_type: type, target_id: nil}), do: type
  defp target_label(%{target_type: type, target_id: id}), do: "#{type}:#{id}"

  defp metadata_summary(metadata) when metadata == %{}, do: dgettext("common", "none")

  defp metadata_summary(metadata) when is_map(metadata) do
    metadata
    |> Enum.sort_by(fn {key, _value} -> to_string(key) end)
    |> Enum.map(fn {key, value} -> "#{key}=#{inspect(value)}" end)
    |> Enum.join(", ")
  end

  defp metadata_summary(_metadata), do: dgettext("common", "none")

  defp severity_variant("error"), do: "error"
  defp severity_variant("warning"), do: "warning"
  defp severity_variant("info"), do: "info"
  defp severity_variant(_severity), do: "neutral"

  defp format_datetime(%DateTime{} = datetime),
    do: Calendar.strftime(datetime, "%Y-%m-%d %H:%M:%S UTC")

  defp audit_filters(params) do
    params
    |> GridQuery.filters(~w(event_type target_type search), ~w(severity))
    |> Map.new(fn {key, value} ->
      {key, if(is_binary(value), do: String.trim(value), else: value)}
    end)
    |> then(&Map.merge(empty_filters(), &1))
  end

  defp empty_filters do
    %{
      "event_type" => "",
      "severity" => "",
      "target_type" => "",
      "search" => ""
    }
  end
end
