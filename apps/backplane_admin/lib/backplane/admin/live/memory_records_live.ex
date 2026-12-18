defmodule Backplane.Admin.MemoryRecordsLive do
  use Backplane.Admin, :live_view

  import Backplane.Admin.Components.Pagination, only: [pagination: 1]
  import Backplane.Admin.MemoryComponents, only: [memory_blank_state: 1, memory_page_header: 1]

  alias Backplane.Admin.Components.{GridQuery, Pagination}
  alias Backplane.Memory.{Record, Records}

  @sort_fields ~w(kind observed_at)
  @text_fields ~w(q host_id agent_id since)
  @enum_fields ~w(kind status writer)
  @empty_form Map.new(@text_fields ++ @enum_fields, &{&1, ""})

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(current_path: "/memory/records")
     |> assign(form: @empty_form)
     |> assign(
       include_inactive: false,
       selected: nil,
       records: [],
       page: 1,
       page_size: 20,
       total: 0,
       sorting: []
     )}
  end

  @impl true
  def handle_params(_params, _uri, socket) do
    {:noreply, if(connected?(socket), do: load(socket), else: socket)}
  end

  @impl true
  def handle_event("search", params, socket) do
    form = GridQuery.filters(params, @text_fields, @enum_fields)

    include_inactive =
      Enum.any?(GridQuery.enum_values(params["include_inactive"]), &(&1 in ["true", "on"]))

    {:noreply,
     socket
     |> assign(
       form: Map.merge(@empty_form, form),
       sorting: GridQuery.sorting(params["sorting"], @sort_fields),
       page: 1
     )
     |> assign(include_inactive: include_inactive, selected: nil)
     |> load()}
  end

  def handle_event("page", params, socket) do
    %{page: page, page_size: size, total: total} = socket.assigns
    requested_size = Pagination.page_size(params["page_size"], size)

    page =
      if requested_size == size,
        do: Pagination.page(params["current"], total, size, page),
        else: 1

    {:noreply, socket |> assign(page: page, page_size: requested_size) |> load()}
  end

  def handle_event("select", %{"id" => id}, socket) do
    case Records.get(id) do
      {:ok, detail} ->
        {:noreply, assign(socket, selected: detail, forget_errors: [])}

      {:error, :not_found} ->
        {:noreply, record_not_found(socket)}
    end
  end

  def handle_event("close", _params, socket), do: {:noreply, assign(socket, selected: nil)}

  def handle_event("forget", %{"record_id" => id, "reason" => reason}, socket) do
    reason = String.trim(reason)

    if reason == "" do
      {:noreply, assign(socket, forget_errors: [reason_required()])}
    else
      case Records.forget(id, reason) do
        {:ok, _record} ->
          {:noreply,
           socket
           |> put_flash(:info, dgettext("admin", "Record forgotten"))
           |> assign(selected: nil)
           |> load()}

        {:error, :not_found} ->
          {:noreply, record_not_found(socket)}
      end
    end
  end

  defp reason_required, do: dgettext("errors", "A reason is required to forget a record")

  defp record_not_found(socket) do
    socket
    |> assign(selected: nil)
    |> put_flash(:error, dgettext("errors", "Record not found"))
  end

  defp load(socket) do
    %{"q" => q} = form = socket.assigns.form

    filters =
      form
      |> Map.drop(["q"])
      |> Enum.reject(fn {_k, v} -> v == "" end)
      |> Map.new()
      |> Map.put("include_inactive", socket.assigns.include_inactive or form["status"] != "")

    %{page: page, page_size: size, sorting: sorting} = socket.assigns
    assign(socket, Records.page(String.trim(q), filters, page, size, sorting))
  rescue
    e in ArgumentError ->
      socket
      |> put_flash(
        :error,
        dgettext("errors", "Invalid filter: %{message}", message: Exception.message(e))
      )
      |> assign(records: [], page: 1, total: 0)
  end

  defp excerpt(%{title: t}) when is_binary(t) and t != "", do: t
  defp excerpt(%{content: c}), do: String.slice(c || "", 0, 120)

  defp subjects(%{subject_keys: keys}), do: Enum.join(keys || [], ", ")

  @impl true
  def render(assigns) do
    ~H"""
    <div class="memory-page">
      <.memory_page_header title={dgettext("navigation", "Records")} subtitle={dgettext("admin", "Search and review the global memory record store")} />

      <.memory_blank_state
        :if={@records == []}
        id="memory-records-empty"
        title={dgettext("admin", "No records")}
        description={dgettext("admin", "No memory records match the current filters.")}
      />

      <div id="memory-records-grid" class="min-w-0 w-full overflow-x-auto mt-4"
        phx-hook="MemoryRecordsGrid" phx-mounted={JS.ignore_attributes("style")}>
        <.admin_data_grid id="memory-records-table" data={@records} hover zebra server_page keyword_field="q" filter_event="search"
          filter_values={@form |> Map.put("include_inactive", if(@include_inactive, do: "true")) |> Map.put("sorting", @sorting)}>
          <:col label={dgettext("admin", "Since (ISO 8601)")} hidden label_class="hidden" class="hidden" filter_field="since">{@form["since"]}</:col>
          <:col label={dgettext("admin", "Include inactive")} hidden label_class="hidden" class="hidden" filter_field="include_inactive"
            filter_options={[%{value: "true", label: dgettext("common", "Yes")}]}>
            {if @include_inactive, do: dgettext("common", "Yes"), else: dgettext("common", "No")}
          </:col>
          <:col :let={r} label={dgettext("admin", "Kind")} filter_field="kind" sort={%{}} filter_options={enum_options(Record.kinds())}>{r.kind}</:col>
          <:col :let={r} id="record" pin="left" label={dgettext("admin", "Record")}>
            <button type="button" id={"record-#{r.id}"} data-grid-row-id={r.id} data-grid-restore-focus phx-click="select" phx-value-id={r.id}
              aria-haspopup="dialog" aria-controls={@selected && "memory-record-detail"}
              aria-expanded={to_string(@selected != nil and @selected.record.id == r.id)}
              class="cursor-pointer rounded-sm text-left text-on-surface underline decoration-primary underline-offset-2 aria-expanded:bg-primary-container aria-expanded:text-on-primary-container aria-expanded:decoration-current">
              {excerpt(r)}
            </button>
          </:col>
          <:col :let={r} label={dgettext("admin", "Subjects")}>{subjects(r)}</:col>
          <:col :let={r} label={dgettext("common", "Status")} filter_field="status" filter_options={enum_options(Record.statuses())}>{r.status}</:col>
          <:col :let={r} label={dgettext("admin", "Writer")} filter_field="writer" filter_options={enum_options(Record.writers())}>{r.writer}</:col>
          <:col :let={r} label={dgettext("admin", "Host")} filter_field="host_id">{r.host_id}</:col>
          <:col :let={r} label={dgettext("admin", "Agent")} filter_field="agent_id">{r.agent_id}</:col>
          <:col :let={r} id="observed_at" label={dgettext("admin", "Observed")} value_type="timestamp" sort={%{}}><.local_time datetime={r.observed_at} format="short" /></:col>
        </.admin_data_grid>
      </div>
      <.pagination id="memory-records-pagination" page={@page} page_size={@page_size} total={@total} />

      <div
        :if={@selected}
        id="memory-record-detail"
        class="drawer drawer-right w-[42rem] max-w-[clamp(15rem,100vw-9rem,80vw)] overscroll-contain sm:max-w-[60vw] lg:max-w-[50vw]"
        role="dialog"
        aria-labelledby="memory-record-title"
        popover="manual"
        data-open="true"
        phx-hook="DuskmoonPopover"
        phx-window-keydown={JS.exec("phx-click", to: "#memory-record-close")}
        phx-key="Escape"
      >
        <div class="drawer-header">
          <.dm_icon name="ui:brain" class="h-5 w-5 text-on-surface-variant" />
          <span class="drawer-title">{dgettext("admin", "Record")}</span>
          <button type="button" id="memory-record-close" class="drawer-close" aria-label={dgettext("common", "Close")}
            phx-click={JS.push("close") |> JS.focus(to: "#record-#{@selected.record.id}")} autofocus>
            <.dm_icon name="ui:close" class="h-5 w-5" />
          </button>
        </div>
        <div id={"memory-record-body-#{@selected.record.id}"} class="drawer-body min-h-0 overscroll-contain p-4 sm:p-6 [overflow-wrap:anywhere]">
          <h2 id="memory-record-title" class="text-xl font-semibold" aria-live="polite">{@selected.record.title || @selected.record.kind}</h2>
          <p class="memory-record-content mt-3">{@selected.record.content}</p>
          <dl class="mt-6 grid grid-cols-[max-content_minmax(0,1fr)] gap-x-4 gap-y-2 border-t border-outline-variant pt-5 text-sm">
            <dt class="text-on-surface-variant">{dgettext("common", "Status")}</dt><dd>{@selected.record.status}</dd>
            <dt class="text-on-surface-variant">{dgettext("admin", "Writer")}</dt><dd>{@selected.record.writer}</dd>
            <dt class="text-on-surface-variant">{dgettext("admin", "Host")}</dt><dd>{@selected.record.host_id || "—"}</dd>
            <dt class="text-on-surface-variant">{dgettext("admin", "Agent")}</dt><dd>{@selected.record.agent_id || "—"}</dd>
            <dt class="text-on-surface-variant">{dgettext("admin", "Integration")}</dt><dd>{@selected.record.integration || "—"}</dd>
            <dt class="text-on-surface-variant">{dgettext("admin", "Session")}</dt><dd>{@selected.record.session_id || "—"}</dd>
            <dt class="text-on-surface-variant">{dgettext("admin", "Client")}</dt><dd>{@selected.record.client_id || "—"}</dd>
            <dt class="text-on-surface-variant">{dgettext("admin", "Source events")}</dt><dd>{Enum.join(@selected.record.source_event_ids, ", ")}</dd>
            <dt :if={@selected.record.forgotten_reason} class="text-on-surface-variant">{dgettext("admin", "Forgotten reason")}</dt>
            <dd :if={@selected.record.forgotten_reason}>{@selected.record.forgotten_reason}</dd>
          </dl>

          <h3 class="memory-section-title mt-6">{dgettext("admin", "History")}</h3>
          <p :if={@selected.history == []} class="text-sm text-on-surface-variant">{dgettext("admin", "No earlier versions.")}</p>
          <ul id="memory-record-history" class="list-disc pl-5 text-sm">
            <li :for={h <- @selected.history}>{h.status}: {excerpt(h)}</li>
          </ul>

          <.form :if={@selected.record.status == "active"} id="memory-record-forget" for={%{}} phx-submit="forget"
            class="mt-6 flex flex-col gap-3 border-t border-outline-variant pt-5 sm:flex-row sm:items-end">
            <input type="hidden" name="record_id" value={@selected.record.id} />
            <.dm_input id={"memory-record-forget-reason-#{@selected.record.id}"} name="reason" label={dgettext("admin", "Reason")} value=""
              field_class="flex-1" errors={@forget_errors} required pattern={~S".*\S.*"} title={reason_required()} />
            <.dm_btn type="submit" native_submit variant="error" phx-disable-with={dgettext("admin", "Forgetting…")}>{dgettext("admin", "Forget")}</.dm_btn>
          </.form>
        </div>
      </div>
    </div>
    """
  end
end
