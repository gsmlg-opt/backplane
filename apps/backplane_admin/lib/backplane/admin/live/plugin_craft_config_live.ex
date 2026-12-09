defmodule Backplane.Admin.PluginCraftConfigLive do
  @moduledoc "Create a local plugin or prepare a candidate from one of its immutable packages."
  use Backplane.Admin, :live_view
  import Ecto.Query
  import Backplane.Admin.Components.Pagination, only: [pagination: 1]
  alias Backplane.Admin.PluginTablePage
  alias Backplane.PluginProtocol.Manifest
  alias Backplane.Plugins
  alias Backplane.Plugins.{Craft, Plugin}

  @impl true
  def mount(params, _session, socket) do
    draft =
      if socket.assigns.live_action == :new_version,
        do: Craft.draft(params["id"]),
        else: {:ok, nil}

    case draft do
      {:ok, draft} ->
        fields = draft_fields(draft)
        skills = skill_choices(draft)

        {:ok,
         socket
         |> assign(
           current_path: "/plugins/craft",
           draft: draft,
           mode: :compose,
           error: nil,
           compose_form: to_form(fields, as: :compose),
           skills: skills,
           skill_pins: Map.new(skills, &{&1.id, &1.pins}),
           paging: PluginTablePage.page(skills),
           mcp_options: mcp_options(draft)
         )
         |> allow_upload(:archive,
           auto_upload: true,
           accept: :any,
           max_entries: 1,
           max_file_size: 50_000_000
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

  defp draft_fields(nil), do: %{"skill_ids" => [], "mcp_endpoints" => []}

  defp draft_fields(draft) do
    %{
      "name" => draft.plugin.name,
      "description" => draft.manifest["description"],
      "version" => draft.manifest["version"],
      "skill_ids" => Enum.map(draft.skills, & &1["skill_id"]) |> Enum.uniq(),
      "mcp_endpoints" => Enum.map(draft.mcp_endpoints, &endpoint_value/1),
      "mcp" =>
        if(is_map(draft.mcp), do: Formata.JSON.encode!(draft.mcp, pretty: true), else: draft.mcp)
    }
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
        {id, %{id: id, name: name, slug: slug, pins: [pin]}}
      end)

    # An existing candidate keeps its original bundles even if the service has
    # since published a different revision or removed the skill altogether.
    if(draft, do: draft.skills, else: [])
    |> Enum.group_by(& &1["skill_id"])
    |> Enum.reduce(current, fn {id, [pin | _] = pins}, choices ->
      fallback = %{id: id, name: pin["name"], slug: pin["name"], pins: pins}
      Map.update(choices, id, fallback, &%{&1 | pins: pins})
    end)
    |> Map.values()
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
  def handle_event("plugin-mode", %{"mode" => mode}, %{assigns: %{draft: nil}} = socket)
      when mode in ["compose", "upload"] do
    {:noreply,
     assign(socket, mode: if(mode == "compose", do: :compose, else: :upload), error: nil)}
  end

  def handle_event("skill-page", %{"refresh" => "true"}, socket) do
    skills = skill_choices(socket.assigns.draft)
    current_pins = Map.new(skills, &{&1.id, &1.pins})
    fields = socket.assigns.compose_form.params
    selected = Enum.filter(fields["skill_ids"], &Map.has_key?(current_pins, &1))

    # Keep the revisions chosen before refreshing the available skills.
    pins = Map.merge(current_pins, Map.take(socket.assigns.skill_pins, selected))

    {:noreply,
     assign(socket,
       skills: skills,
       skill_pins: pins,
       compose_form: to_form(Map.put(fields, "skill_ids", selected), as: :compose),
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
    draft = socket.assigns.draft
    fields = socket.assigns.compose_form.params

    with nil <- socket.assigns.error,
         {:ok, manifest} when is_map(manifest) <- manifest(fields, draft),
         {:ok, custom} when is_map(custom) or is_nil(custom) <- custom_mcp(fields["mcp"]) do
      pins = Enum.flat_map(fields["skill_ids"], &Map.fetch!(socket.assigns.skill_pins, &1))
      names = Enum.map(fields["mcp_endpoints"], &if(&1 == "__main__", do: "", else: &1))
      attrs = %{api_base_url: Backplane.WebOrigins.api_base_url(), mcp: custom}

      result =
        if draft,
          do: Craft.revise(draft.plugin.id, draft.release_id, manifest, pins, names, attrs),
          else: Craft.create(manifest, pins, names, attrs)

      finish(
        socket,
        result,
        dgettext("admin", "Plugin candidate composed from fixed skill revisions")
      )
    else
      _ -> {:noreply, assign(socket, error: form_error(:invalid_configuration))}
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

  defp update_compose_form(socket, fields) do
    ids = Map.get(fields, "skill_ids", [])
    endpoints = Map.get(fields, "mcp_endpoints", [])
    query = Map.get(fields, "skill_query", "")

    if is_binary(query) and is_list(ids) and is_list(endpoints) and
         Enum.all?(ids, &Map.has_key?(socket.assigns.skill_pins, &1)) do
      fields =
        fields
        |> Map.take(~w(name version description manifest mcp skill_query))
        |> Map.merge(%{"skill_ids" => Enum.uniq(ids), "mcp_endpoints" => Enum.uniq(endpoints)})

      paging =
        if query == (socket.assigns.compose_form[:skill_query].value || ""),
          do: socket.assigns.paging,
          else: skill_page(socket.assigns.skills, query, %{socket.assigns.paging | page: 1})

      assign(socket, compose_form: to_form(fields, as: :compose), paging: paging, error: nil)
    else
      assign(socket, error: form_error(:invalid_configuration))
    end
  end

  defp manifest(%{"manifest" => json}, _) when is_binary(json) and json != "",
    do: Formata.JSON.decode(json)

  defp manifest(fields, draft) do
    base = if draft, do: draft.manifest, else: %{"$schema" => Manifest.schema()}
    manifest = Map.merge(base, Map.take(fields, ~w(name description version)))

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

  defp form_error(_),
    do: dgettext("errors", "Check the plugin name, selected skill revisions and MCP endpoints")

  defp upload_error(:too_large), do: dgettext("errors", "The archive exceeds 50 MB")
  defp upload_error(:too_many_files), do: dgettext("errors", "Select one archive")
  defp upload_error(_), do: dgettext("errors", "The selected archive could not be uploaded")

  @impl true
  def render(assigns) do
    ~H"""
    <div id="plugin-craft-config" class="w-full min-w-0 space-y-6">
      <header>
        <h1 class="break-words text-3xl font-bold">{if @draft, do: dgettext("admin", "New version of %{name}", name: @draft.plugin.name), else: dgettext("admin", "Add plugin")}</h1>
        <p class="text-sm text-on-surface-variant">{if @draft, do: dgettext("admin", "Bundled files are retained in the new candidate."), else: dgettext("admin", "Combine skill revisions and MCP endpoints, or import a complete plugin archive.")}</p>
      </header>
      <div :if={is_nil(@draft)} class="flex flex-wrap gap-2">
        <.dm_btn id="compose-plugin-mode" type="button" aria-pressed={to_string(@mode == :compose)} variant={if @mode == :compose, do: "outline", else: "ghost"} phx-click="plugin-mode" phx-value-mode="compose">{dgettext("admin", "Compose plugin")}</.dm_btn>
        <.dm_btn id="import-plugin-mode" type="button" aria-pressed={to_string(@mode == :upload)} variant={if @mode == :upload, do: "outline", else: "ghost"} phx-click="plugin-mode" phx-value-mode="upload">{dgettext("admin", "Import archive")}</.dm_btn>
      </div>
      <div :if={@mode == :compose} class="space-y-4">
        <.form for={@compose_form} id="plugin-compose-form" phx-change="change-compose" phx-submit="compose" class="grid grid-cols-1 gap-4 md:grid-cols-2">
          <.dm_input field={@compose_form[:name]} label={dgettext("common", "Name")} placeholder="my-plugin" readonly={@draft != nil} autofocus />
          <.dm_input field={@compose_form[:description]} label={dgettext("common", "Description")} />
          <.dm_input field={@compose_form[:version]} label={dgettext("admin", "Version (optional)")} placeholder="1.0.0" />
        </.form>
        <div class="grid min-w-0 grid-cols-1 items-start gap-6 md:grid-cols-2">
          <fieldset id="plugin-skill-revisions" class="min-w-0 space-y-2">
            <legend class="font-semibold">{dgettext("navigation", "Skills")}</legend>
            <.dm_input field={@compose_form[:skill_query]} id="craft-skill-search" type="search" label={dgettext("admin", "Search skills")} autocomplete="off" {%{form: "plugin-compose-form"}} />
            <p id="craft-skill-count" role="status" class="text-sm">{dgettext("admin", "%{count} selected", count: length(@compose_form[:skill_ids].value))}</p>
            <p :if={@paging.rows == []} class="text-sm text-on-surface-variant">{if @skills == [], do: dgettext("admin", "No skill revisions available."), else: dgettext("admin", "No skills match your search.")}</p>
            <input :for={id <- @compose_form[:skill_ids].value -- Enum.map(@paging.rows, & &1.id)} type="hidden" name="compose[skill_ids][]" value={id} form="plugin-compose-form" />
            <ul :if={@paging.rows != []} class="max-h-60 overflow-y-auto rounded-md border border-outline-variant divide-y divide-outline-variant">
              <li :for={skill <- @paging.rows} class="px-3 py-2">
                <.dm_checkbox id={"craft-skill-" <> Base.url_encode64(skill.id, padding: false)} name="compose[skill_ids][]" value={skill.id} label={skill.name} label_class="min-w-0 break-words" hidden_input={false} checked={skill.id in @compose_form[:skill_ids].value} {%{form: "plugin-compose-form"}} />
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
          <.dm_textarea field={@compose_form[:mcp]} id="plugin-compose-mcp" label={dgettext("admin", "Additional MCP declarations (JSON, optional)")} helper={dgettext("admin", "Use a standard mcp.json document with mcpServers. Server names must be unique across custom and hosted endpoints.")} rows={6} {%{form: "plugin-compose-form"}} />
        </details>
        <p :if={@error} id="plugin-form-error" role="alert" class="text-sm text-error">{@error}</p>
        <div class="flex flex-wrap gap-2">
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
