defmodule Backplane.Admin.DashboardPlanUsageLive do
  use Backplane.Admin, :live_view

  alias Backplane.Monitor
  alias Backplane.Monitor.Plan

  @state_refresh_interval 60_000
  @claude_code_windows [
    "five_hour",
    "seven_day",
    "seven_day_opus",
    "seven_day_sonnet",
    "seven_day_omelette",
    "seven_day_cowork",
    "seven_day_oauth_apps",
    "cinder_cove",
    "iguana_necktie",
    "omelette_promotional",
    "tangelo"
  ]

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Process.send_after(self(), :refresh, @state_refresh_interval)
    end

    {:ok,
     assign(socket,
       current_path: "/dashboard/usage/plans",
       loading: true,
       plan_data: []
     )}
  end

  @impl true
  def handle_params(_params, _uri, socket) do
    {:noreply, load_usage_data(socket)}
  end

  @impl true
  def handle_info(:refresh, socket) do
    Process.send_after(self(), :refresh, @state_refresh_interval)
    {:noreply, load_usage_data(socket)}
  end

  def handle_info(_, socket), do: {:noreply, socket}

  @impl true
  def handle_event("refresh_grid", _params, socket),
    do: {:noreply, load_usage_data(socket)}

  def handle_event("refresh", _, socket) do
    {:noreply, load_usage_data(socket, refresh?: true)}
  end

  defp load_usage_data(socket, opts \\ []) do
    plan_data =
      try do
        if Keyword.get(opts, :refresh?, false) do
          Monitor.refresh_plan_usages()
        else
          Monitor.list_plan_usage_states()
        end
      rescue
        _ -> []
      end

    assign(socket, loading: false, plan_data: plan_data)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="space-y-6">
      <div class="flex items-center justify-between gap-4">
        <h1 class="text-2xl font-bold">{dgettext("navigation", "Plan Usage")}</h1>
        <div class="flex items-center gap-3">
          <.link navigate={~p"/system/monitor/plans"} class="text-sm text-primary underline">
            {dgettext("admin", "Manage Plans")}
          </.link>
          <.dm_btn variant="primary" size="sm" phx-click="refresh">{dgettext("common", "Refresh")}</.dm_btn>
        </div>
      </div>

      <div :if={@plan_data == [] && !@loading} class="text-on-surface-variant">
        {dgettext("admin", "No active plans configured.")}
        <.link navigate={~p"/system/monitor/plans"} class="text-primary underline">
          {dgettext("admin", "Add a plan")}
        </.link>
        {dgettext("admin", "to start monitoring usage.")}
      </div>

      <div class="grid grid-cols-1 gap-6">
        <div :for={item <- @plan_data}>
          <%= case item.usage do %>
            <% {:ok, %{provider: "zai"} = data} -> %>
              <.zai_card plan={item.plan} data={data} fetched_at={item.fetched_at} />
            <% {:ok, %{provider: "minimax"} = data} -> %>
              <.minimax_card plan={item.plan} data={data} fetched_at={item.fetched_at} />
            <% {:ok, %{provider: "openai_codex"} = data} -> %>
              <.openai_codex_card plan={item.plan} data={data} fetched_at={item.fetched_at} />
            <% {:ok, %{provider: "google_ai"} = data} -> %>
              <.google_antigravity_card plan={item.plan} data={data} fetched_at={item.fetched_at} />
            <% {:ok, %{provider: "claude_code"} = data} -> %>
              <.claude_code_card plan={item.plan} data={data} fetched_at={item.fetched_at} />
            <% {:unsupported, _provider} -> %>
              <.unsupported_card plan={item.plan} />
            <% {:error, reason} -> %>
              <.error_card plan={item.plan} reason={reason} />
            <% nil -> %>
              <.loading_card plan={item.plan} />
          <% end %>
        </div>
      </div>
    </div>
    """
  end

  # --- z.ai Card ---

  defp zai_card(assigns) do
    ~H"""
    <.dm_card variant="bordered">
      <:title>
        <div class="flex items-center justify-between">
          <div class="flex items-center gap-2">
            <span class="font-semibold">{@plan.name}</span>
            <.dm_badge variant="info" size="sm">z.ai</.dm_badge>
          </div>
          <span class="text-xs text-on-surface-variant">
            {dgettext("admin", "Updated")} <.local_time datetime={@fetched_at} format="time" />
          </span>
        </div>
      </:title>
      <div class="space-y-4">
        <div :for={limit <- @data.limits} class="space-y-2">
          <div class="flex items-center justify-between">
            <span class="text-sm font-medium">{limit_label(limit.type)}</span>
            <div class="flex items-center gap-2">
              <span :if={limit.remaining} class="text-xs text-on-surface-variant">
                {dgettext("admin", "%{remaining} remaining", remaining: limit.remaining)}
              </span>
              <.dm_badge variant={percentage_variant(limit.percentage)} size="sm">
                {dgettext("admin", "%{percentage}% used", percentage: limit.percentage)}
              </.dm_badge>
            </div>
          </div>
          <.usage_bar percentage={limit.percentage} />
          <div class="flex items-center justify-between text-xs text-on-surface-variant">
            <span>{dgettext("admin", "Window: %{number} %{unit}", number: limit.number, unit: unit_label(limit.unit))}</span>
            <span :if={limit.next_reset}>
              {dgettext("admin", "Resets:")} <.local_time datetime={limit.next_reset} format="short" />
            </span>
          </div>
          <div :if={limit.details != []} class="mt-2">
            <.admin_data_grid id={"zai-details-#{limit.type}"} data={limit.details} hover zebra>
              <:col :let={d} label={dgettext("admin", "Tool")}>{d.tool_name}</:col>
              <:col :let={d} label={dgettext("admin", "Used")}>{d.used}</:col>
            </.admin_data_grid>
          </div>
        </div>
      </div>
    </.dm_card>
    """
  end

  # --- MiniMax Card ---

  defp minimax_card(assigns) do
    ~H"""
    <.dm_card variant="bordered">
      <:title>
        <div class="flex items-center justify-between">
          <div class="flex items-center gap-2">
            <span class="font-semibold">{@plan.name}</span>
            <.dm_badge variant="info" size="sm">MiniMax</.dm_badge>
          </div>
          <span class="text-xs text-on-surface-variant">
            {dgettext("admin", "Updated")} <.local_time datetime={@fetched_at} format="time" />
          </span>
        </div>
      </:title>
      <div class="space-y-3">
        <.admin_data_grid id={"minimax-models-#{@plan.id}"} data={@data.models} hover zebra>
          <:col :let={m} label={dgettext("admin", "Category")}>{m.name}</:col>
          <:col :let={m} label={dgettext("admin", "Current (5h)")} value_type="number">
            <.remaining_usage percent={m.current_interval_remaining_percent} />
          </:col>
          <:col :let={m} label={dgettext("admin", "5h start")} value_type="timestamp">
            <.local_time id={"minimax-#{@plan.id}-#{m.name}-start"} datetime={m.start_time} format="short" />
          </:col>
          <:col :let={m} label={dgettext("admin", "5h end")} value_type="timestamp">
            <.local_time id={"minimax-#{@plan.id}-#{m.name}-end"} datetime={m.end_time} format="short" />
          </:col>
          <:col :let={m} label={dgettext("admin", "5h time left")} value_type="number">
            <.remaining_time ms={m.remains_time} />
          </:col>
          <:col :let={m} label={dgettext("admin", "Weekly")} value_type="number">
            <.remaining_usage percent={m.current_weekly_remaining_percent} />
          </:col>
          <:col :let={m} label={dgettext("admin", "Weekly start")} value_type="timestamp">
            <.local_time id={"minimax-#{@plan.id}-#{m.name}-weekly-start"} datetime={m.weekly_start_time} format="short" />
          </:col>
          <:col :let={m} label={dgettext("admin", "Weekly end")} value_type="timestamp">
            <.local_time id={"minimax-#{@plan.id}-#{m.name}-weekly-end"} datetime={m.weekly_end_time} format="short" />
          </:col>
          <:col :let={m} label={dgettext("admin", "Weekly time left")} value_type="number">
            <.remaining_time ms={m.weekly_remains_time} />
          </:col>
        </.admin_data_grid>
      </div>
    </.dm_card>
    """
  end

  # --- OpenAI Codex Card ---

  defp openai_codex_card(assigns) do
    assigns =
      assigns
      |> assign(:limits, openai_codex_limits(assigns.data.limits))
      |> assign(:plan_type, format_plan_type(assigns.data.plan_type))

    ~H"""
    <.dm_card variant="bordered">
      <:title>
        <div class="flex items-center justify-between">
          <div class="flex items-center gap-2">
            <span class="font-semibold">{@plan.name}</span>
            <.dm_badge variant="info" size="sm">OpenAI Codex</.dm_badge>
          </div>
          <span class="text-xs text-on-surface-variant">
            {dgettext("admin", "Updated")} <.local_time datetime={@fetched_at} format="time" />
          </span>
        </div>
      </:title>
      <div class="space-y-4">
        <dl class="grid grid-cols-1 gap-3 text-sm sm:grid-cols-3">
          <div>
            <dt class="text-xs text-on-surface-variant">{dgettext("admin", "Plan")}</dt>
            <dd class="font-medium">{@plan_type}</dd>
          </div>
          <div>
            <dt class="text-xs text-on-surface-variant">{dgettext("common", "Status")}</dt>
            <dd class="font-medium">{@data.status || "ok"}</dd>
          </div>
          <div>
            <dt class="text-xs text-on-surface-variant">{dgettext("admin", "Buckets")}</dt>
            <dd class="font-medium">{length(@limits)}</dd>
          </div>
        </dl>

        <div :if={@limits != []} class="grid grid-cols-1 gap-4 xl:grid-cols-2">
          <div
            :for={limit <- @limits}
            class="rounded border border-outline-variant bg-surface-container-low p-4"
          >
            <div class="mb-3 flex items-start justify-between gap-3">
              <div>
                <div class="text-sm font-semibold">{openai_codex_limit_title(limit)}</div>
                <div class="text-xs text-on-surface-variant">{limit.limit_id}</div>
              </div>
              <.dm_badge
                :if={limit.rate_limit_reached_type}
                variant="error"
                size="sm"
              >
                {dgettext("admin", "Limited")}
              </.dm_badge>
            </div>

            <div class="grid grid-cols-1 gap-3 md:grid-cols-2">
              <.openai_codex_window title={dgettext("admin", "Primary")} window={limit.primary} />
              <.openai_codex_window title={dgettext("admin", "Secondary")} window={limit.secondary} />
            </div>

            <dl
              :if={limit.credits || limit.rate_limit_reached_type}
              class="mt-3 grid grid-cols-1 gap-3 text-xs sm:grid-cols-2"
            >
              <div :if={limit.credits}>
                <dt class="text-on-surface-variant">{dgettext("admin", "Credits")}</dt>
                <dd class="font-medium">{format_openai_codex_credits(limit.credits)}</dd>
              </div>
              <div :if={limit.rate_limit_reached_type}>
                <dt class="text-on-surface-variant">{dgettext("admin", "Limit reached")}</dt>
                <dd class="font-medium">{limit.rate_limit_reached_type}</dd>
              </div>
            </dl>
          </div>
        </div>

        <div :if={@limits == []} class="text-sm text-on-surface-variant">
          {dgettext("admin", "No OpenAI Codex usage buckets reported.")}
        </div>
      </div>
    </.dm_card>
    """
  end

  defp openai_codex_window(assigns) do
    assigns =
      assigns
      |> assign(:used_percent, openai_codex_used_percent(assigns.window))
      |> assign(:percentage, normalize_percentage(openai_codex_used_percent(assigns.window)) || 0)

    ~H"""
    <div class="rounded border border-outline-variant bg-surface p-3">
      <div class="mb-2 flex items-center justify-between gap-3">
        <span class="text-xs font-medium">{@title}</span>
        <.dm_badge :if={@window} variant={percentage_variant(@percentage)} size="sm">
          {dgettext("admin", "%{percent} used", percent: format_used_percent(@used_percent))}
        </.dm_badge>
      </div>

      <div :if={@window} class="space-y-2">
        <.usage_bar percentage={@percentage} />
        <div class="flex items-center justify-between gap-3 text-xs text-on-surface-variant">
          <span>{format_window_minutes(@window.window_duration_mins)}</span>
          <span>{format_unix_reset_at(@window.resets_at)}</span>
        </div>
      </div>

      <div :if={!@window} class="text-xs text-on-surface-variant">
        {dgettext("admin", "Not reported")}
      </div>
    </div>
    """
  end

  # --- Google Antigravity Card ---

  defp google_antigravity_card(assigns) do
    data = assigns.data || %{}

    assigns =
      assigns
      |> assign(:credits, google_antigravity_credits(map_value(data, "credits")))
      |> assign(:links, google_antigravity_links(map_value(data, "links")))
      |> assign(:plan_type, format_plan_type(map_value(data, "plan_type")))
      |> assign(:status, map_value(data, "status") || "ok")

    ~H"""
    <.dm_card variant="bordered">
      <:title>
        <div class="flex items-center justify-between">
          <div class="flex items-center gap-2">
            <span class="font-semibold">{@plan.name}</span>
            <.dm_badge variant="info" size="sm">Google Antigravity</.dm_badge>
          </div>
          <span class="text-xs text-on-surface-variant">
            {dgettext("admin", "Updated")} <.local_time datetime={@fetched_at} format="time" />
          </span>
        </div>
      </:title>
      <div class="space-y-4">
        <dl class="grid grid-cols-1 gap-3 text-sm sm:grid-cols-3">
          <div>
            <dt class="text-xs text-on-surface-variant">{dgettext("admin", "Plan")}</dt>
            <dd class="font-medium">{@plan_type}</dd>
          </div>
          <div>
            <dt class="text-xs text-on-surface-variant">{dgettext("common", "Status")}</dt>
            <dd class="font-medium">{@status}</dd>
          </div>
          <div>
            <dt class="text-xs text-on-surface-variant">{dgettext("admin", "Usage Groups")}</dt>
            <dd class="font-medium">{length(@credits)}</dd>
          </div>
        </dl>

        <div :if={@credits != []} class="grid grid-cols-1 gap-4 md:grid-cols-2">
          <div
            :for={credit <- @credits}
            data-google-quota-group={map_value(credit, "id")}
            class="rounded border border-outline-variant bg-surface-container-low p-4"
          >
            <div class="mb-3">
              <div class="text-sm font-semibold">{map_value(credit, "label")}</div>
              <div :if={map_value(credit, "description")} class="text-xs text-on-surface-variant">
                {map_value(credit, "description")}
              </div>
            </div>

            <div
              :if={map_value(credit, "buckets") && map_value(credit, "buckets") != []}
              class="mt-3 space-y-2 border-t border-outline-variant/60 pt-3"
            >
              <.google_quota_window
                :for={sub <- map_value(credit, "buckets")}
                window={sub}
                label={map_value(sub, "label")}
              />
            </div>

            <.google_quota_window
              :if={!map_value(credit, "buckets") || map_value(credit, "buckets") == []}
              window={credit}
              label={dgettext("admin", "Quota remaining")}
            />
          </div>
        </div>

        <div :if={@credits == []} class="text-sm text-on-surface-variant">
          {dgettext("admin", "No Google Antigravity credit buckets reported.")}
        </div>

        <div :if={@links != []} class="flex flex-wrap gap-3 text-sm">
          <.link
            :for={{label, url} <- @links}
            href={url}
            target="_blank"
            rel="noopener noreferrer"
            class="text-primary underline"
          >
            {label}
          </.link>
        </div>
      </div>
    </.dm_card>
    """
  end

  defp google_quota_window(assigns) do
    raw_remaining = google_quota_remaining_percent(assigns.window)
    remaining = if is_number(raw_remaining), do: Float.round(raw_remaining, 2)
    reset_time = map_value(assigns.window, "reset_time")

    assigns =
      assigns
      |> assign(:remaining, remaining)
      |> assign(:quota_available, raw_remaining == 100.0)
      |> assign(:reset_time, reset_time)
      |> assign(
        :refresh_in,
        if(is_number(raw_remaining) and raw_remaining < 100,
          do: google_quota_refresh_in(reset_time)
        )
      )

    ~H"""
    <div class="space-y-2 text-xs">
      <div class="flex items-center justify-between gap-3">
        <span class="font-medium">{@label}</span>
        <span class="font-medium text-on-surface-variant">
          {if is_number(@remaining),
            do:
              dgettext("admin", "%{percent}% remaining",
                percent: :erlang.float_to_binary(@remaining / 1, decimals: 2)
              ),
            else: dgettext("admin", "Quota unavailable")}
        </span>
      </div>
      <div
        :if={is_number(@remaining)}
        role="progressbar"
        aria-label={@label}
        aria-valuemin="0"
        aria-valuemax="100"
        aria-valuenow={@remaining}
        aria-valuetext={
          dgettext("admin", "%{percent}% remaining",
            percent: :erlang.float_to_binary(@remaining / 1, decimals: 2)
          )
        }
        class="h-2.5 w-full rounded-full bg-surface-container-high"
      >
        <div
          class={["h-2.5 rounded-full", bar_color(100 - @remaining)]}
          style={"width: #{@remaining}%"}
        >
        </div>
      </div>
      <div class="text-on-surface-variant">
        <span :if={@quota_available}>{dgettext("admin", "Quota available")}</span>
        <span :if={@refresh_in}>{dgettext("admin", "Refreshes in %{duration} ·", duration: @refresh_in)}</span>
        <span :if={@reset_time}>{dgettext("admin", "Resets")} {format_reset_at(@reset_time)}</span>
        <span :if={!@reset_time && !@quota_available}>{dgettext("admin", "No reset reported")}</span>
      </div>
    </div>
    """
  end

  # --- Claude Code Card ---

  defp claude_code_card(assigns) do
    assigns =
      assigns
      |> assign(:usage_windows, claude_code_usage_windows(assigns.data.usage))
      |> assign(:extra_usage, claude_code_extra_usage(assigns.data.usage))

    ~H"""
    <.dm_card variant="bordered">
      <:title>
        <div class="flex items-center justify-between">
          <div class="flex items-center gap-2">
            <span class="font-semibold">{@plan.name}</span>
            <.dm_badge variant="info" size="sm">Claude Code</.dm_badge>
          </div>
          <span class="text-xs text-on-surface-variant">
            {dgettext("admin", "Updated")} <.local_time datetime={@fetched_at} format="time" />
          </span>
        </div>
      </:title>
      <div class="space-y-4">
        <div
          :if={@usage_windows != []}
          class="grid grid-cols-1 gap-4 md:grid-cols-2 xl:grid-cols-3"
        >
          <div
            :for={window <- @usage_windows}
            class="rounded border border-outline-variant bg-surface-container-low p-4"
          >
            <div class="mb-3 flex items-center justify-between gap-3">
              <span class="text-sm font-medium">{window.label}</span>
              <.dm_badge variant={percentage_variant(window.utilization)} size="sm">
                {dgettext("admin", "%{percentage}% used", percentage: window.utilization)}
              </.dm_badge>
            </div>
            <.usage_bar percentage={window.utilization} />
            <div class="mt-2 text-xs text-on-surface-variant">
              <span :if={window.resets_at}>{dgettext("admin", "Resets")} {format_reset_at(window.resets_at)}</span>
              <span :if={!window.resets_at}>{dgettext("admin", "No reset reported")}</span>
            </div>
          </div>
        </div>

        <div
          :if={@extra_usage}
          class="rounded border border-outline-variant bg-surface-container-low p-4"
        >
          <div class="mb-3 flex items-center justify-between gap-3">
            <span class="text-sm font-medium">{dgettext("admin", "Extra Usage")}</span>
            <.dm_badge variant={if @extra_usage.enabled, do: "success", else: "warning"} size="sm">
              {if @extra_usage.enabled,
                do: dgettext("common", "Enabled"),
                else: dgettext("common", "Disabled")}
            </.dm_badge>
          </div>

          <div
            :if={@extra_usage.utilization}
            class="mb-3 flex items-center justify-between gap-3"
          >
            <.usage_bar_inline used={@extra_usage.utilization} total={100} />
            <span class="text-xs font-medium">{dgettext("admin", "%{percentage}% used", percentage: @extra_usage.utilization)}</span>
          </div>

          <dl class="grid grid-cols-1 gap-3 text-xs sm:grid-cols-3">
            <div>
              <dt class="text-on-surface-variant">{dgettext("admin", "Used Credits")}</dt>
              <dd class="font-medium">{format_credit(@extra_usage.used_credits, @extra_usage.currency)}</dd>
            </div>
            <div>
              <dt class="text-on-surface-variant">{dgettext("admin", "Monthly Limit")}</dt>
              <dd class="font-medium">{format_credit(@extra_usage.monthly_limit, @extra_usage.currency)}</dd>
            </div>
            <div>
              <dt class="text-on-surface-variant">{dgettext("admin", "Reason")}</dt>
              <dd class="font-medium">{@extra_usage.disabled_reason || dgettext("admin", "None")}</dd>
            </div>
          </dl>
        </div>

        <div :if={@usage_windows == [] && !@extra_usage} class="text-sm text-on-surface-variant">
          {dgettext("admin", "No Claude Code usage windows reported.")}
        </div>
      </div>
    </.dm_card>
    """
  end

  # --- Unsupported Card ---

  defp unsupported_card(assigns) do
    ~H"""
    <.dm_card variant="bordered">
      <:title>
        <div class="flex items-center gap-2">
          <span class="font-semibold">{@plan.name}</span>
          <.dm_badge variant="info" size="sm">
            {Plan.provider_label(@plan.provider)}
          </.dm_badge>
          <.dm_badge variant="warning" size="sm">{dgettext("admin", "Coming Soon")}</.dm_badge>
        </div>
      </:title>
      <p class="text-sm text-on-surface-variant">
        {dgettext("admin", "Usage monitoring for %{provider} is not yet implemented.", provider: Plan.provider_label(@plan.provider))}
      </p>
    </.dm_card>
    """
  end

  # --- Error Card ---

  defp error_card(assigns) do
    ~H"""
    <.dm_card variant="bordered">
      <:title>
        <div class="flex items-center gap-2">
          <span class="font-semibold">{@plan.name}</span>
          <.dm_badge variant="info" size="sm">
            {Plan.provider_label(@plan.provider)}
          </.dm_badge>
          <.dm_badge variant="error" size="sm">{dgettext("errors", "Error")}</.dm_badge>
        </div>
      </:title>
      <p class="text-sm text-error">
        {dgettext("errors", "Failed to fetch usage: %{reason}", reason: format_error(@reason))}
      </p>
    </.dm_card>
    """
  end

  defp loading_card(assigns) do
    ~H"""
    <.dm_card variant="bordered">
      <:title>
        <div class="flex items-center gap-2">
          <span class="font-semibold">{@plan.name}</span>
          <.dm_badge variant="info" size="sm">
            {Plan.provider_label(@plan.provider)}
          </.dm_badge>
        </div>
      </:title>
      <p class="text-sm text-on-surface-variant">{dgettext("admin", "Usage is loading.")}</p>
    </.dm_card>
    """
  end

  # --- Shared Components ---

  defp usage_bar(assigns) do
    percentage = min(assigns.percentage || 0, 100)
    assigns = assign(assigns, :clamped, percentage)

    ~H"""
    <div class="w-full bg-surface-container-high rounded-full h-2.5">
      <div
        class={[
          "h-2.5 rounded-full transition-all duration-500",
          bar_color(@clamped)
        ]}
        style={"width: #{@clamped}%"}
      >
      </div>
    </div>
    """
  end

  defp usage_bar_inline(assigns) do
    percentage = if assigns.total > 0, do: round(assigns.used / assigns.total * 100), else: 0
    assigns = assign(assigns, :percentage, min(percentage, 100))

    ~H"""
    <div class="w-20 bg-surface-container-high rounded-full h-1.5">
      <div
        class={["h-1.5 rounded-full", bar_color(@percentage)]}
        style={"width: #{@percentage}%"}
      >
      </div>
    </div>
    """
  end

  # --- Helpers ---

  defp limit_label("TOKENS_LIMIT"), do: dgettext("admin", "Token Quota")
  defp limit_label("TIME_LIMIT"), do: dgettext("admin", "MCP Tool Calls")
  defp limit_label(other), do: other

  defp unit_label(3), do: dgettext("admin", "hours")
  defp unit_label(5), do: dgettext("admin", "month")
  defp unit_label(_), do: ""

  defp percentage_variant(p) when p >= 90, do: "error"
  defp percentage_variant(p) when p >= 70, do: "warning"
  defp percentage_variant(_), do: "success"

  defp bar_color(p) when p >= 90, do: "bg-error"
  defp bar_color(p) when p >= 70, do: "bg-warning"
  defp bar_color(_), do: "bg-success"

  defp claude_code_usage_windows(payload) when is_map(payload) do
    @claude_code_windows
    |> Enum.flat_map(fn key ->
      label = claude_code_window_label(key)

      case map_value(payload, key) do
        %{} = window ->
          utilization = normalize_percentage(map_value(window, "utilization"))

          if is_integer(utilization) do
            [%{label: label, utilization: utilization, resets_at: map_value(window, "resets_at")}]
          else
            []
          end

        _ ->
          []
      end
    end)
  end

  defp claude_code_usage_windows(_), do: []

  defp claude_code_window_label("five_hour"), do: dgettext("admin", "5-hour")
  defp claude_code_window_label("seven_day"), do: dgettext("admin", "7-day")
  defp claude_code_window_label("seven_day_opus"), do: dgettext("admin", "7-day Opus")
  defp claude_code_window_label("seven_day_sonnet"), do: dgettext("admin", "7-day Sonnet")
  defp claude_code_window_label("seven_day_omelette"), do: dgettext("admin", "7-day Omelette")
  defp claude_code_window_label("seven_day_cowork"), do: dgettext("admin", "7-day Cowork")

  defp claude_code_window_label("seven_day_oauth_apps"),
    do: dgettext("admin", "7-day OAuth Apps")

  defp claude_code_window_label("cinder_cove"), do: dgettext("admin", "Cinder Cove")
  defp claude_code_window_label("iguana_necktie"), do: dgettext("admin", "Iguana Necktie")

  defp claude_code_window_label("omelette_promotional"),
    do: dgettext("admin", "Omelette Promotional")

  defp claude_code_window_label("tangelo"), do: dgettext("admin", "Tangelo")

  defp claude_code_extra_usage(payload) when is_map(payload) do
    case map_value(payload, "extra_usage") do
      %{} = extra_usage ->
        %{
          enabled: map_value(extra_usage, "is_enabled") == true,
          currency: map_value(extra_usage, "currency"),
          disabled_reason: map_value(extra_usage, "disabled_reason"),
          monthly_limit: map_value(extra_usage, "monthly_limit"),
          used_credits: map_value(extra_usage, "used_credits"),
          utilization: normalize_percentage(map_value(extra_usage, "utilization"))
        }

      _ ->
        nil
    end
  end

  defp claude_code_extra_usage(_), do: nil

  defp openai_codex_limits(limits) when is_map(limits) do
    limits
    |> Map.values()
    |> Enum.filter(&is_map/1)
    |> Enum.sort_by(fn limit ->
      case map_value(limit, "limit_id") do
        "codex" -> "0"
        id when is_binary(id) -> "1:#{id}"
        _ -> "2"
      end
    end)
  end

  defp openai_codex_limits(_), do: []

  defp google_antigravity_credits(credits) when is_list(credits) do
    credits = Enum.filter(credits, &is_map/1)

    {model_credits, supplied_groups} =
      Enum.split_with(credits, &google_antigravity_model_credit?/1)

    grouped =
      model_credits
      |> Enum.filter(&(google_antigravity_model_group(&1) != :unsupported))
      |> Enum.group_by(&google_antigravity_model_group/1)

    fallback_groups =
      for group <- [:gemini, :claude_gpt_oss, :argon],
          Map.has_key?(grouped, group),
          not Enum.any?(supplied_groups, &(google_antigravity_supplied_group(&1) == group)) do
        google_antigravity_group_credit(group, Map.fetch!(grouped, group))
      end

    Enum.sort_by(supplied_groups ++ fallback_groups, &google_antigravity_credit_sort_key/1)
  end

  defp google_antigravity_credits(_), do: []

  defp google_antigravity_credit_sort_key(credit) do
    case map_value(credit, "id") do
      "gemini-models" -> "0"
      "claude-gpt-oss-models" -> "1"
      "claude-and-gpt-models" -> "1"
      "gemini-4-argon" -> "2"
      "prompt" -> "0"
      "flow" -> "1"
      "flex" -> "2"
      id when is_binary(id) -> "3:#{id}"
      _ -> "4"
    end
  end

  defp google_antigravity_model_credit?(credit) do
    id = map_value(credit, "id")
    has_sub_buckets = is_list(map_value(credit, "buckets")) and map_value(credit, "buckets") != []

    not has_sub_buckets and id not in ["prompt", "flow", "flex"] and
      (map_value(credit, "label") in ["Requests", "Wtus"] or
         (google_antigravity_model_group(credit) != :unsupported and
            is_nil(map_value(credit, "description"))))
  end

  defp google_antigravity_supplied_group(credit) do
    case map_value(credit, "id") do
      "gemini-models" -> :gemini
      id when id in ["claude-gpt-oss-models", "claude-and-gpt-models"] -> :claude_gpt_oss
      _ -> google_antigravity_model_group(credit)
    end
  end

  defp google_antigravity_model_group(credit) do
    id =
      credit
      |> map_value("id")
      |> to_string()
      |> String.downcase()

    id = String.replace(id, "_", "-")

    cond do
      String.starts_with?(id, "gemini-") and String.contains?(id, "argon") -> :argon
      google_antigravity_gemini_model?(id) -> :gemini
      google_antigravity_claude_gpt_oss_model?(id) -> :claude_gpt_oss
      true -> :unsupported
    end
  end

  defp google_antigravity_gemini_model?(id) do
    String.starts_with?(id, "gemini-3.5-flash") or
      String.starts_with?(id, "gemini-3.1-pro") or
      String.starts_with?(id, "gemini-3.6-flash") or
      String.starts_with?(id, "gemini-3.7-flash") or
      String.starts_with?(id, "gemini-3.8-flash")
  end

  defp google_antigravity_claude_gpt_oss_model?(id) do
    String.contains?(id, "claude-opus-4-6") or
      String.contains?(id, "claude-sonnet-4-6") or
      String.contains?(id, "gpt-oss-120b")
  end

  defp google_antigravity_group_credit(group, credits) do
    {id, label, description} =
      case group do
        :gemini ->
          {"gemini-models", dgettext("admin", "Gemini Models"),
           dgettext("admin", "Gemini Flash and Gemini Pro quota usage")}

        :claude_gpt_oss ->
          {"claude-gpt-oss-models", dgettext("admin", "Claude / GPT-OSS Models"),
           dgettext("admin", "Claude Sonnet/Opus and GPT-OSS quota usage")}

        :argon ->
          {"gemini-4-argon", dgettext("admin", "Gemini 4 Argon"),
           dgettext("admin", "Separate Gemini 4 Argon quota usage")}
      end

    most_constrained =
      Enum.min_by(credits, &(google_quota_remaining_percent(&1) || 101))

    %{
      id: id,
      label: label,
      description: description,
      remaining_fraction: map_value(most_constrained, "remaining_fraction"),
      used_percent: map_value(most_constrained, "used_percent"),
      reset_time: map_value(most_constrained, "reset_time")
    }
  end

  defp google_quota_remaining_percent(window) do
    remaining = map_value(window, "remaining_fraction")
    used = map_value(window, "used_percent")

    cond do
      is_number(remaining) and remaining >= 0 and remaining <= 1 ->
        remaining * 100 / 1

      is_number(used) and used >= 0 and used <= 100 ->
        (100 - used) / 1

      true ->
        nil
    end
  end

  defp google_quota_refresh_in(reset_time) when is_binary(reset_time) do
    with {:ok, datetime, _offset} <- DateTime.from_iso8601(reset_time),
         seconds when seconds > 0 <- DateTime.diff(datetime, DateTime.utc_now()) do
      "#{div(seconds, 3600)}h #{div(rem(seconds, 3600), 60)}m"
    else
      _ -> nil
    end
  end

  defp google_quota_refresh_in(_), do: nil

  defp google_antigravity_links(links) when is_map(links) do
    [
      {dgettext("admin", "Credits"), map_value(links, "credits")},
      {dgettext("admin", "Activity"), map_value(links, "activity")}
    ]
    |> Enum.filter(fn {_label, url} -> is_binary(url) and url != "" end)
  end

  defp google_antigravity_links(_), do: []

  defp openai_codex_limit_title(limit) do
    name = map_value(limit, "limit_name")
    id = map_value(limit, "limit_id")

    cond do
      is_binary(name) and name != "" -> name
      id == "codex" -> "Codex"
      is_binary(id) -> id
      true -> dgettext("admin", "Usage")
    end
  end

  defp openai_codex_used_percent(%{} = window), do: map_value(window, "used_percent")
  defp openai_codex_used_percent(_), do: nil

  defp format_plan_type(nil), do: dgettext("admin", "Unknown")

  defp format_plan_type(plan_type) when is_binary(plan_type) do
    plan_type
    |> String.replace("_", " ")
    |> String.split(" ", trim: true)
    |> Enum.map_join(" ", fn
      word when word in ["ai", "Ai", "AI"] -> "AI"
      word -> String.capitalize(word)
    end)
  end

  defp format_plan_type(plan_type), do: to_string(plan_type)

  defp map_value(map, key) when is_map(map) and is_binary(key) do
    if Map.has_key?(map, key) do
      Map.get(map, key)
    else
      atom_key = String.to_existing_atom(key)
      if Map.has_key?(map, atom_key), do: Map.get(map, atom_key)
    end
  rescue
    ArgumentError -> nil
  end

  defp normalize_percentage(value) when is_integer(value), do: value |> max(0) |> min(100)

  defp normalize_percentage(value) when is_float(value),
    do: value |> round() |> max(0) |> min(100)

  defp normalize_percentage(value) when is_binary(value) do
    case Float.parse(value) do
      {parsed, ""} -> normalize_percentage(parsed)
      _ -> nil
    end
  end

  defp normalize_percentage(_), do: nil

  defp format_reset_at(nil), do: ""

  defp format_reset_at(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> format_reset_at(datetime)
      {:error, _reason} -> value
    end
  end

  defp format_reset_at(datetime) do
    assigns = %{datetime: datetime}

    ~H"""
    <.local_time datetime={@datetime} format="short" />
    """
  end

  defp format_used_percent(nil), do: dgettext("admin", "unknown")
  defp format_used_percent(value) when is_integer(value), do: "#{value}%"

  defp format_used_percent(value) when is_float(value) do
    rounded = Float.round(value, 1)

    if rounded == trunc(rounded) do
      "#{trunc(rounded)}%"
    else
      "#{rounded}%"
    end
  end

  defp format_used_percent(value), do: "#{value}%"

  defp format_window_minutes(nil), do: dgettext("admin", "Window not reported")

  defp format_window_minutes(minutes) when is_number(minutes) do
    minutes = round(minutes)

    cond do
      minutes < 60 ->
        "#{minutes}m"

      minutes < 1440 and rem(minutes, 60) == 0 ->
        "#{div(minutes, 60)}h"

      minutes < 1440 ->
        "#{div(minutes, 60)}h #{rem(minutes, 60)}m"

      rem(minutes, 1440) == 0 ->
        "#{div(minutes, 1440)}d"

      true ->
        days = div(minutes, 1440)
        hours = div(rem(minutes, 1440), 60)
        "#{days}d #{hours}h"
    end
  end

  defp format_unix_reset_at(nil), do: dgettext("admin", "No reset")

  defp format_unix_reset_at(value) when is_integer(value) do
    dt = DateTime.from_unix!(value)
    assigns = %{dt: dt}

    ~H"""
    <.local_time datetime={@dt} format="short" />
    """
  end

  defp format_unix_reset_at(value) when is_float(value) do
    value
    |> trunc()
    |> format_unix_reset_at()
  end

  defp format_unix_reset_at(_), do: dgettext("admin", "No reset")

  defp format_openai_codex_credits(%{} = credits) do
    cond do
      map_value(credits, "unlimited") == true ->
        dgettext("admin", "Unlimited")

      balance = map_value(credits, "balance") ->
        to_string(balance)

      map_value(credits, "has_credits") == false ->
        dgettext("admin", "None")

      true ->
        dgettext("admin", "Not reported")
    end
  end

  defp format_openai_codex_credits(_), do: dgettext("admin", "Not reported")

  defp format_credit(nil, _currency), do: dgettext("admin", "Not set")
  defp format_credit(value, nil), do: to_string(value)
  defp format_credit(value, currency), do: "#{value} #{currency}"

  defp format_error(:not_found), do: dgettext("errors", "Credential not found")
  defp format_error(:decryption_failed), do: dgettext("errors", "Failed to decrypt credential")
  defp format_error(:provider_not_supported), do: dgettext("errors", "Provider not yet supported")

  defp format_error(:missing_access_token),
    do: dgettext("errors", "OAuth access token is missing")

  defp format_error(:missing_chatgpt_account_id),
    do: dgettext("errors", "OpenAI Codex account ID is missing")

  defp format_error(:invalid_usage_response),
    do: dgettext("errors", "Usage response was not recognized")

  defp format_error(:unauthorized),
    do: dgettext("errors", "OAuth token was rejected; reconnect is required")

  defp format_error({:invalid_credential_kind, kind, expected}),
    do:
      dgettext("errors", "Credential kind %{kind} is not %{expected}",
        kind: kind,
        expected: expected
      )

  defp format_error({:invalid_credential_auth_type, auth_type, expected}),
    do:
      dgettext("errors", "Credential auth type %{auth_type} is not %{expected}",
        auth_type: auth_type,
        expected: expected
      )

  defp format_error({:api_error, status, _}),
    do: dgettext("errors", "API returned %{status}", status: status)

  defp format_error({:refresh_failed, status}),
    do: dgettext("errors", "OAuth refresh returned %{status}", status: status)

  defp format_error({:refresh_error, %Backplane.HTTPClient.Error{reason: :nxdomain}}),
    do:
      dgettext(
        "errors",
        "OAuth refresh host could not be resolved; check DNS or proxy settings"
      )

  defp format_error({:refresh_error, %Backplane.HTTPClient.Error{reason: reason}}),
    do: dgettext("errors", "OAuth refresh request failed: %{reason}", reason: inspect(reason))

  defp format_error({:refresh_error, reason}),
    do: dgettext("errors", "OAuth refresh request failed: %{reason}", reason: inspect(reason))

  defp format_error({:rate_limited, nil}),
    do: dgettext("errors", "Usage endpoint is rate limited")

  defp format_error({:rate_limited, seconds}),
    do: dgettext("errors", "Usage endpoint is rate limited for %{seconds}s", seconds: seconds)

  defp format_error({:request_failed, reason}),
    do: dgettext("errors", "Request failed: %{reason}", reason: inspect(reason))

  defp format_error(other), do: inspect(other)

  defp remaining_usage(assigns) do
    ~H"""
    <div :if={is_number(@percent)} data-grid-value={@percent} class="flex flex-wrap items-center gap-2">
      <.usage_bar_inline used={100 - @percent} total={100} />
      <span class="text-xs font-medium">{dgettext("admin", "%{percent}% remaining", percent: @percent)}</span>
    </div>
    <span :if={is_nil(@percent)}>—</span>
    """
  end

  defp remaining_time(assigns) do
    ~H"""
    <span :if={@ms} data-grid-value={@ms} class="text-xs font-medium text-info">
      {dgettext("admin", "%{duration} left", duration: format_duration(@ms))}
    </span>
    <span :if={is_nil(@ms)}>—</span>
    """
  end

  defp format_duration(ms) when is_integer(ms) do
    total_seconds = div(ms, 1000)

    cond do
      total_seconds <= 0 ->
        "0s"

      total_seconds < 60 ->
        "#{total_seconds}s"

      total_seconds < 3600 ->
        minutes = div(total_seconds, 60)
        seconds = rem(total_seconds, 60)
        "#{minutes}m #{seconds}s"

      total_seconds < 86400 ->
        hours = div(total_seconds, 3600)
        minutes = div(rem(total_seconds, 3600), 60)
        "#{hours}h #{minutes}m"

      true ->
        days = div(total_seconds, 86400)
        hours = div(rem(total_seconds, 86400), 3600)
        "#{days}d #{hours}h"
    end
  end
end
