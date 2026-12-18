defmodule Backplane.Admin.SkillMetadataLive do
  @moduledoc """
  Manage skill metadata: tags and categories as first-class entities.
  Supports rename and delete operations for locally managed skills.
  """

  use Backplane.Admin, :live_view

  alias Backplane.Skills

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       current_path: "/skills/metadata",
       loading: true,
       active_tab: "tags",
       tags: [],
       categories: [],
       editing_tag: nil,
       editing_category: nil,
       new_tag_name: "",
       new_category_name: "",
       category_form: nil
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    active_tab = if params["tab"] == "categories", do: "categories", else: "tags"

    {:noreply,
     socket
     |> assign(
       active_tab: active_tab,
       editing_tag: nil,
       editing_category: nil,
       category_form: nil
     )
     |> load_metadata()}
  end

  @impl true
  def handle_event("refresh_grid", _params, socket), do: {:noreply, load_metadata(socket)}

  def handle_event("edit-tag", %{"tag" => tag}, socket) do
    {:noreply, assign(socket, editing_tag: tag, new_tag_name: tag)}
  end

  def handle_event("cancel-edit-tag", _params, socket) do
    {:noreply, assign(socket, editing_tag: nil, new_tag_name: "")}
  end

  def handle_event("rename-tag", %{"new_name" => new_name}, socket) do
    old_tag = socket.assigns.editing_tag
    new_name = String.trim(new_name)

    if new_name != "" and new_name != old_tag do
      Skills.rename_tag(old_tag, new_name)
      Backplane.Admin.Audit.record("skill_tag.rename_requested", "skill_tag")
      Skills.Registry.refresh()

      {:noreply,
       socket
       |> put_flash(
         :info,
         dgettext("admin", "Renamed tag '%{old}' → '%{new}'", old: old_tag, new: new_name)
       )
       |> assign(editing_tag: nil, new_tag_name: "")
       |> load_metadata()}
    else
      {:noreply, assign(socket, editing_tag: nil, new_tag_name: "")}
    end
  end

  def handle_event("delete-tag", %{"tag" => tag}, socket) do
    Skills.delete_tag(tag)
    Backplane.Admin.Audit.record("skill_tag.delete_requested", "skill_tag")
    Skills.Registry.refresh()

    {:noreply,
     socket
     |> put_flash(:info, dgettext("admin", "Removed tag '%{tag}' from local skills", tag: tag))
     |> load_metadata()}
  end

  def handle_event("edit-category", %{"category" => category}, socket) do
    {:noreply, assign(socket, editing_category: category, new_category_name: category)}
  end

  def handle_event("cancel-edit-category", _params, socket) do
    {:noreply, assign(socket, editing_category: nil, new_category_name: "")}
  end

  def handle_event("rename-category", %{"new_name" => new_name}, socket) do
    old_cat = socket.assigns.editing_category
    new_name = String.trim(new_name)

    if new_name != "" and new_name != old_cat do
      {count, _} = Skills.rename_category(old_cat, new_name)
      if count > 0, do: Backplane.Admin.Audit.record("skill_category.rename", "skill_category")

      {:noreply,
       socket
       |> put_flash(
         :info,
         dgettext("admin", "Renamed category '%{old}' → '%{new}'", old: old_cat, new: new_name)
       )
       |> assign(editing_category: nil, new_category_name: "")
       |> load_metadata()}
    else
      {:noreply, assign(socket, editing_category: nil, new_category_name: "")}
    end
  end

  def handle_event("delete-category", %{"category" => category}, socket) do
    {count, _} = Skills.delete_category(category)
    if count > 0, do: Backplane.Admin.Audit.record("skill_category.delete", "skill_category")

    {:noreply,
     socket
     |> put_flash(
       :info,
       dgettext("admin", "Removed category '%{category}' from local skills", category: category)
     )
     |> load_metadata()}
  end

  def handle_event("add-category", _params, socket) do
    {:noreply, assign(socket, category_form: to_form(%{"category" => ""}))}
  end

  def handle_event("cancel", _params, socket) do
    {:noreply, assign(socket, category_form: nil)}
  end

  def handle_event("create-category", %{"category" => category}, socket) do
    # Categories appear in Metadata once they are assigned to skills.
    case String.trim(category) do
      "" ->
        form =
          to_form(%{"category" => category},
            errors: [category: {dgettext("errors", "Name is required"), []}],
            action: :validate
          )

        {:noreply, assign(socket, category_form: form)}

      name ->
        {:noreply,
         socket
         |> put_flash(
           :info,
           dgettext("admin", "Category '%{category}' will appear when assigned to skills",
             category: name
           )
         )
         |> assign(category_form: nil)}
    end
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp load_metadata(socket) do
    tags = safe_call(fn -> Skills.list_tags() end, [])
    categories = safe_call(fn -> Skills.list_categories() end, [])

    assign(socket,
      loading: false,
      tags: tags,
      categories: categories
    )
  end

  defp safe_call(fun, default) do
    fun.()
  rescue
    _ -> default
  end

  # ── Template ───────────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    ~H"""
    <div class="space-y-6">
      <div class="flex flex-wrap items-start justify-between gap-4">
        <div>
          <h1 class="text-2xl font-bold">{dgettext("navigation", "Metadata")}</h1>
          <p class="text-sm text-on-surface-variant mt-1">
            {dgettext("admin", "Manage tags and categories used across all skills.")}
          </p>
        </div>
        <.dm_btn
          :if={@active_tab == "categories"}
          id="add-skill-category"
          type="button"
          variant="primary"
          aria-haspopup="dialog"
          phx-click={JS.push("add-category") |> JS.push_focus()}
        >
          {dgettext("admin", "Add category")}
        </.dm_btn>
      </div>

      <.dm_tab id="skill-metadata-tabs" active_tab_name={@active_tab} variant="lifted" content_class="pt-4">
        <:tab name="tags" class="gap-2" phx_click={JS.patch(~p"/skills/metadata")}>
          {dgettext("admin", "Tags")}
          <.dm_badge variant="neutral" size="sm">{length(@tags)}</.dm_badge>
        </:tab>
        <:tab name="categories" class="gap-2" phx_click={JS.patch(~p"/skills/metadata?tab=categories")}>
          {dgettext("admin", "Categories")}
          <.dm_badge variant="neutral" size="sm">{length(@categories)}</.dm_badge>
        </:tab>
        <:tab_content name="tags">
          <.tags_table tags={@tags} editing_tag={@editing_tag} new_tag_name={@new_tag_name} />
        </:tab_content>
        <:tab_content name="categories">
          <.categories_table
            categories={@categories}
            editing_category={@editing_category}
            new_category_name={@new_category_name}
          />
        </:tab_content>
      </.dm_tab>

      <.dm_modal
        :if={@category_form}
        id="skill-category-modal"
        size="sm"
        phx-hook="OpenAIServiceModal"
        phx-remove={JS.dispatch("click", to: "#skill-category-modal .dialog-close") |> JS.pop_focus()}
        close_label={dgettext("common", "Close")}
      >
        <:title>{dgettext("admin", "New Category")}</:title>
        <:body>
          <.form for={@category_form} id="new-skill-category-form" phx-submit="create-category">
            <.dm_input
              id="new-skill-category"
              field={@category_form[:category]}
              label={dgettext("common", "Name")}
              helper={dgettext("admin", "A category appears in the table when assigned to a skill.")}
              autofocus
              required
            />
          </.form>
        </:body>
        <:footer>
          <.dm_btn id="cancel-skill-category" type="button" variant="ghost" phx-click="cancel">
            {dgettext("common", "Cancel")}
          </.dm_btn>
          <.dm_btn
            type="submit"
            form="new-skill-category-form"
            variant="primary"
            phx-disable-with={dgettext("admin", "Saving...")}
          >
            {dgettext("common", "Save")}
          </.dm_btn>
        </:footer>
      </.dm_modal>
    </div>
    """
  end

  defp tags_table(assigns) do
    ~H"""
    <div class="overflow-x-auto">
      <.admin_data_grid id="skill-tags-table" data={@tags} hover zebra>
        <:col :let={tag_info} label={dgettext("admin", "Tag")}>
          <span :if={@editing_tag != tag_info.tag} class="font-medium wrap-anywhere">{tag_info.tag}</span>
          <.form
            :if={@editing_tag == tag_info.tag}
            for={%{}}
            id={metadata_row_id("tag", tag_info.tag) <> "-form"}
            phx-submit="rename-tag"
          >
            <input
              type="text"
              name="new_name"
              aria-label={dgettext("common", "Name")}
              value={@new_tag_name}
              class="input input-bordered input-sm w-full"
              autofocus
            />
          </.form>
        </:col>
        <:col :let={tag_info} label={dgettext("admin", "Skills")}>
          {tag_info.count}
        </:col>
        <:col :if={Enum.any?(@tags, & &1.editable?)} :let={tag_info} label={dgettext("common", "Actions")} class="w-px">
          <% row_id = metadata_row_id("tag", tag_info.tag) %>
          <div :if={@editing_tag == tag_info.tag} class="flex gap-1">
            <.dm_tooltip :let={tooltip_attrs} id={row_id <> "-save"} content={dgettext("common", "Save")} position="bottom">
              <.dm_btn {tooltip_attrs}
                id={row_id <> "-save"}
                type="submit"
                form={row_id <> "-form"}
                size="xs"
                variant="primary"
                shape="circle"
                aria-label={dgettext("admin", "Save %{name} tag name", name: tag_info.tag)}
              >
                <.dm_icon name="ui:check" class="w-4 h-4" />
              </.dm_btn>
            </.dm_tooltip>
            <.dm_tooltip :let={tooltip_attrs} id={row_id <> "-cancel"} content={dgettext("common", "Cancel")} position="bottom">
              <.dm_btn {tooltip_attrs}
                id={row_id <> "-cancel"}
                type="button"
                size="xs"
                shape="circle"
                aria-label={dgettext("admin", "Cancel renaming %{name} tag", name: tag_info.tag)}
                phx-click="cancel-edit-tag"
              >
                <.dm_icon name="ui:close" class="w-4 h-4" />
              </.dm_btn>
            </.dm_tooltip>
          </div>
          <div :if={tag_info.editable? && @editing_tag != tag_info.tag} class="flex gap-1">
            <.dm_tooltip :let={tooltip_attrs} id={row_id <> "-rename"} content={dgettext("common", "Rename")} position="bottom">
              <.dm_btn {tooltip_attrs}
                id={row_id <> "-rename"}
                type="button"
                size="xs"
                shape="circle"
                variant="outline"
                aria-label={dgettext("admin", "Rename %{name} tag", name: tag_info.tag)}
                phx-click="edit-tag"
                phx-value-tag={tag_info.tag}
              >
                <.dm_icon name="ui:edit" class="w-4 h-4" />
              </.dm_btn>
            </.dm_tooltip>
            <.dm_tooltip :let={tooltip_attrs} id={row_id <> "-delete"} content={dgettext("common", "Delete")} position="bottom">
              <.dm_btn {tooltip_attrs}
                id={row_id <> "-delete"}
                type="button"
                size="xs"
                shape="circle"
                variant="error"
                aria-label={dgettext("admin", "Delete %{name} tag", name: tag_info.tag)}
                data-confirm={
                  dngettext(
                    "admin",
                    "Remove tag '%{tag}' from %{count} skill?",
                    "Remove tag '%{tag}' from all %{count} skills?",
                    tag_info.count,
                    tag: tag_info.tag
                  )
                }
                phx-click="delete-tag"
                phx-value-tag={tag_info.tag}
              >
                <.dm_icon name="ui:trash" class="w-4 h-4" />
              </.dm_btn>
            </.dm_tooltip>
          </div>
        </:col>
      </.admin_data_grid>
      <div :if={@tags == []} class="text-on-surface-variant text-sm px-4 py-3">
        {dgettext("admin", "No tags defined yet.")}
      </div>
    </div>
    """
  end

  defp categories_table(assigns) do
    ~H"""
    <div class="overflow-x-auto">
      <.admin_data_grid id="skill-categories-table" data={@categories} hover zebra>
        <:col :let={cat_info} label={dgettext("admin", "Category")}>
          <span :if={@editing_category != cat_info.category} class="font-medium wrap-anywhere">{cat_info.category}</span>
          <.form
            :if={@editing_category == cat_info.category}
            for={%{}}
            id={metadata_row_id("category", cat_info.category) <> "-form"}
            phx-submit="rename-category"
          >
            <input
              type="text"
              name="new_name"
              aria-label={dgettext("common", "Name")}
              value={@new_category_name}
              class="input input-bordered input-sm w-full"
              autofocus
            />
          </.form>
        </:col>
        <:col :let={cat_info} label={dgettext("admin", "Skills")}>
          {cat_info.count}
        </:col>
        <:col :if={Enum.any?(@categories, & &1.editable?)} :let={cat_info} label={dgettext("common", "Actions")} class="w-px">
          <% row_id = metadata_row_id("category", cat_info.category) %>
          <div :if={@editing_category == cat_info.category} class="flex gap-1">
            <.dm_tooltip :let={tooltip_attrs} id={row_id <> "-save"} content={dgettext("common", "Save")} position="bottom">
              <.dm_btn {tooltip_attrs}
                id={row_id <> "-save"}
                type="submit"
                form={row_id <> "-form"}
                size="xs"
                variant="primary"
                shape="circle"
                aria-label={dgettext("admin", "Save %{name} category name", name: cat_info.category)}
              >
                <.dm_icon name="ui:check" class="w-4 h-4" />
              </.dm_btn>
            </.dm_tooltip>
            <.dm_tooltip :let={tooltip_attrs} id={row_id <> "-cancel"} content={dgettext("common", "Cancel")} position="bottom">
              <.dm_btn {tooltip_attrs}
                id={row_id <> "-cancel"}
                type="button"
                size="xs"
                shape="circle"
                aria-label={
                  dgettext("admin", "Cancel renaming %{name} category", name: cat_info.category)
                }
                phx-click="cancel-edit-category"
              >
                <.dm_icon name="ui:close" class="w-4 h-4" />
              </.dm_btn>
            </.dm_tooltip>
          </div>
          <div :if={cat_info.editable? && @editing_category != cat_info.category} class="flex gap-1">
            <.dm_tooltip :let={tooltip_attrs} id={row_id <> "-rename"} content={dgettext("common", "Rename")} position="bottom">
              <.dm_btn {tooltip_attrs}
                id={row_id <> "-rename"}
                type="button"
                size="xs"
                shape="circle"
                variant="outline"
                aria-label={dgettext("admin", "Rename %{name} category", name: cat_info.category)}
                phx-click="edit-category"
                phx-value-category={cat_info.category}
              >
                <.dm_icon name="ui:edit" class="w-4 h-4" />
              </.dm_btn>
            </.dm_tooltip>
            <.dm_tooltip :let={tooltip_attrs} id={row_id <> "-delete"} content={dgettext("common", "Delete")} position="bottom">
              <.dm_btn {tooltip_attrs}
                id={row_id <> "-delete"}
                type="button"
                size="xs"
                shape="circle"
                variant="error"
                aria-label={dgettext("admin", "Delete %{name} category", name: cat_info.category)}
                data-confirm={
                  dngettext(
                    "admin",
                    "Remove category '%{category}' from %{count} skill?",
                    "Remove category '%{category}' from all %{count} skills?",
                    cat_info.count,
                    category: cat_info.category
                  )
                }
                phx-click="delete-category"
                phx-value-category={cat_info.category}
              >
                <.dm_icon name="ui:trash" class="w-4 h-4" />
              </.dm_btn>
            </.dm_tooltip>
          </div>
        </:col>
      </.admin_data_grid>
      <div :if={@categories == []} class="text-on-surface-variant text-sm px-4 py-3">
        {dgettext("admin", "No categories defined yet. Assign a category to a skill to create one.")}
      </div>
    </div>
    """
  end

  defp metadata_row_id(kind, name), do: "skill-#{kind}-#{Base.url_encode64(name, padding: false)}"
end
