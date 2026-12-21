defmodule Backplane.Admin.MarketplacePreview do
  @moduledoc false
  use Backplane.Admin, :html
  require Logger

  @doc "Record the committed operation without serializing source options, credentials or targets."
  def record(preview) do
    {action, type, ids} = audit_scope(preview.action)
    target_id = if length(ids) == 1, do: hd(ids)

    with {:ok, event} <- Backplane.Admin.Audit.record(action, type, target_id) do
      Logger.info("Marketplace operation committed",
        audit_id: event.id,
        actor: event.actor,
        operation: event.action,
        target_type: event.target_type,
        target_count: length(ids),
        target_ids: Enum.take(ids, 20),
        marketplace_count: length(preview.markets),
        marketplaces: Enum.take(preview.markets, 20),
        changes: Enum.frequencies_by(preview.changes, & &1.kind),
        assignments: length(preview.assignments)
      )

      {:ok, event}
    end
  end

  defp audit_scope({:selection, id, _, _}),
    do: {"marketplace.publish", "plugin_marketplace", [id]}

  defp audit_scope({:plugins, ids, true}), do: {"plugin.enable", "plugin", List.wrap(ids)}
  defp audit_scope({:plugins, ids, false}), do: {"plugin.disable", "plugin", List.wrap(ids)}

  defp audit_scope({:delete_source, source}),
    do: {"plugin_source.delete", "plugin_source", [source.id]}

  defp audit_scope({:source, source, %{enabled: false}}),
    do: {"plugin_source.disable", "plugin_source", [source.id]}

  defp audit_scope({:source, source, %{enabled: true}}),
    do: {"plugin_source.enable", "plugin_source", [source.id]}

  defp audit_scope({:source, source, _}),
    do: {"plugin_source.update", "plugin_source", [source.id]}

  attr(:preview, :map, required: true)
  attr(:id, :string, default: "marketplace-impact")

  def impact(assigns) do
    {retained, eligible} = Enum.split_with(assigns.preview.pins, &(&1.state == :disabled))
    assigns = assign(assigns, retained: retained, eligible: eligible)

    ~H"""
    <section id={@id} aria-labelledby={@id <> "-title"} class="min-w-0 space-y-3 rounded-lg border border-outline-variant p-4 text-sm">
      <h2 id={@id <> "-title"} class="font-semibold">{dgettext("admin", "Marketplace preview")}</h2>
      <p :if={@preview.markets == []}>{dgettext("admin", "No marketplace pins are affected.")}</p>
      <p :if={@preview.markets != []} class="break-all">{Enum.join(@preview.markets, ", ")}</p>
      <p :if={@preview.changes == [] && @preview.markets != []}>{dgettext("admin", "No change to the active releases.")}</p>
      <ul :if={@preview.changes != []} class="max-h-64 space-y-2 overflow-y-auto" tabindex="0">
        <li :for={change <- @preview.changes} class="break-all">
          <.dm_badge size="sm" variant="neutral">{change_label(change.kind)}</.dm_badge>
          <strong>{change.slug} / {change.name}</strong>
          <span :if={change.before}>{release_label(change.before)}</span>
          <span :if={change.before && change.after}> → </span>
          <span :if={change.after}>{release_label(change.after)}</span>
        </li>
      </ul>
      <p :if={@eligible == [] && elem(@preview.action, 0) == :selection}>
        {dgettext("admin", "Publishing will leave this marketplace empty.")}
      </p>
      <details :if={@eligible != []} id={@id <> "-pins"}>
        <summary class="cursor-pointer font-medium">{dgettext("admin", "Active and standby releases (%{count})", count: length(@eligible))}</summary>
        <p class="mt-2 text-on-surface-variant">
          {dgettext("admin", "For each release name, the lowest priority number wins. Local plugins win ties, followed by plugin identity.")}
        </p>
        <ul class="max-h-64 space-y-1 overflow-y-auto" tabindex="0">
          <li :for={pin <- @eligible} class="break-all">
            <strong>{if pin.state == :active, do: dgettext("admin", "Active"), else: dgettext("admin", "Standby")}</strong>
            {pin.slug} / {pin.name} · {release_label(pin)} · {pin.identity} · {dgettext("admin", "Priority %{priority}", priority: pin.priority)}
            <span :if={!pin.published_at}> · {dgettext("admin", "Unpublished globally")}</span>
          </li>
        </ul>
      </details>
      <details :if={@retained != []} id={@id <> "-retained"}>
        <summary class="cursor-pointer font-medium">{dgettext("admin", "Disabled pins retained (%{count})", count: length(@retained))}</summary>
        <ul class="max-h-64 overflow-y-auto" tabindex="0">
          <li :for={pin <- @retained} class="break-all">
            {pin.slug} / {pin.name} · {release_label(pin)} ·
            {if pin.source_enabled, do: dgettext("admin", "Plugin disabled"), else: dgettext("admin", "Source disabled")}
          </li>
        </ul>
      </details>
      <details :if={@preview.assignments != []} id={@id <> "-assignments"}>
        <summary class="cursor-pointer font-medium">{dgettext("admin", "Recorded assignments (%{count})", count: length(@preview.assignments))}</summary>
        <p>{dgettext("admin", "These targets have assignments. Local copies and actual usage may differ.")}</p>
        <ul class="max-h-64 overflow-y-auto" tabindex="0">
          <li :for={item <- @preview.assignments} class="break-all">{item.target} · {item.desired_release_id} · #{item.generation} · {if item.enabled, do: dgettext("admin", "Enabled"), else: dgettext("admin", "Disabled")}</li>
        </ul>
      </details>
    </section>
    """
  end

  defp change_label(:added), do: dgettext("admin", "Added")
  defp change_label(:removed), do: dgettext("admin", "Removed")
  defp change_label(:source_changed), do: dgettext("admin", "Source switch")
  defp change_label(:version_changed), do: dgettext("admin", "Version change")
  defp change_label(:mode_changed), do: dgettext("admin", "Update policy change")

  def release_label(pin) do
    version = pin.version || dgettext("admin", "Unversioned")

    policy =
      if pin.follow_latest,
        do: dgettext("admin", "Latest (automatic)"),
        else: dgettext("admin", "Fixed")

    "#{pin.source} · #{version} · #{String.slice(pin.digest, 0, 12)} · #{policy}"
  end
end
