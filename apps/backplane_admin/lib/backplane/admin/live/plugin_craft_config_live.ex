defmodule Backplane.Admin.PluginCraftConfigLive do
  @moduledoc "Create a local plugin or prepare a candidate from one of its immutable packages."
  use Backplane.Admin, :live_view
  import Ecto.Query
  import Backplane.Admin.Components.Pagination, only: [pagination: 1]
  alias Backplane.Admin.PluginTablePage
  alias Backplane.PluginProtocol.Manifest
  alias Backplane.Plugins
  alias Backplane.Plugins.{Builds, Craft, Plugin}

  @impl true
  def mount(params, _session, socket) do
    draft =
      if socket.assigns.live_action == :new_version,
        do: Craft.draft(params["id"], params["release_id"], params["build_id"]),
        else: {:ok, nil}

    case draft do
      {:ok, draft} ->
        skills = skill_choices(draft)
        fields = draft_fields(draft, skills)

        {:ok,
         socket
         |> assign(
           current_path: "/plugins/craft",
           draft: draft,
           plugin_id: params["id"],
           bases: if(draft, do: Builds.bases(draft.plugin.id), else: []),
           comparison: nil,
           mode: :compose,
           error: nil,
           compose_form: to_form(fields, as: :compose),
           skills: skills,
           choices: Map.new(skills, &{&1.id, &1}),
           paging: PluginTablePage.page(skills),
           mcp_options: mcp_options(draft)
         )
         |> allow_upload(:archive,
           auto_upload: true,
           accept: :any,
           max_entries: 1,
           max_file_size: 50_000_000
         )}

      {:error, :ambiguous_build} ->
        {:ok,
         assign(socket,
           current_path: "/plugins/craft",
           draft: nil,
           mode: :choose_base,
           bases: Builds.bases(params["id"]),
           plugin_id: params["id"]
         )}

      {:error, :not_found} ->
        raise Ecto.NoResultsError, queryable: Plugin

      {:error, _} ->
        {:ok,
         socket
         |> put_flash(:error, dgettext("errors", "This plugin has no editable local version."))
         |> redirect(to: ~p"/plugins/craft")}
    end
  end

  defp draft_fields(nil, _), do: %{"skill_ids" => [], "upgrades" => [], "mcp_endpoints" => []}

  defp draft_fields(draft, skills) do
    %{
      "name" => draft.plugin.name,
      "description" => draft.manifest["description"],
      "version" => draft.manifest["version"],
      "skill_ids" => for(skill <- skills, skill.pinned, do: skill.id),
      "upgrades" => [],
      "mcp_endpoints" => Enum.map(draft.mcp_endpoints, &endpoint_value/1)
    }
  end

  defp base_key(%{release_id: release_id, build_id: id}), do: id || release_id
  defp base_key(nil), do: ""

  defp base_options(rows) do
    Enum.map(rows, fn row ->
      version = row.version || dgettext("admin", "Unversioned")
      build = row.build_id || dgettext("admin", "Historical package")
      {base_key(row), "#{version} · #{row.release_id} · #{build}"}
    end)
  end

  defp endpoint_value(""), do: "__main__"
  defp endpoint_value(name), do: name

  defp skill_choices(draft) do
    current =
      Backplane.Repo.all(
        from s in Backplane.Skills.Skill,
          join: r in Backplane.Skills.Revision,
          on: r.skill_id == s.id and r.revision == s.current_revision,
          where: s.enabled,
          select: {s.id, s.name, s.slug, r.revision}
      )
      |> Map.new(fn {id, name, slug, revision} ->
        pin = %{"skill_id" => id, "revision" => revision, "name" => slug}
        {id, %{id: id, name: name, slug: slug, pinned: false, pin: pin, available: revision}}
      end)

    existing = if draft, do: draft.skills, else: []
    mounts = Enum.group_by(existing, & &1["skill_id"])

    # One operation per package path, even for aliases of a single source.
    pinned =
      for pin <- existing do
        id = pin["skill_id"]
        key = if length(mounts[id]) == 1, do: id, else: "mount:" <> pin["name"]
        source = Map.get(current, id)

        %{
          id: key,
          name: if(source, do: source.name, else: pin["name"]),
          slug: pin["name"],
          pinned: true,
          pin: pin,
          available: source && source.available
        }
      end

    (pinned ++ Map.values(Map.drop(current, Map.keys(mounts))))
    |> Enum.sort_by(&{String.downcase(&1.name), &1.id})
  end

  defp skill_page(skills, query, request) do
    term = String.downcase(String.trim(query || ""))

    matches =
      Enum.filter(skills, &String.contains?(String.downcase(&1.name <> " " <> &1.slug), term))

    PluginTablePage.page(matches, request)
  end

  defp mcp_options(draft) do
    available =
      Enum.map(Plugins.mcp_options(), fn {label, name} -> {endpoint_value(name), label} end)

    pinned =
      for name <- if(draft, do: draft.mcp_endpoints, else: []), name != "", do: {name, name}

    Enum.uniq_by(available ++ pinned, &elem(&1, 0))
  end

  @impl true
  def handle_event(
        "plugin-mode",
        %{"mode" => mode},
        %{assigns: %{draft: nil, bases: []}} = socket
      )
      when mode in ["compose", "upload"] do
    {:noreply,
     assign(socket, mode: if(mode == "compose", do: :compose, else: :upload), error: nil)}
  end

  def handle_event("choose-base", %{"base" => key}, socket) do
    case Enum.find(socket.assigns.bases, &(base_key(&1) == key)) do
      nil ->
        {:noreply, socket}

      row ->
        params =
          Map.take(row, [:release_id, :build_id])
          |> Map.reject(fn {_, value} -> is_nil(value) end)

        {:noreply,
         push_navigate(socket,
           to: ~p"/plugins/craft/#{socket.assigns.plugin_id}/versions/new?#{params}"
         )}
    end
  end

  def handle_event("skill-page", %{"refresh" => "true"}, socket) do
    fields = socket.assigns.compose_form.params
    current = Map.new(skill_choices(socket.assigns.draft), &{&1.id, &1})
    previous = socket.assigns.choices
    # Keep explicit target revisions through refresh, including when the source
    # disappears. Saving re-resolves them and reports unavailable revisions.
    frozen =
      for id <- fields["skill_ids"],
          id in fields["upgrades"] or not previous[id].pinned,
          into: %{},
          do: {id, previous[id]}

    choices = Map.merge(current, frozen)
    skills = Enum.sort_by(Map.values(choices), &{String.downcase(&1.name), &1.id})

    {:noreply,
     assign(socket,
       skills: skills,
       choices: choices,
       paging: skill_page(skills, fields["skill_query"], socket.assigns.paging)
     )}
  end

  def handle_event("skill-page", params, socket) do
    request = PluginTablePage.request(socket.assigns.paging, params)

    paging =
      skill_page(socket.assigns.skills, socket.assigns.compose_form[:skill_query].value, request)

    {:noreply, assign(socket, :paging, paging)}
  end

  def handle_event("change-compose", %{"compose" => fields}, socket) do
    {:noreply, update_compose_form(socket, fields)}
  end

  def handle_event("compose", %{"compose" => fields}, %{assigns: %{mode: :compose}} = socket) do
    socket = update_compose_form(socket, fields)

    finish(
      socket,
      compose(socket.assigns, :save),
      dgettext("admin", "Plugin candidate composed from fixed skill revisions")
    )
  end

  def handle_event("compare", _, %{assigns: %{draft: %{}}} = socket) do
    case compose(socket.assigns, :preview) do
      {:ok, comparison} -> {:noreply, assign(socket, comparison: comparison, error: nil)}
      {:error, reason} -> {:noreply, assign(socket, comparison: nil, error: form_error(reason))}
    end
  end

  def handle_event("change-upload", _, socket), do: {:noreply, assign(socket, error: nil)}

  def handle_event("cancel-upload", %{"ref" => ref}, socket),
    do: {:noreply, socket |> cancel_upload(:archive, ref) |> assign(error: nil)}

  def handle_event(
        "upload",
        _params,
        %{assigns: %{draft: nil, mode: :upload}} = socket
      ) do
    result =
      case uploaded_entries(socket, :archive) do
        {[_entry], []} ->
          [result] =
            consume_uploaded_entries(socket, :archive, fn %{path: path}, _ ->
              with {:ok, bytes} <- File.read(path),
                   {:ok, release} <- Craft.import_archive(bytes, "local") do
                {:ok, {:ok, release}}
              else
                error -> {:postpone, error}
              end
            end)

          result

        _ ->
          {:error, :invalid_archive}
      end

    finish(socket, result, dgettext("admin", "Plugin candidate imported"))
  end

  defp compose(%{draft: draft, compose_form: form, choices: choices, error: error}, action) do
    fields = form.params

    with nil <- error,
         {:ok, manifest} when is_map(manifest) <- manifest(fields, draft),
         {:ok, custom} when is_map(custom) or is_nil(custom) <- custom_mcp(fields["mcp"]) do
      pins =
        for id <- fields["skill_ids"] do
          row = Map.fetch!(choices, id)
          if id in fields["upgrades"], do: %{row.pin | "revision" => row.available}, else: row.pin
        end

      names = Enum.map(fields["mcp_endpoints"], &if(&1 == "__main__", do: "", else: &1))

      attrs = %{
        api_base_url: Backplane.WebOrigins.api_base_url(),
        build_id: draft && draft.build_id
      }

      attrs = if custom, do: Map.put(attrs, :mcp, custom), else: attrs

      cond do
        is_nil(draft) ->
          Craft.create(manifest, pins, names, attrs)

        action == :preview ->
          Craft.preview(draft.plugin.id, draft.release_id, manifest, pins, names, attrs)

        true ->
          Craft.revise(draft.plugin.id, draft.release_id, manifest, pins, names, attrs)
      end
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  defp update_compose_form(socket, fields) do
    ids = Map.get(fields, "skill_ids", [])
    endpoints = Map.get(fields, "mcp_endpoints", [])
    query = Map.get(fields, "skill_query", "")
    upgrades = Map.get(fields, "upgrades", [])

    if is_binary(query) and is_list(ids) and is_list(endpoints) and
         Enum.all?(ids, &Map.has_key?(socket.assigns.choices, &1)) and is_list(upgrades) and
         Enum.all?(upgrades, &upgradable?(socket.assigns.choices[&1])) and
         matching_snapshot?(fields, ids, upgrades, socket.assigns) do
      fields =
        fields
        |> Map.take(~w(name version description manifest mcp skill_query))
        |> Map.merge(%{
          "skill_ids" => Enum.uniq(ids),
          "mcp_endpoints" => Enum.uniq(endpoints),
          "upgrades" => Enum.filter(upgrades, &(&1 in ids))
        })

      paging =
        if query == (socket.assigns.compose_form[:skill_query].value || ""),
          do: socket.assigns.paging,
          else: skill_page(socket.assigns.skills, query, %{socket.assigns.paging | page: 1})

      assign(socket,
        compose_form: to_form(fields, as: :compose),
        paging: paging,
        error: nil,
        comparison: nil
      )
    else
      assign(socket, error: form_error(:invalid_configuration))
    end
  end

  # LiveView form recovery after a reconnect must not silently bind a checked
  # box to a newly published revision or a different base package.
  defp matching_snapshot?(fields, ids, upgrades, assigns) do
    draft = assigns.draft
    targets = Map.get(fields, "targets", %{})

    base_matches =
      is_nil(draft) or
        (fields["base_release"] == draft.release_id and
           fields["base_build"] == (draft.build_id || ""))

    base_matches and is_map(targets) and
      Enum.all?(ids, fn id ->
        choice = assigns.choices[id]
        (choice.pinned and id not in upgrades) or targets[target_key(id)] == choice.available
      end)
  end

  defp target_key(id), do: Base.url_encode64(id, padding: false)

  defp upgradable?(%{pinned: true, available: revision, pin: pin}),
    do: is_binary(revision) and revision != pin["revision"]

  defp upgradable?(_), do: false

  defp manifest(%{"manifest" => json}, _) when is_binary(json) and json != "",
    do: Formata.JSON.decode(json)

  defp manifest(fields, draft) do
    base = if draft, do: draft.manifest, else: %{"$schema" => Manifest.schema()}

    attrs =
      fields
      |> Map.take(~w(name description version))
      |> Map.reject(fn {key, value} -> value in ["", nil] and not Map.has_key?(base, key) end)

    manifest = Map.merge(base, attrs)

    {:ok,
     if(manifest["version"] in [nil, ""], do: Map.delete(manifest, "version"), else: manifest)}
  end

  defp custom_mcp(value) when value in [nil, ""], do: {:ok, nil}
  defp custom_mcp(value) when is_binary(value), do: Formata.JSON.decode(value)
  defp custom_mcp(_), do: {:error, :invalid_mcp_config}

  defp finish(socket, {:ok, _}, message) do
    {:noreply, socket |> put_flash(:info, message) |> push_navigate(to: ~p"/plugins/craft")}
  end

  defp finish(socket, {:error, reason}, _message) do
    error =
      if socket.assigns.mode == :upload and reason != :plugin_exists,
        do: dgettext("errors", "Select a complete valid plugin archive"),
        else: form_error(reason)

    {:noreply, assign(socket, error: error)}
  end

  defp form_error(:plugin_exists),
    do: dgettext("errors", "This plugin already exists. Create a new version from Craft.")

  defp form_error(:component_collision),
    do: dgettext("errors", "Two components use the same package path or MCP server name.")

  defp form_error(:revision_unavailable),
    do:
      dgettext(
        "errors",
        "The selected revision is unavailable. Keep the bundled copy or remove the selection."
      )

  defp form_error(_),
    do: dgettext("errors", "Check the plugin name, selected skill revisions and MCP endpoints")

  defp upload_error(:too_large), do: dgettext("errors", "The archive exceeds 50 MB")
  defp upload_error(:too_many_files), do: dgettext("errors", "Select one archive")
  defp upload_error(_), do: dgettext("errors", "The selected archive could not be uploaded")

  defp heading(_, :choose_base), do: dgettext("admin", "Choose a base build")
  defp heading(nil, _), do: dgettext("admin", "Add plugin")
  defp heading(draft, _), do: dgettext("admin", "New version of %{name}", name: draft.plugin.name)

  @impl true
  def render(assigns) do
    ~H"""
    <div id="plugin-craft-config" class="w-full min-w-0 space-y-6">
      <header>
        <h1 class="break-words text-3xl font-bold">{heading(@draft, @mode)}</h1>
        <p class="text-sm text-on-surface-variant">{if @bases != [], do: dgettext("admin", "Choose the starting package and build. Changing the base resets the form."), else: dgettext("admin", "Combine skill revisions and MCP endpoints, or import a complete plugin archive.")}</p>
        <p :if={@bases != []} class="text-sm text-on-surface-variant">{dgettext("admin", "Marketplaces that follow the latest version will offer a new candidate immediately.")}</p>
      </header>
      <.form :if={@bases != []} for={%{}} id="craft-base-form" phx-change="choose-base" phx-submit="choose-base" class="min-w-0">
        <.dm_select id="craft-base" name="base" value={base_key(@draft)} label={dgettext("admin", "Base version, release and build")} options={base_options(@bases)} prompt={if is_nil(@draft), do: dgettext("admin", "Choose a build")} select_class="w-full min-w-0 max-w-full" />
        <p :if={@mode == :choose_base} role="status" class="text-sm">{dgettext("admin", "Multiple builds share this package. Select one to review its inputs.")}</p>
      </.form>
      <div :if={@bases == []} class="flex flex-wrap gap-2">
        <.dm_btn id="compose-plugin-mode" type="button" aria-pressed={to_string(@mode == :compose)} variant={if @mode == :compose, do: "outline", else: "ghost"} phx-click="plugin-mode" phx-value-mode="compose">{dgettext("admin", "Compose plugin")}</.dm_btn>
        <.dm_btn id="import-plugin-mode" type="button" aria-pressed={to_string(@mode == :upload)} variant={if @mode == :upload, do: "outline", else: "ghost"} phx-click="plugin-mode" phx-value-mode="upload">{dgettext("admin", "Import archive")}</.dm_btn>
      </div>
      <div :if={@mode == :compose} class="space-y-4">
        <.form for={@compose_form} id="plugin-compose-form" phx-change="change-compose" phx-submit="compose" class="grid grid-cols-1 gap-4 md:grid-cols-2">
          <input :if={@draft} type="hidden" name="compose[base_release]" value={@draft.release_id} />
          <input :if={@draft} type="hidden" name="compose[base_build]" value={@draft.build_id || ""} />
          <input :for={id <- Enum.uniq(@compose_form[:skill_ids].value ++ Enum.map(@paging.rows, & &1.id))} type="hidden" name={"compose[targets][#{target_key(id)}]"} value={@choices[id].available} />
          <.dm_input field={@compose_form[:name]} label={dgettext("common", "Name")} placeholder="my-plugin" readonly={@draft != nil} autofocus />
          <.dm_input field={@compose_form[:description]} label={dgettext("common", "Description")} />
          <.dm_input field={@compose_form[:version]} label={dgettext("admin", "Version (optional)")} placeholder="1.0.0" />
        </.form>
        <div class="grid min-w-0 grid-cols-1 items-start gap-6 md:grid-cols-2">
          <fieldset id="plugin-skill-revisions" class="min-w-0 space-y-2">
            <legend class="font-semibold">{dgettext("navigation", "Skills")}</legend>
            <.dm_input field={@compose_form[:skill_query]} id="craft-skill-search" type="search" label={dgettext("admin", "Search skills")} autocomplete="off" {%{form: "plugin-compose-form"}} />
            <p :if={@draft} class="text-sm text-on-surface-variant">{dgettext("admin", "Keep selected skills at their pinned revision, choose Update to replace a copy, or uncheck a skill to remove it.")}</p>
            <p id="craft-skill-count" role="status" class="text-sm">{dgettext("admin", "%{count} selected", count: length(@compose_form[:skill_ids].value))}</p>
            <p :if={@paging.rows == []} class="text-sm text-on-surface-variant">{if @skills == [], do: dgettext("admin", "No skill revisions available."), else: dgettext("admin", "No skills match your search.")}</p>
            <input :for={id <- @compose_form[:skill_ids].value -- Enum.map(@paging.rows, & &1.id)} type="hidden" name="compose[skill_ids][]" value={id} form="plugin-compose-form" />
            <input :for={id <- @compose_form[:upgrades].value -- Enum.map(@paging.rows, & &1.id)} type="hidden" name="compose[upgrades][]" value={id} form="plugin-compose-form" />
            <ul :if={@paging.rows != []} class="max-h-60 overflow-y-auto rounded-md border border-outline-variant divide-y divide-outline-variant">
              <li :for={skill <- @paging.rows} class="px-3 py-2">
                <.dm_checkbox id={"craft-skill-" <> Base.url_encode64(skill.id, padding: false)} name="compose[skill_ids][]" value={skill.id} label={skill.name} label_class="min-w-0 break-words" hidden_input={false} checked={skill.id in @compose_form[:skill_ids].value} {%{form: "plugin-compose-form"}} />
                <div class="break-all font-mono text-xs text-on-surface-variant">skills/{skill.slug} · {skill.pin["skill_id"]}</div>
                <div class="break-all text-xs">{if skill.pinned, do: dgettext("admin", "Pinned"), else: dgettext("admin", "Current")} · <code>{skill.pin["revision"]}</code></div>
                <p :if={skill.pinned && is_nil(skill.available)} class="text-xs text-on-surface-variant">{dgettext("admin", "Source unavailable. The bundled copy can be kept.")}</p>
                <.dm_checkbox :if={upgradable?(skill)} id={"craft-upgrade-" <> Base.url_encode64(skill.id, padding: false)} name="compose[upgrades][]" value={skill.id} label={dgettext("admin", "Update to %{revision}", revision: skill.available)} label_class="min-w-0 break-all text-xs" hidden_input={false} checked={skill.id in @compose_form[:upgrades].value} disabled={skill.id not in @compose_form[:skill_ids].value} {%{form: "plugin-compose-form"}} />
              </li>
            </ul>
            <.pagination id="craft-skill-pagination" selected_count={length(@compose_form[:skill_ids].value)} page={@paging.page} page_size={@paging.page_size} total={@paging.total} event="skill-page" />
          </fieldset>
          <fieldset id="plugin-mcp-endpoints" class="min-w-0 space-y-2">
            <legend class="font-semibold">{dgettext("admin", "Backplane MCP endpoints")}</legend>
            <ul class="max-h-60 overflow-y-auto rounded-md border border-outline-variant divide-y divide-outline-variant">
              <li :for={{value, label} <- @mcp_options} class="px-3 py-2">
                <.dm_checkbox id={"craft-mcp-#{value}"} name="compose[mcp_endpoints][]" value={value} label={label} label_class="min-w-0 break-words" hidden_input={false} checked={value in @compose_form[:mcp_endpoints].value} {%{form: "plugin-compose-form"}} />
              </li>
            </ul>
          </fieldset>
        </div>
        <details>
          <summary class="cursor-pointer text-sm">{dgettext("admin", "Advanced configuration")}</summary>
          <.dm_textarea field={@compose_form[:manifest]} id="plugin-compose-manifest" label={dgettext("admin", "Plugin manifest JSON (optional)")} helper={dgettext("admin", "A supplied manifest overrides the name, description and version above.")} rows={8} {%{form: "plugin-compose-form"}} />
          <.dm_textarea field={@compose_form[:mcp]} id="plugin-compose-mcp" label={dgettext("admin", "Additional MCP declarations (JSON, optional)")} helper={if @draft && @draft.mcp, do: dgettext("admin", "Existing declarations are hidden. Leave blank to keep them or provide a complete replacement mcp.json."), else: dgettext("admin", "Use a standard mcp.json document with mcpServers. Server names must be unique across custom and hosted endpoints.")} rows={6} {%{form: "plugin-compose-form"}} />
        </details>
        <Backplane.Admin.Components.PluginBuilds.comparison :if={@comparison} comparison={@comparison} />
        <p :if={@error} id="plugin-form-error" role="alert" class="text-sm text-error">{@error}</p>
        <div class="flex flex-wrap gap-2">
          <.dm_tooltip :if={@draft} :let={tooltip} content={dgettext("admin", "Compare package with the selected base")} position="top">
            <.dm_btn {tooltip} id="craft-compare" type="button" variant="outline" phx-click="compare" phx-disable-with={dgettext("admin", "Comparing...")} aria-label={dgettext("admin", "Compare candidate package")}>{dgettext("admin", "Compare")}</.dm_btn>
          </.dm_tooltip>
          <.dm_btn type="submit" variant="primary" phx-disable-with={dgettext("common", "Saving...")} {%{form: "plugin-compose-form"}}>{dgettext("admin", "Create candidate")}</.dm_btn>
          <.dm_btn id="cancel-plugin-craft" type="button" variant="ghost" navigate={~p"/plugins/craft"}>{dgettext("common", "Cancel")}</.dm_btn>
        </div>
      </div>
      <.form :if={@mode == :upload} for={to_form(%{}, as: :upload)} id="plugin-upload-form" phx-submit="upload" phx-change="change-upload" class="space-y-4">
        <label for={@uploads.archive.ref} class="block space-y-2">
          <span class="block text-sm">{dgettext("admin", "Complete .tar.gz package (up to 50 MB)")}</span>
          <.live_file_input upload={@uploads.archive} class="block w-full text-sm" />
        </label>
        <div :for={entry <- @uploads.archive.entries} class="flex flex-wrap items-center gap-2 text-sm">
          <span class="break-all">{entry.client_name} · {entry.progress}%</span>
          <.dm_btn type="button" size="xs" variant="ghost" phx-click="cancel-upload" phx-value-ref={entry.ref} aria-label={dgettext("admin", "Remove %{name}", name: entry.client_name)}>{dgettext("common", "Remove")}</.dm_btn>
          <p :for={error <- upload_errors(@uploads.archive, entry)} role="alert" class="text-error">{upload_error(error)}</p>
        </div>
        <p :for={error <- upload_errors(@uploads.archive)} role="alert" class="text-sm text-error">{upload_error(error)}</p>
        <p :if={@error} id="plugin-form-error" role="alert" class="text-sm text-error">{@error}</p>
        <div class="flex flex-wrap gap-2">
          <.dm_btn type="submit" variant="primary" disabled={@uploads.archive.entries == [] or Enum.any?(@uploads.archive.entries, &(not &1.done?))} phx-disable-with={dgettext("admin", "Importing...")}>{dgettext("admin", "Import candidate")}</.dm_btn>
          <.dm_btn id="cancel-plugin-craft" type="button" variant="ghost" navigate={~p"/plugins/craft"}>{dgettext("common", "Cancel")}</.dm_btn>
        </div>
      </.form>
    </div>
    """
  end
end
