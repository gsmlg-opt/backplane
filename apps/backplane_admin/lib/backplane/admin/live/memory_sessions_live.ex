defmodule Backplane.Admin.MemorySessionsLive do
  use Backplane.Admin, :live_view

  import Backplane.Admin.Components.Pagination, only: [pagination: 1]
  import Backplane.Admin.MemoryComponents, only: [memory_blank_state: 1, memory_page_header: 1]

  alias Backplane.Admin.Components.{GridQuery, Pagination}
  alias Backplane.Memory.{AdminQueries, Distillations}

  @retryable ~w(failed blocked completed)

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       current_path: "/memory/sessions",
       sessions: [],
       filters: %{},
       page: 1,
       page_size: 20,
       total: 0,
       error_session: nil
     )}
  end

  @impl true
  def handle_params(_params, _uri, socket) do
    if connected?(socket),
      do: {:noreply, load_sessions(socket)},
      else: {:noreply, socket}
  end

  @impl true
  def handle_event("refresh_grid", _params, socket), do: {:noreply, load_sessions(socket)}

  def handle_event("search", params, socket) do
    filters =
      GridQuery.filters(
        params,
        ~w(q host_id agent_id session_id integration),
        ~w(status distillation)
      )

    {:noreply, socket |> assign(filters: filters, page: 1, error_session: nil) |> load_sessions()}
  end

  def handle_event("page", params, socket) do
    %{page: page, page_size: size, total: total} = socket.assigns
    requested = Pagination.page_size(params["page_size"], size)

    page =
      if requested == size, do: Pagination.page(params["current"], total, size, page), else: 1

    {:noreply,
     socket |> assign(page: page, page_size: requested, error_session: nil) |> load_sessions()}
  end

  def handle_event("show-error", %{"subject_id" => subject_id}, socket) do
    session =
      Enum.find(socket.assigns.sessions, &(&1.session.subject_id == subject_id && has_error?(&1)))

    {:noreply, assign(socket, error_session: session)}
  end

  def handle_event("cancel", _params, socket), do: {:noreply, assign(socket, error_session: nil)}

  def handle_event("retry-distillation", %{"subject_id" => subject_id}, socket) do
    socket =
      case Distillations.start_session(subject_id) do
        {:ok, _row} ->
          put_flash(socket, :info, dgettext("admin", "Distillation scheduled"))

        {:error, :not_found} ->
          put_flash(socket, :error, dgettext("errors", "Session cannot be retried"))
      end

    {:noreply, load_sessions(socket)}
  end

  defp retryable?(%{distillation: %{status: status}, session: %{status: session_status}}),
    do: status in @retryable and session_status in ["completed", "abandoned"]

  defp retryable?(%{distillation: nil, session: %{status: status}}),
    do: status in ["completed", "abandoned"]

  defp retryable?(_), do: false

  defp distill_label(%{distillation: nil}), do: dgettext("admin", "Distill session")
  defp distill_label(_), do: dgettext("admin", "Retry distillation")

  defp has_error?(%{distillation: %{last_error: error}}) when is_binary(error), do: error != ""
  defp has_error?(_), do: false

  defp load_sessions(socket) do
    %{filters: filters, page: page, page_size: size} = socket.assigns
    result = AdminQueries.sessions_page(filters, page, size)
    assign(socket, sessions: result.rows, page: result.page, total: result.total)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="memory-page">
      <.memory_page_header title={dgettext("navigation", "Sessions")} subtitle={dgettext("admin", "Agent sessions and distillation history")} />
      <.memory_blank_state
        :if={@sessions == [] and @filters == %{}}
        id="memory-sessions-empty"
        title={dgettext("admin", "No sessions")}
        description={dgettext("admin", "No sessions have been captured yet.")}
      />
      <div :if={@sessions != [] or @filters != %{}} class="min-w-0 w-full overflow-x-auto">
        <.admin_data_grid id="memory-sessions-table" data={@sessions} hover zebra server_page show_empty keyword_field="q" filter_event="search" filter_values={@filters}>
          <:col :let={s} filter_field="session_id" label={dgettext("admin", "Session")}><span class="break-all">{s.session.session_id}</span></:col>
          <:col :let={s} filter_field="host_id" label={dgettext("admin", "Host")}>{s.session.host_id}</:col>
          <:col :let={s} filter_field="agent_id" label={dgettext("admin", "Agent")}>{s.session.agent_id}</:col>
          <:col :let={s} filter_field="integration" label={dgettext("admin", "Integration")}>{s.session.integration}</:col>
          <:col :let={s} label={dgettext("admin", "Gaps")}>{s.session.gap_count}</:col>
          <:col :let={s} filter_field="status" label={dgettext("common", "Status")} filter_options={enum_options(~w(active stopped completed abandoned))}>{s.session.status}</:col>
          <:col :let={s} label={dgettext("admin", "Started")}>
            <.local_time id={"memory-session-started-#{s.session.subject_id}"}
              datetime={s.session.started_at} format="short" />
          </:col>
          <:col :let={s} label={dgettext("admin", "Ended")}>
            <.local_time id={"memory-session-ended-#{s.session.subject_id}"}
              datetime={s.session.ended_at} format="short" />
          </:col>
          <:col :let={s} label={dgettext("admin", "Events")}>{s.event_count}</:col>
          <:col :let={s} filter_field="distillation" label={dgettext("admin", "Distillation")} filter_options={enum_options([{"missing", dgettext("common", "None")} | ~w(pending running completed failed blocked)])}>
            <span :if={s.distillation} data-grid-value={s.distillation.status} id={"distill-status-#{s.session.subject_id}"}>
              {s.distillation.status}
            </span>
          </:col>
          <:col :let={s} label={dgettext("admin", "Distillation mode")}>
            <span :if={s.distillation} id={"distill-mode-#{s.session.subject_id}"}>{s.distillation.mode}</span>
          </:col>
          <:col :let={s} label={dgettext("errors", "Error")}>
            <.dm_tooltip :if={has_error?(s)} :let={attrs} content={dgettext("admin", "View error")} position="top">
              <.dm_btn {attrs} id={"distill-error-#{s.session.subject_id}"} type="button"
                size="sm" shape="circle" variant="ghost" class="text-error" aria-haspopup="dialog"
                aria-label={dgettext("admin", "View distillation error for %{session}", session: s.session.session_id)}
                phx-click={JS.push("show-error", value: %{subject_id: s.session.subject_id}) |> JS.push_focus()}>
                <.dm_icon name="ui:error-circle" class="h-5 w-5" />
              </.dm_btn>
            </.dm_tooltip>
          </:col>
          <:col :let={s} label={dgettext("admin", "Records")}>{s.distillation && s.distillation.records_written}</:col>
          <:col :let={s} id="actions" label={dgettext("common", "Actions")}>
            <.dm_tooltip
              :if={retryable?(s)}
              :let={attrs}
              content={distill_label(s)}
              position="bottom"
            >
              <.dm_btn
                {attrs}
                id={"distill-retry-#{s.session.subject_id}"}
                type="button"
                size="sm"
                shape="circle"
                variant="ghost"
                aria-label={dgettext("admin", "%{action} for %{session}", action: distill_label(s), session: s.session.session_id)}
                phx-click="retry-distillation"
                phx-value-subject_id={s.session.subject_id}
                phx-disable-with={dgettext("admin", "Scheduling…")}
              >
                <.dm_icon name={if s.distillation, do: "ui:refresh", else: "ui:play"} class="h-4 w-4" />
              </.dm_btn>
            </.dm_tooltip>
          </:col>
        </.admin_data_grid>
      </div>
      <.pagination id="memory-sessions-pagination" page={@page} page_size={@page_size} total={@total} />
      <.dm_modal :if={@error_session} id="distill-error-dialog" size="lg"
        phx-hook="OpenAIServiceModal" phx-remove={JS.pop_focus()} close_label={dgettext("common", "Close")}>
        <:title>{dgettext("admin", "Distillation error")}</:title>
        <:body class="space-y-3">
          <p class="text-sm text-on-surface-variant wrap-anywhere">{@error_session.session.session_id}</p>
          <pre class="max-h-[60vh] overflow-y-auto whitespace-pre-wrap wrap-anywhere text-sm">{@error_session.distillation.last_error}</pre>
        </:body>
      </.dm_modal>
    </div>
    """
  end
end
