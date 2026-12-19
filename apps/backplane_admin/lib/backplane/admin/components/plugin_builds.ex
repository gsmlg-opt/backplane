defmodule Backplane.Admin.Components.PluginBuilds do
  @moduledoc "Read-only composition evidence and review of the next local package."
  use Backplane.Admin, :html

  attr(:builds, :list, required: true)

  def composition(assigns) do
    ~H"""
    <section id="plugin-composition" class="min-w-0 space-y-3">
      <h2 class="font-semibold">{dgettext("admin", "Skill composition")}</h2>
      <p :if={@builds == []} class="text-sm text-on-surface-variant">
        {dgettext("admin", "Build history is unavailable for this version.")}
      </p>
      <details :for={build <- @builds} id={"plugin-build-#{build.id}"} open={length(@builds) == 1} class="min-w-0 space-y-2">
        <summary class="cursor-pointer break-all text-sm">
          {dgettext("admin", "Build %{build}", build: build.id)}
          <span :if={build.base_release_id}>{dgettext("admin", "from release %{release}", release: build.base_release_id)}</span>
        </summary>
        <p :if={build.inputs == []} class="text-sm">{dgettext("admin", "No packaged skills.")}</p>
        <.admin_data_grid :if={build.inputs != []} id={"build-inputs-#{build.id}"} data={build.inputs}>
          <:col :let={input} label={dgettext("admin", "Package path")} pin="left"><code>{input.path}</code></:col>
          <:col :let={input} label={dgettext("admin", "Evidence")}>{evidence(input)}</:col>
          <:col :let={input} label={dgettext("admin", "Skill ID")}><code>{input.skill_id || "—"}</code></:col>
          <:col :let={input} label={dgettext("admin", "Revision")}><code>{input.revision || "—"}</code></:col>
          <:col :let={input} label={dgettext("admin", "Input digest")}><code>{input.artifact_digest || "—"}</code></:col>
        </.admin_data_grid>
      </details>
    </section>
    """
  end

  defp evidence(%{kind: "bundled"}), do: dgettext("admin", "Found in package")
  defp evidence(%{kind: "unknown"}), do: dgettext("admin", "Unknown origin")
  defp evidence(%{evidence: "verified_history"}), do: dgettext("admin", "Verified historical pin")
  defp evidence(_), do: dgettext("admin", "Pinned revision")

  attr(:comparison, :map, required: true)

  def comparison(assigns) do
    ~H"""
    <section class="min-w-0 space-y-2" id="craft-comparison" aria-live="polite">
      <h2 class="font-semibold">{dgettext("admin", "Package changes")}</h2>
      <p :if={@comparison.total == 0} class="text-sm">{dgettext("admin", "No files changed.")}</p>
      <p :if={@comparison.omitted > 0} class="text-sm">{dgettext("admin", "%{count} additional files omitted from preview.", count: @comparison.omitted)}</p>
      <details :for={change <- @comparison.changes} class="min-w-0 break-all text-sm">
        <summary class="cursor-pointer">
          {label(change.action)} · {label(change.kind)} · <code>{change.path}</code>
          <code>{change.old_mode || "—"} → {change.new_mode || "—"}</code>
        </summary>
        <p :if={change.invocation}>{dgettext("admin", "Model invocation")} · {label(elem(change.invocation, 0))} → {label(elem(change.invocation, 1))}</p>
        <div class="break-all font-mono text-xs">SHA-256 · {change.old_digest || "—"} → {change.new_digest || "—"}</div>
        <p :if={change.text == :redacted}>{dgettext("admin", "Sensitive configuration hidden.")}</p>
        <p :if={change.text == :digest_only}>{dgettext("admin", "Binary or large file. Compare the digests above.")}</p>
        <pre :if={is_binary(change.text)} class="max-h-64 overflow-auto bg-surface-container p-2 text-on-surface text-xs">{change.text}</pre>
      </details>
    </section>
    """
  end

  defp label(:added), do: dgettext("admin", "Added")
  defp label(:removed), do: dgettext("admin", "Removed")
  defp label(:changed), do: dgettext("admin", "Changed")
  defp label(:manifest), do: dgettext("admin", "Manifest")
  defp label(:skill), do: dgettext("admin", "Skill")
  defp label(:script), do: dgettext("admin", "Script")
  defp label(:mcp), do: dgettext("admin", "MCP configuration")
  defp label(:configuration), do: dgettext("admin", "Configuration")
  defp label(:resource), do: dgettext("admin", "Resource")
  defp label(:manual), do: dgettext("admin", "Manual only")
  defp label(:automatic), do: dgettext("admin", "Allowed")
  defp label(:unknown), do: dgettext("admin", "Unknown")
  defp label(nil), do: "—"
end
