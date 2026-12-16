defmodule Backplane.Admin.LogsJobsLive do
  use Backplane.Admin, :live_view

  import Backplane.Admin.Components.Pagination, only: [pagination: 1]
  import Backplane.Admin.LogsComponents
  import Ecto.Query

  alias Backplane.Memory.Privacy.Filter
  alias Backplane.PubSubBroadcaster
  alias Backplane.Repo
  require Logger

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      PubSubBroadcaster.subscribe(PubSubBroadcaster.skills_sync_topic())
    end

    {:ok,
     assign(socket,
       current_path: "/system/logs/jobs",
       loading: true,
       jobs: [],
       page: 1,
       page_size: page_size(),
       total: 0,
       error: false,
       selected_job_id: nil,
       selected_job: nil
     )}
  end

  @impl true
  def handle_params(params, uri, socket) do
    socket = assign(socket, :pagination_refresh, JS.patch(uri, replace: true))

    selected_job_id = parse_job_id(params["job_id"])

    {:noreply,
     socket
     |> assign(selected_job_id: selected_job_id)
     |> load_data(params)}
  end

  @impl true
  def handle_event("jobs-page", params, socket) do
    {:noreply, patch_log_page(socket, params, %{job_id: socket.assigns.selected_job_id})}
  end

  @impl true
  def handle_info({event, _payload}, socket) when event in [:started] do
    params =
      filter_query_params(%{page: socket.assigns.page, page_size: socket.assigns.page_size})

    {:noreply, load_data(socket, params)}
  end

  def handle_info(_, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <h1 class="mb-2 text-2xl font-bold">{dgettext("admin", "Background Jobs")}</h1>
      <p class="mb-4 text-sm text-on-surface-variant">{dgettext("admin", "Recent Styx job activity.")}</p>

      <.dm_card
        :if={@selected_job}
        id={"job-detail-#{@selected_job.id}"}
        variant="bordered"
        padding="sm"
        class="mb-6"
      >
        <h2 class="font-semibold">{dgettext("admin", "Job detail")}</h2>
        <dl class="mt-3 grid gap-2 text-sm sm:grid-cols-2">
          <div><dt class="text-on-surface-variant">{dgettext("admin", "Worker")}</dt><dd class="font-mono text-xs">{@selected_job.worker}</dd></div>
          <div><dt class="text-on-surface-variant">{dgettext("admin", "Queue / state")}</dt><dd>{@selected_job.queue} / {@selected_job.state}</dd></div>
          <div><dt class="text-on-surface-variant">{dgettext("admin", "Attempt")}</dt><dd>{@selected_job.attempt}/{@selected_job.max_attempts}</dd></div>
        </dl>
        <h3 class="mt-4 text-sm font-semibold">{dgettext("admin", "Sanitized error")}</h3>
        <pre class="mt-2 max-h-72 overflow-auto whitespace-pre-wrap break-words text-xs">{@selected_job.error_detail}</pre>
      </.dm_card>

      <.error_state :if={@error} title={dgettext("admin", "Records unavailable")} message={dgettext("errors", "Could not load recent jobs.")} />

      <.admin_data_grid :if={!@error} id="jobs-table" data={@jobs} show_empty pagination={false} hover zebra>
        <:col :let={job} label={dgettext("admin", "Worker")}>
          <.link
            patch={job_path(job.id, @page, @page_size)}
            class="font-mono text-xs text-primary underline"
          >
            {short_worker(job.worker)}
          </.link>
        </:col>
        <:col :let={job} label={dgettext("admin", "Queue")}>{job.queue}</:col>
        <:col :let={job} label={dgettext("common", "State")} filter_options={enum_options(Styx.Job.states())}>
          <.dm_badge variant={state_badge_variant(job.state)} size="sm">{job.state}</.dm_badge>
        </:col>
        <:col :let={job} label={dgettext("admin", "Attempt")} value_type="number">{job.attempt}</:col>
        <:col :let={job} label={dgettext("admin", "Max attempts")} value_type="number">{job.max_attempts}</:col>
        <:col :let={job} label={dgettext("admin", "Started")}>
          <.local_time id={"job-attempt-time-#{job.id}"} datetime={job.attempted_at} format="short" />
        </:col>
        <:col :let={job} label={dgettext("admin", "Completed")}>
          <.local_time id={"job-complete-time-#{job.id}"} datetime={job.completed_at} format="short" />
        </:col>
      </.admin_data_grid>

      <.pagination refresh_event={@pagination_refresh} :if={!@error} id="jobs-pagination" page={@page} page_size={@page_size} total={@total} event="jobs-page" />
    </div>
    """
  end

  defp load_data(socket, params) do
    query =
      from(j in "styx_jobs",
        where: j.state in ["completed", "executing", "retryable", "discarded"]
      )

    total = Repo.aggregate(query, :count)
    {page, page_size, offset} = log_page(params, total)
    jobs = load_recent_jobs(query, page_size, offset)
    selected_job = load_selected_job(socket.assigns.selected_job_id)

    assign(socket,
      loading: false,
      jobs: jobs,
      selected_job: selected_job,
      page: page,
      page_size: page_size,
      total: total,
      error: false
    )
  rescue
    error ->
      Logger.warning("Jobs query failed (#{inspect(error.__struct__)})")
      assign(socket, loading: false, jobs: [], selected_job: nil, total: 0, error: true)
  end

  defp job_path(job_id, page, size) do
    params =
      filter_query_params(%{
        job_id: job_id,
        page: if(page > 1, do: page),
        page_size: if(size != page_size(), do: size)
      })

    ~p"/system/logs/jobs?#{params}"
  end

  defp load_selected_job(nil), do: nil

  defp load_selected_job(job_id) do
    from(j in "styx_jobs",
      where: j.id == ^job_id,
      select: %{
        id: j.id,
        worker: j.worker,
        queue: j.queue,
        state: j.state,
        attempt: j.attempt,
        max_attempts: j.max_attempts,
        errors: j.errors
      }
    )
    |> Repo.one()
    |> sanitize_job_errors()
  rescue
    _ -> nil
  end

  defp sanitize_job_errors(nil), do: nil

  defp sanitize_job_errors(job) do
    encoded = Formata.JSON.encode!(job.errors || [])
    {:ok, error_detail} = Filter.apply_bounded(encoded, 4_096)
    Map.put(job, :error_detail, error_detail)
  end

  defp parse_job_id(value) when is_binary(value) do
    case Integer.parse(value) do
      {id, ""} when id > 0 -> id
      _ -> nil
    end
  end

  defp parse_job_id(_value), do: nil

  defp load_recent_jobs(query, size, offset) do
    from(j in query,
      order_by: [desc: j.attempted_at, desc: j.id],
      limit: ^size,
      offset: ^offset,
      select: %{
        id: j.id,
        worker: j.worker,
        queue: j.queue,
        state: j.state,
        attempted_at: j.attempted_at,
        completed_at: j.completed_at,
        attempt: j.attempt,
        max_attempts: j.max_attempts
      }
    )
    |> Repo.all()
  end

  defp short_worker(worker) when is_binary(worker) do
    worker
    |> String.split(".")
    |> Enum.take(-2)
    |> Enum.join(".")
  end

  defp short_worker(worker), do: to_string(worker)

  defp state_badge_variant("completed"), do: "success"
  defp state_badge_variant("executing"), do: "info"
  defp state_badge_variant("retryable"), do: "warning"
  defp state_badge_variant("discarded"), do: "error"
  defp state_badge_variant(_), do: "neutral"
end
