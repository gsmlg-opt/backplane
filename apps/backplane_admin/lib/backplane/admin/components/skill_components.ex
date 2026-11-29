defmodule Backplane.Admin.SkillComponents do
  @moduledoc false

  use Backplane.Admin, :html

  def manual_only_badge(assigns) do
    ~H"""
    <span class="inline-flex flex-wrap items-center gap-x-2 gap-y-1">
      <.dm_badge variant="info" size="sm" outline title="disable-model-invocation: true">
        {dgettext("admin", "Manual only")}
      </.dm_badge>
      <code class="text-xs text-on-surface-variant wrap-anywhere">disable-model-invocation: true</code>
    </span>
    """
  end
end
