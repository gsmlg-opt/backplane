defmodule Backplane.Admin.HostSkillSelectionComponent do
  use Backplane.Admin, :live_component

  import Backplane.Admin.Components.Pagination

  alias Backplane.Skills
  alias Backplane.Skills.HostSkillSelection

  @per_page 25

  @impl true
  def update(%{host: host} = assigns, socket) do
    socket = assign(socket, assigns)

    if Map.has_key?(socket.assigns, :selection) do
      {:ok, socket}
    else
      selection = HostSkillSelection.settings(host)
      tags = Enum.map(Skills.list_tags(), & &1.tag)
      categories = Enum.map(Skills.list_categories(), & &1.category)

      {:ok,
       socket
       |> assign(
         selection: selection,
         tag_options: Enum.uniq(tags ++ selection["tags"]),
         category_options: Enum.uniq(categories ++ selection["categories"]),
         page: 1,
         query: "",
         notice: nil
       )
       |> load()}
    end
  end

  @impl true
  def handle_event("change", %{"selection" => params}, socket) do
    {:noreply, assign(socket, selection: apply_fields(socket, params), notice: nil)}
  end

  def handle_event("save", %{"selection" => params}, socket) do
    case HostSkillSelection.put(socket.assigns.host, apply_fields(socket, params)) do
      {:ok, host} ->
        Backplane.Admin.Audit.record("host_agent.skills.update", "host_agent", host.id)

        {:noreply,
         assign(socket,
           host: host,
           selection: HostSkillSelection.settings(host),
           notice:
             {:success,
              dgettext("admin", "Skill selection saved. The host will apply it on its next sync.")}
         )}

      {:error, _reason} ->
        {:noreply,
         assign(socket, :notice, {:error, dgettext("errors", "Unable to save skill selection.")})}
    end
  end

  def handle_event("filter", %{"query" => query}, socket) do
    {:noreply, socket |> assign(query: query, page: 1) |> load()}
  end

  def handle_event("page", %{"page" => page}, socket) when is_binary(page) do
    case Integer.parse(page) do
      {page, ""} when page > 0 and page <= socket.assigns.pages ->
        {:noreply, socket |> assign(:page, page) |> load()}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event(
        "toggle",
        %{"id" => id},
        %{assigns: %{selection: %{"mode" => "selected"} = selection}} = socket
      ) do
    case Enum.find(socket.assigns.skills, &(&1.id == id)) do
      nil ->
        {:noreply, socket}

      skill ->
        {:noreply,
         assign(socket, selection: HostSkillSelection.toggle(selection, skill), notice: nil)}
    end
  end

  def handle_event("toggle", _params, socket), do: {:noreply, socket}

  defp apply_fields(socket, %{"mode" => "all"}),
    do: Map.put(socket.assigns.selection, "mode", "all")

  defp apply_fields(socket, %{"mode" => "selected"} = params) do
    selection = Map.put(socket.assigns.selection, "mode", "selected")

    if Map.has_key?(params, "groups") do
      selection
      |> Map.put(
        "tags",
        Enum.filter(socket.assigns.tag_options, &(&1 in List.wrap(params["tags"])))
      )
      |> Map.put(
        "categories",
        Enum.filter(socket.assigns.category_options, &(&1 in List.wrap(params["categories"])))
      )
    else
      selection
    end
  end

  defp apply_fields(socket, _params), do: socket.assigns.selection

  defp load(socket) do
    %{host: host, query: query, page: page} = socket.assigns
    %{skills: skills, total: total} = HostSkillSelection.catalog(host, query, page, @per_page)
    assign(socket, skills: skills, pages: max(1, ceil(total / @per_page)))
  end

  @impl true
  def render(assigns) do
    ~H"""
    <section id={@id} class="space-y-4">
      <h2 class="text-xl font-semibold">{dgettext("admin", "Skill deployment")}</h2>
      <p class="text-sm text-on-surface-variant">
        {dgettext("admin", "The host installs matching skills on its next sync. The default directory is")}
        <code>~/.agents/skills</code>.
      </p>
      <ul :if={is_list(@targets) and @targets != []} class="space-y-1 text-sm">
        <li :for={target <- @targets} :if={target["enabled"] != false} class="wrap-anywhere">
          {target["name"]} <code>{target["path"]}</code>
        </li>
      </ul>
      <p :if={@targets == []} class="text-sm text-warning">{dgettext("admin", "This host has no configured skill targets.")}</p>
      <p :if={@notice} role="status" class={if elem(@notice, 0) == :error, do: "text-error", else: "text-success"}>{elem(@notice, 1)}</p>

      <.form for={%{}} id="host-skill-selection" phx-target={@myself} phx-change="change" phx-submit="save" class="space-y-4">
        <.dm_select
          id="host-skill-mode"
          name="selection[mode]"
          label={dgettext("admin", "Deploy skills")}
          value={@selection["mode"]}
          options={[
            {"all", dgettext("admin", "All skills")},
            {"selected", dgettext("admin", "Selected skills")}
          ]}
        />
        <div :if={@selection["mode"] == "selected"} class="grid gap-4 sm:grid-cols-2">
          <input type="hidden" name="selection[groups]" value="true" />
          <.groups label={dgettext("admin", "Tags")} field="tags" options={@tag_options} selected={@selection["tags"]} />
          <.groups label={dgettext("admin", "Categories")} field="categories" options={@category_options} selected={@selection["categories"]} />
        </div>
        <.dm_btn type="submit" variant="primary" phx-disable-with={dgettext("common", "Saving...")}>
          {dgettext("admin", "Save skill selection")}
        </.dm_btn>
      </.form>

      <div :if={@selection["mode"] == "selected"} class="space-y-3">
        <.form for={%{}} id="host-skill-search" phx-target={@myself} phx-change="filter">
          <.dm_input name="query" type="search" phx-debounce="200" label={dgettext("admin", "Search skills")} value={@query} />
        </.form>
        <div class="overflow-x-auto" role="region" aria-label={dgettext("admin", "Available skills")} tabindex="0">
          <.dm_table id="host-skill-catalog" data={@skills} class="w-full" compact hover>
            <:col :let={skill} label={dgettext("admin", "Deploy")} class="w-px">
              <input
                type="checkbox"
                class="checkbox checkbox-sm"
                aria-label={dgettext("admin", "Deploy %{skill}", skill: skill.name)}
                checked={HostSkillSelection.selected?(@selection, skill)}
                phx-target={@myself}
                phx-click="toggle"
                phx-value-id={skill.id}
              />
            </:col>
            <:col :let={skill} label={dgettext("admin", "Skill")} class="min-w-36 wrap-anywhere">{skill.name}</:col>
            <:col :let={skill} label={dgettext("admin", "Tags")}>
              <div class="flex flex-wrap gap-1">
                <.dm_badge :for={tag <- skill.tags || []} variant="neutral" outline size="sm" class="h-auto wrap-anywhere">{tag}</.dm_badge>
              </div>
            </:col>
            <:col :let={skill} label={dgettext("admin", "Category")} class="wrap-anywhere">{skill.category}</:col>
          </.dm_table>
          <p :if={@skills == []}>{dgettext("admin", "No skills found.")}</p>
        </div>
        <.pagination id="host-skill-pagination" page={@page} pages={@pages} target={@myself} />
      </div>
    </section>
    """
  end

  defp groups(assigns) do
    ~H"""
    <fieldset class="min-w-0 rounded-md border border-outline-variant p-3">
      <legend class="px-1 font-medium">{@label}</legend>
      <div class="max-h-48 space-y-2 overflow-y-auto">
        <label :for={option <- @options} class="flex items-center gap-2 text-sm wrap-anywhere">
          <input type="checkbox" class="checkbox checkbox-sm shrink-0" name={"selection[#{@field}][]"} value={option} checked={option in @selected} />
          {option}
        </label>
      </div>
    </fieldset>
    """
  end
end
