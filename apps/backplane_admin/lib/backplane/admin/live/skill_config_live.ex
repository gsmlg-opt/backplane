defmodule Backplane.Admin.SkillConfigLive do
  use Backplane.Admin, :live_view

  import Backplane.Admin.Components.Pagination

  alias Backplane.Admin.Components.GridQuery
  alias Backplane.Skills
  alias Backplane.Skills.{LoadingTags, SearchCategories, Skill}

  @page_size 20

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       current_path: "/skills/config",
       q: "",
       statuses: [],
       page: 1,
       page_size: @page_size,
       selected: MapSet.new(),
       changes: %{},
       loading_tag_options: nil,
       loading_tag_error: nil,
       search_categories: nil,
       category_errors: []
     )
     |> load()}
  end

  @impl true
  def handle_event("filter", %{"q" => q} = params, socket) do
    statuses = GridQuery.enum_values(params["status"])
    {:noreply, socket |> assign(q: q, statuses: statuses, page: 1) |> load()}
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

  def handle_event("toggle-selection", %{"id" => id}, %{assigns: %{loading_tags: nil}} = socket) do
    selected = socket.assigns.selected

    cond do
      MapSet.member?(selected, id) ->
        {:noreply, assign(socket, :selected, MapSet.delete(selected, id))}

      Enum.any?(socket.assigns.skills, &(&1.id == id)) ->
        {:noreply, assign(socket, :selected, MapSet.put(selected, id))}

      true ->
        {:noreply, socket}
    end
  end

  def handle_event("toggle-page-selection", _params, %{assigns: %{loading_tags: nil}} = socket) do
    page_ids = MapSet.new(socket.assigns.skills, & &1.id)
    selected = if socket.assigns.selected == page_ids, do: MapSet.new(), else: page_ids
    {:noreply, assign(socket, :selected, selected)}
  end

  def handle_event(
        "set-selected-loading",
        %{"always" => always},
        %{assigns: %{loading_tags: nil, selected: selected}} = socket
      )
      when always in ["true", "false"] do
    changes =
      Enum.reduce(socket.assigns.skills, socket.assigns.changes, fn skill, changes ->
        if MapSet.member?(selected, skill.id),
          do: put_selection(changes, skill.id, skill.always_return, always == "true"),
          else: changes
      end)

    {:noreply, assign(socket, :changes, changes)}
  end

  def handle_event("save", _, %{assigns: %{loading_tags: nil, changes: changes}} = socket)
      when map_size(changes) > 0 do
    {:ok, :saved} = Skills.set_always_return(changes)
    Backplane.Admin.Audit.record("skill.always_return_updated", "skill")

    {:noreply,
     socket
     |> assign(changes: %{}, selected: MapSet.new())
     |> put_flash(:info, dgettext("admin", "Skill configuration saved."))
     |> load()}
  end

  def handle_event(event, _params, socket)
      when event in ~w(toggle-selection toggle-page-selection set-selected-loading save),
      do: {:noreply, socket}

  def handle_event("edit_loading_tags", _params, socket) do
    selected = LoadingTags.get()
    available = Map.new(Skills.list_tags(), &{&1.tag, &1.count})
    options = Enum.sort(Enum.uniq(Map.keys(available) ++ List.wrap(selected)))

    {:noreply,
     assign(socket,
       loading_tags: selected,
       loading_tag_options: Enum.map(options, &{&1, Map.get(available, &1, 0)}),
       loading_tag_selection: List.wrap(selected),
       loading_tag_error: nil
     )}
  end

  def handle_event("save_loading_tags", params, socket) do
    save_loading_tags(socket, Map.get(params, "tags", []))
  end

  def handle_event("use_individual_loading", _params, socket) do
    save_loading_tags(socket, nil)
  end

  def handle_event("edit_search_categories", _params, socket) do
    {:noreply,
     assign(socket,
       search_categories: Enum.join(SearchCategories.list(), "\n"),
       category_errors: []
     )}
  end

  def handle_event("cancel", _params, socket) do
    {:noreply, socket |> close_search_categories() |> assign(:loading_tag_options, nil)}
  end

  def handle_event("save_search_categories", %{"categories" => text}, socket) do
    case SearchCategories.save(text) do
      {:ok, _categories} ->
        Backplane.Admin.Audit.record(
          "skill.search_categories_updated",
          "system_setting",
          SearchCategories.key()
        )

        {:noreply,
         socket
         |> close_search_categories()
         |> put_flash(:info, dgettext("admin", "Search categories saved."))}

      {:error, reason} ->
        {:noreply,
         socket
         |> clear_flash(:info)
         |> assign(search_categories: text, category_errors: [category_error(reason)])}
    end
  end

  defp save_loading_tags(socket, selection) do
    case LoadingTags.save(selection) do
      :ok ->
        Backplane.Admin.Audit.record(
          "skill.loading_tags_updated",
          "system_setting",
          LoadingTags.key()
        )

        {:noreply,
         socket
         |> assign(:loading_tag_options, nil)
         |> put_flash(:info, dgettext("admin", "Skill loading policy saved."))
         |> load()}

      {:error, _reason} ->
        {:noreply,
         assign(socket,
           loading_tag_selection: List.wrap(selection),
           loading_tag_error: dgettext("admin", "Skill loading policy could not be saved.")
         )}
    end
  end

  defp close_search_categories(socket),
    do: assign(socket, search_categories: nil, category_errors: [])

  defp category_error(:too_many_categories),
    do: dgettext("admin", "Enter up to 32 search categories.")

  defp category_error(:category_too_long),
    do: dgettext("admin", "Each category must fit within 512 UTF-8 bytes.")

  defp category_error(:text_too_large),
    do: dgettext("admin", "Search categories must fit within 32 KiB.")

  defp category_error(:invalid_categories),
    do: dgettext("admin", "Enter plain text categories, one per line.")

  defp category_error(_reason),
    do: dgettext("admin", "Search categories could not be saved.")

  defp put_selection(changes, id, saved, selected) when saved == selected,
    do: Map.delete(changes, id)

  defp put_selection(changes, id, _saved, selected), do: Map.put(changes, id, selected)

  defp load(socket) do
    %{page: page, page_size: page_size, q: query} = socket.assigns

    %{skills: skills, total: total} =
      Skills.paginated_list(
        page: page,
        per_page: page_size,
        include_invocation_policy: true,
        q: query,
        statuses: socket.assigns.statuses,
        include_disabled: true
      )

    last_page = pages(total, page_size)

    if page > last_page,
      do: load(assign(socket, :page, last_page)),
      else: assign_page(socket, skills, total, last_page)
  end

  defp assign_page(socket, skills, total, last_page) do
    loading_tags = LoadingTags.get()

    selected =
      if is_nil(loading_tags),
        do: MapSet.intersection(socket.assigns.selected, MapSet.new(skills, & &1.id)),
        else: MapSet.new()

    assign(socket,
      skills: skills,
      loading_tags: loading_tags,
      selected: selected,
      pages: last_page,
      total: total
    )
  end

  defp selection_header(assigns) do
    state =
      case MapSet.size(assigns.selected) do
        0 -> "false"
        count when count == length(assigns.skills) -> "true"
        _ -> "mixed"
      end

    assigns = assign(assigns, :selection_state, state)

    ~H"""
    <input
      id="skill-config-select-page"
      type="checkbox"
      class="checkbox checkbox-sm"
      aria-label={dgettext("admin", "Select all skills on this page")}
      aria-checked={@selection_state}
      checked={@selection_state == "true"}
      disabled={@skills == []}
      phx-hook="SkillConfigSelection"
      phx-click="toggle-page-selection"
    />
    """
  end

  defp status_variant(%{enabled: false}), do: "neutral"
  defp status_variant(%{publication_status: "ready"}), do: "success"
  defp status_variant(%{publication_status: "pending"}), do: "warning"
  defp status_variant(%{publication_status: "invalid"}), do: "error"
  defp status_variant(_skill), do: "neutral"

  defp always_return?(skill, nil, changes), do: Map.get(changes, skill.id, skill.always_return)
  defp always_return?(skill, tags, _changes), do: Enum.any?(skill.tags || [], &(&1 in tags))

  @impl true
  def render(assigns) do
    ~H"""
    <section class="space-y-4">
      <header class="grid grid-cols-[minmax(0,1fr)_auto] items-start gap-x-3 gap-y-1">
        <h1 class="text-2xl font-bold">{dgettext("admin", "Skill configuration")}</h1>
        <div id="skill-config-selection-actions" class="ml-auto flex flex-wrap items-center justify-end gap-1">
          <.dm_tooltip :let={attrs} content={dgettext("admin", "Set Always return")} position="bottom">
            <.dm_btn {attrs} id="set-selected-skill-always-return" type="button" size="xs" shape="circle" variant="outline"
              aria-label={dgettext("admin", "Set Always return")} phx-click="set-selected-loading" phx-value-always="true" disabled={MapSet.size(@selected) == 0 or @loading_tags != nil}>
              <.dm_mdi name="pin" class="size-4" aria-hidden="true" />
            </.dm_btn>
          </.dm_tooltip>
          <.dm_tooltip :let={attrs} content={dgettext("admin", "Set Search only")} position="bottom">
            <.dm_btn {attrs} id="set-selected-skill-search-only" type="button" size="xs" shape="circle" variant="outline"
              aria-label={dgettext("admin", "Set Search only")} phx-click="set-selected-loading" phx-value-always="false" disabled={MapSet.size(@selected) == 0 or @loading_tags != nil}>
              <.dm_mdi name="magnify" class="size-4" aria-hidden="true" />
            </.dm_btn>
          </.dm_tooltip>
          <.dm_tooltip :let={attrs} content={dgettext("common", "Save")} position="bottom">
            <.dm_btn {attrs} id="save-skill-config" type="button" size="xs" shape="circle" variant="primary" aria-label={dgettext("common", "Save")}
              phx-click="save" disabled={map_size(@changes) == 0 or @loading_tags != nil}>
              <.dm_mdi name="content-save-outline" class="size-4" aria-hidden="true" />
            </.dm_btn>
          </.dm_tooltip>
        </div>
        <p class="col-span-full">{dgettext("admin", "Choose the skills to return when a session starts. Other published skills remain searchable.")}</p>
      </header>
      <.dm_settings_list id="skill-config-settings">
        <.dm_settings_section title={dgettext("admin", "Session defaults")}>
          <.dm_settings_tile title={dgettext("admin", "Loading tags")}
            description={dgettext("admin", "Choose tags for skills returned when a session starts, or use per-skill selections.")}>
            <:trailing>
              <p :if={@loading_tags != nil} id="skill-loading-tag-summary" class="break-words text-sm text-on-surface-variant">
                {if @loading_tags == [],
                  do: dgettext("admin", "All published skills are search-only."),
                  else: dgettext("admin", "Loading tags: %{tags}", tags: Enum.join(@loading_tags, ", "))}
              </p>
              <.dm_btn id="edit-skill-loading-tags" type="button" variant="outline" size="sm" aria-label={dgettext("admin", "Configure loading tags")}
                aria-haspopup="dialog" phx-click={JS.push("edit_loading_tags") |> JS.push_focus()}>
                {dgettext("common", "Configure")}
              </.dm_btn>
            </:trailing>
          </.dm_settings_tile>
          <.dm_settings_tile title={dgettext("admin", "Search categories")}
            description={dgettext("admin", "Set categories used to find other published skills during a session.")}>
            <:trailing>
              <.dm_btn id="edit-skill-search-categories" type="button" variant="outline" size="sm" aria-label={dgettext("admin", "Configure search categories")}
                aria-haspopup="dialog" phx-click={JS.push("edit_search_categories") |> JS.push_focus()}>
                {dgettext("common", "Configure")}
              </.dm_btn>
            </:trailing>
          </.dm_settings_tile>
        </.dm_settings_section>
      </.dm_settings_list>
      <div class="overflow-x-auto" role="region" aria-label={dgettext("admin", "Skill configuration table")} tabindex="0">
        <.admin_data_grid id="skill-config-table" data={@skills} class="w-full" compact hover server_page keyword_field="q" filter_event="filter" filter_values={%{"q" => @q, "status" => @statuses}}>
          <:col :if={is_nil(@loading_tags)} :let={skill} label={dgettext("admin", "Select")} header={selection_header(assigns)} class="w-px">
            <input
              type="checkbox"
              class="checkbox checkbox-sm"
              checked={MapSet.member?(@selected, skill.id)}
              aria-label={dgettext("admin", "Select %{skill}", skill: skill.name)}
              phx-click="toggle-selection"
              phx-value-id={skill.id}
            />
          </:col>
          <:col :let={skill} label={dgettext("admin", "Skill")} class="min-w-36 wrap-anywhere">
            {skill.name}
          </:col>
          <:col :let={skill} label={dgettext("admin", "Model invocation")}>
            <Backplane.Admin.SkillComponents.invocation_policy manual_only={skill.disable_model_invocation} />
          </:col>
          <:col :let={skill} label={dgettext("admin", "Status")} filter_field="status"
            filter_options={enum_options([{"disabled", dgettext("admin", "Disabled")} | Skill.publication_statuses()])}>
            <.dm_badge data-grid-value={if skill.enabled, do: skill.publication_status, else: "disabled"} variant={status_variant(skill)} size="sm" soft>
              {if skill.enabled, do: skill.publication_status, else: dgettext("admin", "Disabled")}
            </.dm_badge>
          </:col>
          <:col :let={skill} label={dgettext("admin", "Tags")}>
            <div class="flex flex-wrap gap-1">
              <.dm_badge :for={tag <- skill.tags || []} variant="neutral" outline size="sm" class="h-auto wrap-anywhere">{tag}</.dm_badge>
            </div>
          </:col>
          <:col :let={skill} label={dgettext("admin", "Always return")}>
            <% always_return = always_return?(skill, @loading_tags, @changes) %>
            <.dm_badge variant={if always_return, do: "primary", else: "neutral"} size="sm" soft class="whitespace-nowrap">
              {if always_return, do: dgettext("admin", "Always return"), else: dgettext("admin", "Search only")}
            </.dm_badge>
          </:col>
        </.admin_data_grid>
        <p :if={@skills == []}>{dgettext("admin", "No skills found.")}</p>
      </div>
      <.pagination id="skill-config-pagination" selected_count={MapSet.size(@selected)} page={@page} page_size={@page_size} total={@total} />

      <.dm_modal
        :if={@loading_tag_options != nil}
        id="skill-loading-tags-modal"
        size="lg"
        phx-hook="OpenAIServiceModal"
        phx-remove={JS.dispatch("click", to: "#skill-loading-tags-modal .dialog-close") |> JS.pop_focus()}
        close_label={dgettext("common", "Close")}
        aria-describedby="skill-loading-tags-help"
      >
        <:title>{dgettext("admin", "Loading tags")}</:title>
        <:body class="min-h-0 overscroll-contain">
          <p id="skill-loading-tags-help" class="mb-4 text-sm text-on-surface-variant">
            {dgettext("admin", "Skills with any selected tag are returned when a session starts. Other published skills remain searchable.")}
          </p>
          <p :if={@loading_tag_error} role="alert" class="mb-3 text-sm text-error">{@loading_tag_error}</p>
          <.form
            for={%{}}
            id="skill-loading-tags-form"
            phx-submit="save_loading_tags"
            class="grid gap-2 sm:grid-cols-2"
          >
            <p :if={@loading_tag_options == []} class="col-span-full text-sm text-on-surface-variant">
              {dgettext("admin", "No skill tags are available.")}
            </p>
            <.dm_checkbox
              :for={{{tag, count}, index} <- Enum.with_index(@loading_tag_options)}
              id={"skill-loading-tag-#{index}"}
              name="tags[]"
              value={tag}
              label={dgettext("admin", "%{tag} (%{count})", tag: tag, count: count)}
              checked={tag in @loading_tag_selection}
              hidden_input={false}
              autofocus={index == 0}
              checkbox_class="shrink-0"
              label_class="min-w-0 wrap-anywhere text-sm"
              class={[
                "min-w-0 [&>label]:h-full [&>label]:min-h-11 [&>label]:rounded-[var(--radius-sm)]",
                "[&>label]:border [&>label]:border-outline-variant [&>label]:px-3 [&>label]:py-2",
                "[&>label:hover]:bg-surface-container",
                "[&>label:has(:checked)]:border-primary [&>label:has(:checked)]:bg-primary-container",
                "[&>label:has(:checked)]:text-on-primary-container"
              ]}
            />
          </.form>
        </:body>
        <:footer class="flex-col items-stretch border-t border-outline-variant sm:flex-row sm:items-center">
          <.dm_btn
            :if={@loading_tags != nil}
            type="button"
            variant="outline"
            phx-click="use_individual_loading"
            phx-disable-with={dgettext("admin", "Saving...")}
          >
            {dgettext("admin", "Use per-skill selections")}
          </.dm_btn>
          <div class="ml-auto flex flex-wrap justify-end gap-2">
            <.dm_btn type="button" variant="ghost" phx-click="cancel">{dgettext("common", "Cancel")}</.dm_btn>
            <.dm_btn
              type="submit"
              form="skill-loading-tags-form"
              variant="primary"
              phx-disable-with={dgettext("admin", "Saving...")}
            >
              {dgettext("admin", "Save loading tags")}
            </.dm_btn>
          </div>
        </:footer>
      </.dm_modal>

      <.dm_modal
        :if={@search_categories != nil}
        id="skill-search-categories-modal"
        phx-hook="OpenAIServiceModal"
        phx-remove={JS.dispatch("click", to: "#skill-search-categories-modal .dialog-close") |> JS.pop_focus()}
        close_label={dgettext("common", "Close")}
      >
        <:title>{dgettext("admin", "Search categories")}</:title>
        <:body>
          <.form for={%{}} id="skill-search-categories-form" phx-submit="save_search_categories">
            <.dm_textarea
              id="skill-search-categories"
              name="categories"
              label={dgettext("admin", "Search categories")}
              helper={dgettext("admin", "One category per line, up to 32. For example, Android debugging or iOS debugging.")}
              value={@search_categories}
              errors={@category_errors}
              rows={4}
              maxlength={32768}
              textarea_class="w-full min-w-0"
              autofocus
            />
          </.form>
        </:body>
        <:footer>
          <.dm_btn id="cancel-skill-search-categories" type="button" variant="ghost" phx-click="cancel">
            {dgettext("common", "Cancel")}
          </.dm_btn>
          <.dm_btn
            type="submit"
            form="skill-search-categories-form"
            variant="primary"
            phx-disable-with={dgettext("admin", "Saving...")}
          >
            {dgettext("admin", "Save search categories")}
          </.dm_btn>
        </:footer>
      </.dm_modal>
    </section>
    """
  end
end
