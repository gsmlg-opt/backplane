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
      <.dm_settings_list>
        <.dm_settings_section id="appearance-display" title={dgettext("admin", "Display")} heading_level={3}>
          <.dm_settings_tile
            title={dgettext("admin", "Theme preference")}
            description={dgettext("admin", "Choose system theme preference: automatic, light, or dark.")}
          >
            <.dm_segment_control
              id="appearance-theme-switcher"
              label={dgettext("admin", "Theme preference")}
              phx-hook="ThemeSegmentControl"
            >
              <:item active rest={%{"data-theme-value" => "default"}}>
                <.dm_icon name="ui:theme-auto" class="segment-icon" />
                <span>{dgettext("admin", "Auto")}</span>
              </:item>
              <:item rest={%{"data-theme-value" => "sunshine"}}>
                <.dm_icon name="ui:sun" class="segment-icon" />
                <span>{dgettext("admin", "Light")}</span>
              </:item>
              <:item rest={%{"data-theme-value" => "moonlight"}}>
                <.dm_icon name="ui:moon" class="segment-icon" />
                <span>{dgettext("admin", "Dark")}</span>
              </:item>
            </.dm_segment_control>
          </.dm_settings_tile>
        </.dm_settings_section>
      </.dm_settings_list>
    </Layouts.system_config>
    """
  end
end
