defmodule Backplane.Admin.SkillComponents do
  @moduledoc false

  use Backplane.Admin, :html

  attr(:manual_only, :boolean, required: true)

  def invocation_policy(assigns) do
    ~H"""
    <.dm_badge :if={@manual_only} variant="info" size="sm" soft title="disable-model-invocation: true">
      {dgettext("admin", "Manual only")}
    </.dm_badge>
    <span :if={!@manual_only}>{dgettext("admin", "Allowed")}</span>
    """
  end

  def manual_only_badge(assigns) do
    ~H"""
    <span class="inline-flex flex-wrap items-center gap-x-2 gap-y-1">
      <.invocation_policy manual_only />
      <code class="text-xs text-on-surface-variant wrap-anywhere">disable-model-invocation: true</code>
    </span>
    """
  end
end
