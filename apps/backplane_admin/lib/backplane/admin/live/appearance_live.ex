defmodule Backplane.Admin.AppearanceLive do
  use Backplane.Admin, :live_view

  alias Backplane.Admin.Layouts

  @impl true
  def mount(_params, _session, socket) do
    {:ok, assign(socket, Layouts.system_config_page(:appearance))}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.system_config current_path={@current_path} title={@page_title}>
      <p class="text-sm text-on-surface-variant">
        {dgettext("admin", "Choose system theme preference: automatic, light, or dark.")}
      </p>
      <div
        id="appearance-theme-switcher"
        class="segment-control"
        role="radiogroup"
        aria-label={dgettext("admin", "Theme preference")}
        phx-hook="ThemeSegmentControl"
      >
        <button
          type="button"
          role="radio"
          aria-checked="false"
          class="segment-item"
          data-theme-value="default"
        >
          <.dm_bsi name="display" class="segment-icon" />
          <span>{dgettext("admin", "Auto")}</span>
        </button>
        <button
          type="button"
          role="radio"
          aria-checked="false"
          class="segment-item"
          data-theme-value="sunshine"
        >
          <.dm_bsi name="sun" class="segment-icon" />
          <span>{dgettext("admin", "Light")}</span>
        </button>
        <button
          type="button"
          role="radio"
          aria-checked="false"
          class="segment-item"
          data-theme-value="moonlight"
        >
          <.dm_bsi name="moon" class="segment-icon" />
          <span>{dgettext("admin", "Dark")}</span>
        </button>
      </div>
    </Layouts.system_config>
    """
  end
end
