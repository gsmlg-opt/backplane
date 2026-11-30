defmodule Backplane.Admin.HostSkillSelectionComponent do
  use Backplane.Admin, :live_component

  import Backplane.Admin.Components.Pagination

  alias Backplane.Skills
  alias Backplane.Skills.HostSkillSelection

  @per_page 25

  @impl true
  def update(assigns, socket) do
    directories = get_in(assigns.inventory, ["directories"]) || []
    readable = Enum.filter(directories, &(&1["status"] == "available"))
    reported_paths = MapSet.new(directories, & &1["path"])

    active_paths =
      get_in(assigns.inventory, ["active_directories"]) ||
        List.wrap(get_in(assigns.inventory, ["active_directory"]))

    installed =
      for directory <- readable,
          skill <- directory["skills"],
          into: MapSet.new(),
          do: skill["name"]

    complete? =
      readable != [] and assigns.inventory["truncated"] == false and
        Enum.all?(active_paths, &MapSet.member?(reported_paths, &1)) and
        not Enum.any?(directories, &(&1["status"] == "unavailable"))

    {:ok,
     socket
     |> assign(assigns)
     |> assign(installed_slugs: installed, inventory_complete?: complete?)
     |> assign_new(:selection, fn -> nil end)
     |> assign_new(:notice, fn -> nil end)}
  end

  @impl true
  def handle_event("configure", _params, socket) do
    selection = HostSkillSelection.settings(socket.assigns.host)
    directories = selection["directories"]

    {:noreply,
     socket
     |> assign(
       selection: selection,
       directory_options: directory_options(socket.assigns),
       directory_rows:
         Enum.with_index(directories, fn path, index -> {Integer.to_string(index), path} end),
       next_directory_id: length(directories),
       tag_options: Enum.uniq(Enum.map(Skills.list_tags(), & &1.tag) ++ selection["tags"]),
       category_options:
         Enum.uniq(Enum.map(Skills.list_categories(), & &1.category) ++ selection["categories"]),
       page: 1,
       page_size: @per_page,
       query: "",
       form_error: nil,
       notice: nil
     )
     |> load()}
  end

  def handle_event("cancel", _params, socket), do: {:noreply, assign(socket, :selection, nil)}

  def handle_event(event, _params, %{assigns: %{selection: nil}} = socket)
      when event in ~w(change save filter page toggle add-directory remove-directory),
      do: {:noreply, socket}

  def handle_event("change", %{"selection" => params}, socket) do
    {:noreply, socket |> apply_form(params) |> assign(:form_error, nil)}
  end

  def handle_event("add-directory", _params, socket) do
    id = socket.assigns.next_directory_id

    {:noreply,
     assign(socket,
       directory_rows: socket.assigns.directory_rows ++ [{Integer.to_string(id), ""}],
       next_directory_id: id + 1,
       form_error: nil
     )}
  end

  def handle_event("remove-directory", %{"id" => id}, socket) do
    rows = List.keydelete(socket.assigns.directory_rows, id, 0)
    {:noreply, assign(socket, directory_rows: rows, form_error: nil)}
  end

  def handle_event("save", %{"selection" => params}, socket) do
    socket = apply_form(socket, params)
    directories = Enum.map(socket.assigns.directory_rows, &elem(&1, 1))
    selection = Map.put(socket.assigns.selection, "directories", directories)

    case HostSkillSelection.put(socket.assigns.host, selection) do
      {:ok, host} ->
        Backplane.Admin.Audit.record("host_agent.skills.update", "host_agent", host.id)

        {:noreply,
         assign(socket,
           host: host,
           selection: nil,
           notice:
             dgettext("admin", "Skill selection saved. The host will apply it on its next sync.")
         )}

      {:error, :invalid_directory} ->
        {:noreply,
         assign(
           socket,
           :form_error,
           dgettext(
             "errors",
             "Unable to save deployment directories. Use an absolute path or a path starting with ~/ for each directory."
           )
         )}

      {:error, _reason} ->
        {:noreply,
         assign(socket, :form_error, dgettext("errors", "Unable to save skill selection."))}
    end
  end

  def handle_event("filter", %{"query" => query}, socket) do
    {:noreply, socket |> assign(query: query, page: 1) |> load()}
  end

  def handle_event("page", %{"page_size" => value}, socket) do
    current_size = socket.assigns.page_size

    case page_size(value, current_size) do
      ^current_size -> {:noreply, socket}
      size -> {:noreply, socket |> assign(page: 1, page_size: size) |> load()}
    end
  end

  def handle_event("page", %{"current" => page}, socket) when is_binary(page) do
    case Integer.parse(page) do
      {page, ""} when page > 0 and page <= socket.assigns.pages ->
        {:noreply, socket |> assign(:page, page) |> load()}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("page", _params, socket), do: {:noreply, socket}

  def handle_event(
        "toggle",
        %{"id" => id},
        %{assigns: %{selection: %{"mode" => "selected"} = selection}} = socket
      ) do
    case Enum.find(socket.assigns.skills, &(&1.id == id)) do
      nil ->
        {:noreply, socket}

      skill ->
        {:noreply, assign(socket, selection: HostSkillSelection.toggle(selection, skill))}
    end
  end

  def handle_event("toggle", _params, socket), do: {:noreply, socket}

  defp apply_form(socket, params) do
    paths = params["directories"] || %{}

    rows =
      for {id, path} <- socket.assigns.directory_rows do
        {id, Map.get(paths, id, path)}
      end

    assign(socket, selection: apply_fields(socket, params), directory_rows: rows)
  end

  defp directory_options(assigns) do
    default = HostSkillSelection.default_directory()

    local =
      for %{"path" => path} = target <- assigns.targets || [],
          is_binary(path) and target["enabled"] != false,
          do: path

    discovered =
      for %{"path" => path, "status" => "available"} <-
            get_in(assigns.inventory, ["directories"]) || [],
          do: path

    Enum.uniq([default | local ++ discovered])
  end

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
    %{host: host, query: query, page: page, page_size: page_size} = socket.assigns
    %{skills: skills, total: total} = HostSkillSelection.catalog(host, query, page, page_size)
    last_page = pages(total, page_size)

    if page > last_page,
      do: load(assign(socket, :page, last_page)),
      else: assign(socket, skills: skills, pages: last_page, total: total)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id}>
      <section id="host-skill-inventory" class="space-y-3" aria-labelledby="host-skill-inventory-heading">
        <div class="flex flex-wrap items-center justify-between gap-3">
          <h2 id="host-skill-inventory-heading" class="text-xl font-semibold">{dgettext("admin", "Installed on this host")}</h2>
          <.dm_btn id="configure-host-skills" type="button" variant="primary" aria-haspopup="dialog"
            phx-click={JS.push("configure", target: @myself) |> JS.push_focus()}>
            <.dm_mdi name="cog-outline" class="size-4" aria-hidden="true" />
            {dgettext("admin", "Configure deployment")}
          </.dm_btn>
        </div>
        <.dm_alert :if={@notice} variant="success" role="status" compact>{@notice}</.dm_alert>
        <.live_component
          module={Backplane.Admin.HostSkillInventoryComponent}
          id={"installed-skills-#{@host.id}"}
          host={@host}
          inventory={@inventory}
          online={@online}
          inventory_stale={@inventory_stale}
          actions_supported={@actions_supported}
          controls_supported={@controls_supported}
        />
      </section>

      <.dm_modal
        :if={@selection}
        id="host-skill-deployment-modal"
        size="xl"
        phx-hook="OpenAIServiceModal"
        phx-remove={JS.dispatch("click", to: "#host-skill-deployment-modal .dialog-close") |> JS.pop_focus()}
        close_label={dgettext("common", "Close")}
      >
        <:title>{dgettext("admin", "Skill deployment")}</:title>
        <:body class="space-y-4">
          <p class="text-sm text-on-surface-variant">
            {dgettext("admin", "The host applies the saved selection and directories on its next sync.")}
          </p>
          <.form for={%{}} id="host-skill-selection" phx-target={@myself} phx-change="change" phx-submit="save" class="space-y-4">
            <.dm_alert :if={@form_error} variant="error" role="alert" compact>{@form_error}</.dm_alert>
            <.dm_select
              id="host-skill-mode"
              name="selection[mode]"
              label={dgettext("admin", "Deploy skills")}
              autofocus
              value={@selection["mode"]}
              options={[
                {"all", dgettext("admin", "All skills")},
                {"selected", dgettext("admin", "Selected skills")}
              ]}
            />
            <fieldset class="min-w-0 space-y-2">
              <legend class="font-medium">{dgettext("admin", "Deployment directories")}</legend>
              <p id="host-skill-directory-hint" class="text-sm text-on-surface-variant">
                {dgettext("admin", "Use an absolute path or a path starting with ~/.")}
              </p>
              <div :for={{id, path} <- @directory_rows} :key={id} id={"host-skill-directory-row-#{id}"} class="flex items-center gap-2">
                <.dm_input id={"host-skill-directory-#{id}"} name={"selection[directories][#{id}]"}
                  label={dgettext("admin", "Directory path")} label_class="sr-only" class="min-w-0 flex-1"
                  value={path} list="host-skill-directory-options" aria-describedby="host-skill-directory-hint" required />
                <.dm_tooltip :let={attrs} content={dgettext("admin", "Remove directory")} position="top">
                  <.dm_btn {attrs} id={"remove-host-skill-directory-#{id}"} type="button" variant="outline" size="sm" shape="circle"
                    aria-label={dgettext("admin", "Remove directory %{path}", path: path)}
                    phx-target={@myself} phx-click="remove-directory" phx-value-id={id}>
                    <.dm_mdi name="minus" class="size-4" aria-hidden="true" />
                  </.dm_btn>
                </.dm_tooltip>
              </div>
              <datalist id="host-skill-directory-options">
                <option :for={path <- @directory_options} value={path} />
              </datalist>
              <p :if={@directory_rows == []} class="text-sm text-on-surface-variant">{dgettext("admin", "No deployment directories.")}</p>
              <.dm_btn id="add-host-skill-directory" type="button" variant="outline" size="sm" phx-target={@myself} phx-click="add-directory">
                <.dm_mdi name="plus" class="size-4" aria-hidden="true" />
                {dgettext("admin", "Add directory")}
              </.dm_btn>
            </fieldset>
            <div :if={@selection["mode"] == "selected"} class="grid gap-4 sm:grid-cols-2">
              <input type="hidden" name="selection[groups]" value="true" />
              <.groups label={dgettext("admin", "Tags")} field="tags" options={@tag_options} selected={@selection["tags"]} />
              <.groups label={dgettext("admin", "Categories")} field="categories" options={@category_options} selected={@selection["categories"]} />
            </div>
          </.form>

          <div class="space-y-3">
            <p :if={@inventory && @inventory_stale} class="text-sm text-warning">
              {dgettext("admin", "Showing the last reported inventory.")}
            </p>
            <div class="overflow-x-auto" role="region" aria-label={dgettext("admin", "Available skills")} tabindex="0">
              <.admin_data_grid id="host-skill-catalog" data={@skills} class="w-full" compact hover pagination={false} keyword_field="query" filter_event="filter" filter_target={@myself} filter_values={%{"query" => @query}}>
                <:col :if={@selection["mode"] == "selected"} :let={skill} label={dgettext("admin", "Deploy")} class="w-px">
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
                <:col :let={skill} label={dgettext("admin", "Skill")} class="min-w-36 wrap-anywhere">
                  {skill.name}
                  <Backplane.Admin.SkillComponents.manual_only_badge :if={Map.get(skill, :disable_model_invocation) == true} />
                </:col>
                <:col :let={skill} label={dgettext("admin", "On this host")}>
                  <%= cond do %>
                    <% MapSet.member?(@installed_slugs, skill.slug) -> %>{dgettext("admin", "Present")}
                    <% @inventory_complete? -> %>{dgettext("admin", "Not found")}
                    <% true -> %>{dgettext("admin", "Unknown")}
                  <% end %>
                </:col>
                <:col :let={skill} label={dgettext("admin", "Tags")}>
                  <div class="flex flex-wrap gap-1">
                    <.dm_badge :for={tag <- skill.tags || []} variant="neutral" outline size="sm" class="h-auto wrap-anywhere">{tag}</.dm_badge>
                  </div>
                </:col>
                <:col :let={skill} label={dgettext("admin", "Category")} class="wrap-anywhere">{skill.category}</:col>
              </.admin_data_grid>
              <p :if={@skills == []}>{dgettext("admin", "No skills found.")}</p>
            </div>
            <.pagination id="host-skill-pagination" page={@page} page_size={@page_size} total={@total} target={@myself} />
          </div>
        </:body>
        <:footer>
          <.dm_btn type="button" variant="ghost" phx-target={@myself} phx-click="cancel">{dgettext("common", "Cancel")}</.dm_btn>
          <.dm_btn type="submit" form="host-skill-selection" variant="primary" phx-disable-with={dgettext("common", "Saving...")}>
            {dgettext("common", "Save")}
          </.dm_btn>
        </:footer>
      </.dm_modal>
    </div>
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
