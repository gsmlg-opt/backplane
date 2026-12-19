defmodule Backplane.Admin.SkillBrowseLive do
  @moduledoc """
  Browse, search, filter, and view skills in a paginated table.
  Supports bulk tagging, categorization and deletion, plus skill file previews.
  """

  use Backplane.Admin, :live_view

  import Backplane.Admin.Components.Pagination
  import Backplane.Admin.SkillComponents

  alias Backplane.Admin.Components.GridQuery
  alias Backplane.Admin.Components.Pagination
  alias Backplane.Admin.SkillPreview
  alias Backplane.Skills
  alias Backplane.Skills.SkillSources

  @per_page 20
  @sort_fields ~w(name size_bytes)
  @enum_filters ~w(source_kind category tag)
  @size_operators ~w(range eq gt gte lt lte)
  @max_size_bytes 9_007_199_254_740_991

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       current_path: "/skills/browse",
       loading: true,
       skills: [],
       upstream_names: %{},
       total: 0,
       page: 1,
       page_size: @per_page,
       size_filter: [],
       sorting: [],
       q: "",
       source_kind: [],
       category: [],
       tag: [],
       selected: MapSet.new(),
       selected_skill: nil,
       preview: nil,
       preview_file: nil,
       categories: [],
       tags: [],
       bulk_action: nil
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    page = parse_int(params["page"], 1)
    page_size = Pagination.page_size(params["page_size"], @per_page)
    size_filter = parse_size_filter(params["size"])
    sorting = parse_sorting(params["sort"])
    q = params["q"] || ""
    source_kind = GridQuery.enum_values(params["source_kind"])
    category = GridQuery.enum_values(params["category"])
    tag = GridQuery.enum_values(params["tag"])

    socket =
      assign(socket,
        page: page,
        page_size: page_size,
        size_filter: size_filter,
        sorting: sorting,
        q: q,
        source_kind: source_kind,
        category: category,
        tag: tag
      )

    case socket.assigns.live_action do
      :show ->
        skill_id = params["id"]

        case Skills.get(skill_id, include_invocation_policy: true) do
          {:ok, skill} ->
            {:noreply,
             socket
             |> assign(
               selected_skill: skill,
               preview: nil,
               preview_file: nil,
               current_path: "/skills/browse/#{skill_id}"
             )
             |> start_async(:skill_preview, fn -> SkillPreview.load(skill) end)}

          {:error, :not_found} ->
            {:noreply,
             socket
             |> put_flash(:error, dgettext("errors", "Skill not found"))
             |> push_patch(to: browse_path(socket.assigns))}
        end

      _ ->
        {:noreply,
         socket
         |> cancel_async(:skill_preview)
         |> assign(
           selected_skill: nil,
           preview: nil,
           preview_file: nil,
           current_path: "/skills/browse"
         )
         |> load_skills()
         |> load_filter_options()}
    end
  end

  @impl true
  def handle_event("filter", params, socket) do
    case grid_filters(params) do
      {:ok, filters} ->
        {:noreply,
         push_patch(socket,
           to:
             browse_path(
               Map.merge(filters, %{
                 q: params["q"] || "",
                 sorting: GridQuery.sorting(params["sorting"], @sort_fields),
                 page_size: socket.assigns.page_size,
                 page: 1
               })
             )
         )}

      :error ->
        {:noreply, put_flash(socket, :error, dgettext("errors", "Invalid skill filter."))}
    end
  end

  def handle_event("page", %{"current" => page}, socket) do
    assigns = socket.assigns
    page = Pagination.page(page, assigns.total, assigns.page_size, assigns.page)
    {:noreply, push_patch(socket, to: browse_path(%{assigns | page: page}))}
  end

  def handle_event("page", %{"page_size" => size}, socket) do
    page_size = Pagination.page_size(size, socket.assigns.page_size)
    assigns = %{socket.assigns | page_size: page_size, page: 1}
    {:noreply, push_patch(socket, to: browse_path(assigns))}
  end

  def handle_event(event, _params, %{assigns: %{bulk_action: action}} = socket)
      when event in ["toggle-select", "toggle-select-all", "clear-selection"] and
             not is_nil(action),
      do: {:noreply, socket}

  def handle_event("toggle-select", %{"id" => id}, socket) do
    selected = socket.assigns.selected

    cond do
      MapSet.member?(selected, id) ->
        {:noreply, assign(socket, selected: MapSet.delete(selected, id))}

      MapSet.member?(selectable_ids(socket.assigns.skills), id) ->
        {:noreply, assign(socket, selected: MapSet.put(selected, id))}

      true ->
        {:noreply, socket}
    end
  end

  def handle_event("toggle-select-all", _params, socket) do
    page_ids = selectable_ids(socket.assigns.skills)

    selected =
      cond do
        MapSet.size(page_ids) == 0 ->
          socket.assigns.selected

        MapSet.subset?(page_ids, socket.assigns.selected) ->
          MapSet.difference(socket.assigns.selected, page_ids)

        true ->
          MapSet.union(socket.assigns.selected, page_ids)
      end

    {:noreply, assign(socket, selected: selected)}
  end

  def handle_event("clear-selection", _params, socket) do
    {:noreply, assign(socket, selected: MapSet.new())}
  end

  def handle_event("bulk-set-tags", %{"tags" => tags_str}, socket) do
    tags = tags_str |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
    ids = MapSet.to_list(socket.assigns.selected)

    if ids != [] do
      {count, _} = Skills.bulk_update_tags(ids, tags)
      if count > 0, do: Backplane.Admin.Audit.record("skill.bulk_update_tags", "skill")
      Skills.Registry.refresh()

      {:noreply,
       socket
       |> put_flash(
         :info,
         dngettext(
           "admin",
           "Updated tags for %{count} skill",
           "Updated tags for %{count} skills",
           count
         )
       )
       |> assign(selected: MapSet.new(), bulk_action: nil)
       |> load_skills()
       |> load_filter_options()}
    else
      {:noreply, put_flash(socket, :error, dgettext("errors", "No skills selected"))}
    end
  end

  def handle_event("bulk-set-category", %{"category" => category}, socket) do
    ids = MapSet.to_list(socket.assigns.selected)
    cat = if category == "", do: nil, else: category

    if ids != [] do
      {count, _} = Skills.bulk_update_category(ids, cat)
      if count > 0, do: Backplane.Admin.Audit.record("skill.bulk_update_category", "skill")

      {:noreply,
       socket
       |> put_flash(
         :info,
         dngettext(
           "admin",
           "Updated category for %{count} skill",
           "Updated category for %{count} skills",
           count
         )
       )
       |> assign(selected: MapSet.new(), bulk_action: nil)
       |> load_skills()
       |> load_filter_options()}
    else
      {:noreply, put_flash(socket, :error, dgettext("errors", "No skills selected"))}
    end
  end

  def handle_event("show-bulk", %{"action" => action}, socket) do
    if action in ["tags", "category"] and MapSet.size(socket.assigns.selected) > 0,
      do: {:noreply, assign(socket, bulk_action: action)},
      else: {:noreply, socket}
  end

  def handle_event("cancel", _params, socket) do
    {:noreply, assign(socket, bulk_action: nil)}
  end

  def handle_event("bulk-delete", _params, socket) do
    ids = MapSet.to_list(socket.assigns.selected)
    deleted = Skills.delete_many(ids)

    for skill <- deleted, do: Backplane.Admin.Audit.record("skill.delete", "skill", skill.id)

    count = length(deleted)
    failed = length(ids) - count

    socket =
      if count > 0 do
        put_flash(
          socket,
          :info,
          dngettext("admin", "Deleted %{count} skill", "Deleted %{count} skills", count)
        )
      else
        socket
      end

    socket =
      if failed > 0 do
        put_flash(
          socket,
          :error,
          dngettext(
            "errors",
            "Could not delete %{count} selected skill",
            "Could not delete %{count} selected skills",
            failed
          )
        )
      else
        socket
      end

    {:noreply,
     socket
     |> assign(selected: MapSet.new(), bulk_action: nil)
     |> load_skills()
     |> load_filter_options()}
  end

  def handle_event("view-skill-file", %{"path" => path}, socket) do
    case socket.assigns.preview do
      %{files: files} ->
        if Enum.any?(files, &(&1.path == path)),
          do: {:noreply, assign(socket, :preview_file, path)},
          else: {:noreply, socket}

      _ ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_async(:skill_preview, {:ok, preview}, %{assigns: %{live_action: :show}} = socket),
    do: {:noreply, assign(socket, :preview, preview)}

  def handle_async(:skill_preview, {:exit, _reason}, %{assigns: %{live_action: :show}} = socket),
    do: {:noreply, assign(socket, :preview, :error)}

  def handle_async(:skill_preview, _result, socket), do: {:noreply, socket}

  # ── Private ────────────────────────────────────────────────────────────────

  defp load_skills(socket) do
    opts =
      [
        page: socket.assigns.page,
        per_page: socket.assigns.page_size,
        size_filters: socket.assigns.size_filter,
        sorting: socket.assigns.sorting,
        include_invocation_policy: true,
        q: socket.assigns.q,
        source_kind: Enum.map(socket.assigns.source_kind, &source_filter/1),
        category: socket.assigns.category,
        tag: socket.assigns.tag,
        include_disabled: true
      ]

    result = Skills.paginated_list(opts)
    page = min(socket.assigns.page, Pagination.pages(result.total, socket.assigns.page_size))

    %{skills: skills, total: total} =
      if page == socket.assigns.page,
        do: result,
        else: Skills.paginated_list(Keyword.put(opts, :page, page))

    assign(socket,
      skills: skills,
      total: total,
      page: page,
      loading: false
    )
  end

  defp source_filter("upstream:" <> id), do: {:upstream, id}
  defp source_filter(kind), do: kind

  defp load_filter_options(socket) do
    categories = safe_call(fn -> Skills.list_categories() end, [])
    tags = safe_call(fn -> Skills.list_tags() end, [])
    upstream_names = Map.new(SkillSources.list(), &{&1.id, &1.name})
    assign(socket, categories: categories, tags: tags, upstream_names: upstream_names)
  end

  defp browse_columns(assigns) do
    sources =
      for kind <- ~w(archive database github), do: %{value: kind, label: source_kind_label(kind)}

    upstreams =
      for {id, name} <- Enum.sort_by(assigns.upstream_names, &elem(&1, 1)),
          do: %{value: "upstream:#{id}", label: upstream_label(name)}

    categories =
      for entry <- assigns.categories, do: %{value: entry.category, label: entry.category}

    tags = for entry <- assigns.tags, do: %{value: entry.tag, label: entry.tag}

    selection = if assigns.selectable?, do: [%{id: "selection"}], else: []

    selection ++
      [
        %{id: "name", sort: %{}},
        %{id: "invocation"},
        %{id: "description"},
        %{id: "slug"},
        %{filter_field: "source_kind", filter_options: sources ++ upstreams},
        %{filter_field: "category", filter_options: categories},
        %{filter_field: "tag", filter_options: tags},
        %{
          filter_field: "size_bytes",
          value_type: "number",
          filter_operators: @size_operators,
          sort: %{},
          label: dgettext("admin", "Size (bytes)")
        },
        %{id: "actions"}
      ]
  end

  defp safe_call(fun, default) do
    fun.()
  rescue
    _ -> default
  end

  defp browse_path(assigns), do: ~p"/skills/browse?#{browse_params(assigns)}"

  defp browse_params(assigns) do
    %{}
    |> maybe_put("q", assigns[:q] || assigns["q"])
    |> maybe_put("source_kind", assigns[:source_kind] || assigns["source_kind"])
    |> maybe_put("category", assigns[:category] || assigns["category"])
    |> maybe_put("tag", assigns[:tag] || assigns["tag"])
    |> maybe_put("size", encode_size_filters(assigns[:size_filter]))
    |> maybe_put(
      "sort",
      if(assigns[:sorting] not in [nil, []], do: JSON.encode!(assigns[:sorting]))
    )
    |> maybe_put("page_size", if(assigns[:page_size] != @per_page, do: assigns[:page_size]))
    |> maybe_put_int("page", assigns[:page] || assigns["page"])
  end

  defp maybe_put(params, _key, nil), do: params
  defp maybe_put(params, _key, ""), do: params
  defp maybe_put(params, _key, []), do: params
  defp maybe_put(params, key, [value]), do: Map.put(params, key, value)
  defp maybe_put(params, key, value), do: Map.put(params, key, value)

  defp maybe_put_int(params, _key, 1), do: params
  defp maybe_put_int(params, _key, nil), do: params
  defp maybe_put_int(params, key, value), do: Map.put(params, key, value)

  defp parse_int(nil, default), do: default

  defp parse_int(value, default) when is_binary(value) do
    case Integer.parse(value) do
      {n, _} when n > 0 -> n
      _ -> default
    end
  end

  defp parse_int(value, _default) when is_integer(value) and value > 0, do: value
  defp parse_int(_, default), do: default

  defp grid_filters(%{"rules" => rules}) when is_list(rules) and length(rules) <= 9 do
    Enum.reduce_while(rules, {:ok, %{size_filter: []}}, fn rule, {:ok, acc} ->
      case validate_rule(rule, acc) do
        :error -> {:halt, :error}
        updated -> {:cont, {:ok, updated}}
      end
    end)
  end

  defp grid_filters(%{"rules" => _}), do: :error

  defp grid_filters(params) do
    size = params["size_bytes"]

    {op, value} =
      case size do
        %{"operator" => op, "value" => value} -> {op, value}
        [_, _] -> {"range", size}
        _ -> {"eq", size}
      end

    rules =
      for field <- @enum_filters,
          value = params[field],
          value not in ["", []],
          do: %{
            "columnId" => field,
            "operator" => if(is_list(value), do: "in", else: "eq"),
            "value" => value
          }

    rules = if size == nil, do: rules, else: rules ++ [size_rule(op, value)]
    grid_filters(%{"rules" => rules})
  end

  defp validate_rule(%{"columnId" => "size_bytes", "operator" => op, "value" => value}, acc) do
    if valid_size?(op, value) and not Enum.any?(acc.size_filter, &(&1["operator"] == op)),
      do: %{acc | size_filter: acc.size_filter ++ [size_rule(op, value)]},
      else: :error
  end

  defp validate_rule(%{"columnId" => field, "operator" => "eq", "value" => value}, acc)
       when field in @enum_filters and is_binary(value) and value != "" do
    validate_rule(%{"columnId" => field, "operator" => "in", "value" => [value]}, acc)
  end

  defp validate_rule(%{"columnId" => field, "operator" => "in", "value" => values}, acc)
       when field in @enum_filters and is_list(values) and values != [] do
    key = String.to_existing_atom(field)

    if not Map.has_key?(acc, key) and Enum.all?(values, &(is_binary(&1) and &1 != "")),
      do: Map.put(acc, key, Enum.uniq(values)),
      else: :error
  end

  defp validate_rule(_, _), do: :error

  defp valid_size?("range", [from, to]) do
    (from != nil or to != nil) and
      (from == nil or valid_size?("eq", from)) and
      (to == nil or valid_size?("eq", to)) and
      (from == nil or to == nil or from <= to)
  end

  defp valid_size?(op, value) when op in ~w(eq gt gte lt lte),
    do: is_integer(value) and value in 0..@max_size_bytes

  defp valid_size?(_, _), do: false

  defp size_rule(op, value), do: %{"columnId" => "size_bytes", "operator" => op, "value" => value}

  defp parse_size_filter(value) when is_binary(value) and byte_size(value) <= 256 do
    rules =
      for token <- String.split(value, ",") do
        case String.split(token, ":", parts: 2) do
          [op, bytes] ->
            size_rule(op, parse_size_bound(bytes))

          [range] ->
            case String.split(range, "..", parts: 2) do
              [from, to] -> size_rule("range", [parse_size_bound(from), parse_size_bound(to)])
              [bytes] -> size_rule("eq", parse_size_bound(bytes))
            end
        end
      end

    case grid_filters(%{"rules" => rules}) do
      {:ok, filters} -> filters.size_filter
      :error -> []
    end
  end

  defp parse_size_filter(_), do: []

  defp parse_size_bound(""), do: nil

  defp parse_size_bound(value) do
    case Integer.parse(value) do
      {size, ""} -> size
      _ -> :invalid
    end
  end

  defp encode_size_filters(filters) when filters in [nil, []], do: nil

  defp encode_size_filters(filters) do
    Enum.map_join(filters, ",", fn
      %{"operator" => "range", "value" => [from, to]} -> "#{from}..#{to}"
      %{"operator" => "eq", "value" => bytes} -> to_string(bytes)
      %{"operator" => op, "value" => bytes} -> "#{op}:#{bytes}"
    end)
  end

  defp parse_sorting(value) when is_binary(value) and byte_size(value) <= 256 do
    case JSON.decode(value) do
      {:ok, rules} -> GridQuery.sorting(rules, @sort_fields)
      _ -> []
    end
  end

  defp parse_sorting(_), do: []

  defp grid_values(assigns) do
    rules =
      for field <- @enum_filters,
          value = assigns[String.to_existing_atom(field)],
          value != [],
          do: %{"columnId" => field, "operator" => "in", "value" => value}

    %{q: assigns.q, rules: rules ++ assigns.size_filter, sorting: assigns.sorting}
  end

  defp page_selection_state(page_ids, selected) do
    cond do
      MapSet.size(page_ids) == 0 -> "false"
      MapSet.disjoint?(page_ids, selected) -> "false"
      MapSet.subset?(page_ids, selected) -> "true"
      true -> "mixed"
    end
  end

  defp selectable_ids(skills),
    do: for(skill <- skills, skill.source_kind != "github", into: MapSet.new(), do: skill.id)

  defp source_label(%{source_kind: "github", meta: %{"github_source_id" => id}}, names) do
    case names do
      %{^id => name} -> upstream_label(name)
      _ -> source_kind_label("github")
    end
  end

  defp source_label(skill, _names), do: source_kind_label(skill.source_kind)

  defp upstream_label(name), do: "upstream:#{name}"

  defp source_kind_label(nil), do: "-"
  defp source_kind_label("archive"), do: dgettext("admin", "Archive")
  defp source_kind_label("database"), do: dgettext("admin", "Database")
  defp source_kind_label("github"), do: "GitHub"
  defp source_kind_label(other), do: other

  defp source_kind_variant("archive"), do: "primary"
  defp source_kind_variant("database"), do: "info"
  defp source_kind_variant("github"), do: "success"
  defp source_kind_variant(_), do: "ghost"

  defp format_size(bytes) when is_integer(bytes) and bytes < 1024, do: "#{bytes} B"

  defp format_size(bytes) when is_integer(bytes) and bytes < 1_048_576 do
    "#{Float.round(bytes / 1024, 1)} KiB"
  end

  defp format_size(bytes) when is_integer(bytes) do
    "#{Float.round(bytes / 1_048_576, 1)} MiB"
  end

  defp format_size(_), do: "-"

  # ── Template ───────────────────────────────────────────────────────────────

  @impl true
  def render(%{live_action: :show} = assigns), do: render_detail(assigns)

  def render(assigns) do
    page_ids = selectable_ids(assigns.skills)

    assigns =
      assign(assigns,
        selectable?: MapSet.size(page_ids) > 0,
        selection_state: page_selection_state(page_ids, assigns.selected)
      )

    ~H"""
    <div class="grid min-h-0 flex-1 grid-rows-[auto_minmax(4rem,1fr)_auto]">
      <header class="mb-6 grid grid-cols-[minmax(0,1fr)_auto] items-start gap-x-3 gap-y-1">
        <div class="flex flex-wrap items-center gap-x-3 gap-y-1">
          <h1 class="text-2xl font-bold">{dgettext("navigation", "Skills")}</h1>
          <.dm_badge variant="neutral" size="sm">{dgettext("admin", "%{count} total", count: @total)}</.dm_badge>
        </div>
        <div id="skill-browse-selection-actions" class="ml-auto flex flex-wrap items-center justify-end gap-1">
          <.dm_tooltip :let={tooltip_attrs} content={dgettext("admin", "Set tags")} position="bottom">
            <.dm_btn {tooltip_attrs}
              type="button"
              size="xs"
              shape="circle"
              disabled={MapSet.size(@selected) == 0}
              id="set-selected-skill-tags"
              variant="outline"
              aria-label={dgettext("admin", "Set tags on selected skills")}
              aria-haspopup="dialog"
              phx-click={JS.push("show-bulk") |> JS.push_focus()}
              phx-value-action="tags"
            >
              <.dm_icon name="ui:tags" class="w-4 h-4" />
            </.dm_btn>
          </.dm_tooltip>
          <.dm_tooltip :let={tooltip_attrs} content={dgettext("admin", "Set category")} position="bottom">
            <.dm_btn {tooltip_attrs}
              type="button"
              size="xs"
              shape="circle"
              disabled={MapSet.size(@selected) == 0}
              id="set-selected-skill-category"
              variant="outline"
              aria-label={dgettext("admin", "Set category on selected skills")}
              aria-haspopup="dialog"
              phx-click={JS.push("show-bulk") |> JS.push_focus()}
              phx-value-action="category"
            >
              <.dm_icon name="ui:layers" class="w-4 h-4" />
            </.dm_btn>
          </.dm_tooltip>
          <.dm_tooltip :let={tooltip_attrs} content={dgettext("common", "Delete")} position="bottom">
            <.dm_btn
              {tooltip_attrs}
              id="delete-selected-skills"
              type="button"
              size="xs"
              shape="circle"
              disabled={MapSet.size(@selected) == 0}
              variant="error"
              aria-label={dgettext("admin", "Delete selected skills")}
              confirm_title={dgettext("admin", "Delete selected skills")}
              confirm={dngettext("admin", "Permanently delete %{count} selected skill? This cannot be undone.", "Permanently delete %{count} selected skills? This cannot be undone.", MapSet.size(@selected))}
              confirm_text={dgettext("common", "Delete")}
              confirm_class="btn-error"
              cancel_text={dgettext("common", "Cancel")}
              phx-click="bulk-delete"
              phx-disable-with={dgettext("common", "Deleting…")}
            >
              <.dm_icon name="ui:trash" class="w-4 h-4" />
            </.dm_btn>
          </.dm_tooltip>
          <.dm_tooltip :let={tooltip_attrs} content={dgettext("admin", "Clear selection")} position="bottom">
            <.dm_btn {tooltip_attrs}
              type="button"
              size="xs"
              shape="circle"
              disabled={MapSet.size(@selected) == 0 or @bulk_action != nil}
              variant="ghost"
              id="clear-skill-selection"
              aria-label={dgettext("admin", "Clear skill selection")}
              phx-click="clear-selection"
            >
              <.dm_icon name="ui:close" class="w-4 h-4" />
            </.dm_btn>
          </.dm_tooltip>
        </div>
        <p class="col-span-full text-sm text-on-surface-variant">
          {dgettext("admin", "Browse, search, and manage all skills across sources.")}
        </p>
      </header>

      <%!-- Skills table --%>
      <div
        id="skill-browse-results"
        class="min-h-0 overflow-auto overscroll-contain"
        role="region"
        aria-label={dgettext("admin", "Skills Library")}
        tabindex="0"
        phx-hook="SkillBrowseScroll"
        data-query={Plug.Conn.Query.encode(browse_params(assigns))}
      >
        <div :if={@skills == [] and not @loading} class="text-on-surface-variant py-12 text-center">
          {dgettext("admin", "No skills match the current filters.")}
        </div>
        <.enhance_data_grid
          id="skills-browse-table-grid"
          server_page
          keyword_field="q"
          filter_event="filter"
          filter_values={grid_values(assigns)}
          columns={browse_columns(assigns)}
        >
          <table id="skills-browse-table" class="table table-hover table-zebra table-sticky">
            <caption class="sr-only">{dgettext("admin", "Skills Library")}</caption>
            <thead>
              <tr role="row">
                <th :if={@selectable?} role="columnheader" scope="col" class="w-px">
                  <input
                    id="skill-browse-select-all"
                    type="checkbox"
                    checked={@selection_state == "true"}
                    aria-checked={@selection_state}
                    aria-label={dgettext("admin", "Select all skills on this page")}
                    disabled={@bulk_action != nil}
                    phx-hook="SkillConfigSelection"
                    phx-click="toggle-select-all"
                    class="checkbox checkbox-sm"
                    title={dgettext("admin", "Select all skills on this page")}
                  />
                </th>
                <th role="columnheader" scope="col">{dgettext("common", "Name")}</th>
                <th role="columnheader" scope="col">{dgettext("admin", "Model invocation")}</th>
                <th role="columnheader" scope="col">{dgettext("common", "Description")}</th>
                <th role="columnheader" scope="col">{dgettext("admin", "Slug")}</th>
                <th role="columnheader" scope="col">{dgettext("admin", "Source")}</th>
                <th role="columnheader" scope="col">{dgettext("admin", "Category")}</th>
                <th role="columnheader" scope="col">{dgettext("admin", "Tags")}</th>
                <th role="columnheader" scope="col">{dgettext("admin", "Size")}</th>
                <th role="columnheader" scope="col">{dgettext("common", "Actions")}</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={skill <- @skills} id={"browse-" <> skill.id} data-grid-row-id={skill.id} role="row">
                <td :if={@selectable?} role="cell" class="w-px">
                  <input
                    :if={skill.source_kind != "github"}
                    type="checkbox"
                    checked={MapSet.member?(@selected, skill.id)}
                    disabled={@bulk_action != nil}
                    phx-click="toggle-select"
                    phx-value-id={skill.id}
                    class="checkbox checkbox-sm"
                    aria-label={dgettext("admin", "Select %{name}", name: skill.name)}
                  />
                </td>
                <td role="cell">
                  <.link
                    patch={~p"/skills/browse/#{skill.id}?#{browse_params(assigns)}"}
                    class="link font-medium wrap-anywhere"
                  >
                    {skill.name}
                  </.link>
                </td>
                <td role="cell" data-label={dgettext("admin", "Model invocation")}>
                  <.invocation_policy manual_only={skill.disable_model_invocation} />
                </td>
                <td role="cell" class="max-w-[200px]">
                  <%= if skill.description && skill.description != "" do %>
                    <% tooltip_id = "skill-description-#{Base.url_encode64(skill.id, padding: false)}" %>
                    <.dm_tooltip
                      :let={trigger_attrs}
                      id={tooltip_id}
                      content={skill.description}
                      position="bottom"
                      class="max-w-[min(24rem,calc(100vw-2rem))] wrap-anywhere whitespace-normal text-left"
                    >
                      <button
                        {trigger_attrs}
                        type="button"
                        popovertarget={tooltip_id <> "-tooltip"}
                        popovertargetaction="show"
                        class="block max-w-full cursor-help truncate text-left text-xs text-on-surface-variant"
                      >
                        {skill.description}
                      </button>
                    </.dm_tooltip>
                  <% else %>
                    <span class="text-xs text-on-surface-variant">-</span>
                  <% end %>
                </td>
                <td role="cell">
                  <code class="text-xs">{skill.slug}</code>
                </td>
                <td role="cell">
                  <.dm_badge variant={source_kind_variant(skill.source_kind)} size="sm">
                    {source_label(skill, @upstream_names)}
                  </.dm_badge>
                </td>
                <td role="cell">
                  <span :if={skill.category} class="text-sm">{skill.category}</span>
                  <span :if={!skill.category} class="text-xs text-on-surface-variant">-</span>
                </td>
                <td role="cell">
                  <div class="flex flex-wrap gap-1">
                    <.dm_badge :for={tag <- skill.tags} variant="ghost" size="sm">{tag}</.dm_badge>
                    <span :if={skill.tags == []} class="text-xs text-on-surface-variant">-</span>
                  </div>
                </td>
                <td role="cell">
                  <span class="text-sm" data-grid-value={skill.size_bytes}>{format_size(skill.size_bytes)}</span>
                </td>
                <td role="cell">
                  <div class="flex gap-2">
                    <.dm_tooltip :let={tooltip_attrs} content={dgettext("common", "View")} position="bottom">
                      <.dm_btn {tooltip_attrs}
                        id={"view-skill-#{skill.id}"}
                        size="xs"
                        shape="circle"
                        variant="outline"
                        aria-label={dgettext("admin", "View %{name} skill", name: skill.name)}
                        patch={~p"/skills/browse/#{skill.id}?#{browse_params(assigns)}"}
                      >
                        <.dm_icon name="ui:eye" class="w-4 h-4" />
                      </.dm_btn>
                    </.dm_tooltip>
                  </div>
                </td>
              </tr>
            </tbody>
          </table>
        </.enhance_data_grid>
      </div>

      <div class="mt-4">
        <.pagination id="skill-browse-pagination" selected_count={MapSet.size(@selected)} page={@page} page_size={@page_size} total={@total} />
      </div>

      <.dm_modal
        :if={@bulk_action}
        id="skill-browse-bulk-modal"
        size="sm"
        phx-hook="OpenAIServiceModal"
        phx-remove={JS.pop_focus()}
        close_label={dgettext("common", "Close")}
      >
        <:title>{if @bulk_action == "tags", do: dgettext("admin", "Set tags on selected skills"), else: dgettext("admin", "Set category on selected skills")}</:title>
        <:body>
          <.form id="skill-browse-bulk-form" for={%{}} phx-submit={"bulk-set-" <> @bulk_action}>
            <.dm_input :if={@bulk_action == "tags"} id="bulk-skill-tags" name="tags" value="" label={dgettext("admin", "Tags (comma-separated)")} autofocus />
            <.dm_input :if={@bulk_action == "category"} id="bulk-skill-category" name="category" value="" label={dgettext("admin", "Category")} autofocus />
          </.form>
        </:body>
        <:footer>
          <.dm_btn type="button" variant="ghost" phx-click="cancel">{dgettext("common", "Cancel")}</.dm_btn>
          <.dm_btn type="submit" form="skill-browse-bulk-form" variant="primary" phx-disable-with={dgettext("admin", "Saving...")}>{dgettext("common", "Apply")}</.dm_btn>
        </:footer>
      </.dm_modal>
    </div>
    """
  end

  defp render_detail(assigns) do
    ~H"""
    <section class="min-w-0 space-y-6" id="skill-detail">
      <.link patch={browse_path(assigns)} class="inline-flex items-center gap-2 text-sm text-primary hover:underline">
        <.dm_icon name="ui:arrow-left" class="h-4 w-4" />
        {dgettext("admin", "Back to Skills")}
      </.link>

      <header :if={@selected_skill} class="space-y-2">
        <div class="flex flex-wrap items-center gap-3">
          <h1 class="break-all text-3xl font-bold">{@selected_skill.name}</h1>
          <.manual_only_badge :if={@selected_skill.disable_model_invocation} />
          <.dm_badge variant={source_kind_variant(@selected_skill.source_kind)} size="sm">
            {source_kind_label(@selected_skill.source_kind)}
          </.dm_badge>
        </div>
        <div :if={@selected_skill.tags not in [nil, []]} class="flex flex-wrap gap-1">
          <.dm_badge :for={tag <- @selected_skill.tags} variant="ghost" size="sm">{tag}</.dm_badge>
        </div>
      </header>

      <.live_component :if={@selected_skill} module={Backplane.Admin.Components.PluginSkillUsage} id="skill-usage" skill={@selected_skill} />

      <p :if={@preview == nil} role="status" class="text-sm text-on-surface-variant">
        {dgettext("admin", "Loading skill…")}
      </p>
      <.dm_alert :if={@preview == :error} variant="error">
        {dgettext("errors", "Skill preview could not be loaded.")}
      </.dm_alert>

      <div :if={is_map(@preview)} class={[
        "grid min-w-0 gap-6",
        length(@preview.files) > 1 && "lg:grid-cols-[minmax(12rem,16rem)_minmax(0,1fr)]"
      ]}>
        <nav :if={length(@preview.files) > 1} aria-label={dgettext("admin", "Skill files")} class="min-w-0">
          <h2 class="mb-2 font-semibold">{dgettext("admin", "Files")}</h2>
          <ul class="max-h-64 space-y-1 overflow-auto lg:max-h-[65vh]">
            <li :for={file <- @preview.files}>
              <button
                type="button"
                phx-click="view-skill-file"
                phx-value-path={file.path}
                aria-current={(file.path == (@preview_file || @preview.entrypoint)) && "true"}
                class={[
                  "w-full rounded px-3 py-2 text-left font-mono text-sm break-all hover:bg-surface-container",
                  file.path == (@preview_file || @preview.entrypoint) && "bg-primary-container text-on-primary-container"
                ]}
              >{file.path}</button>
            </li>
          </ul>
        </nav>

        <div id="skill-file-preview" class="min-w-0 space-y-4">
          <.dm_alert :if={@preview.archive_error} variant="warning">
            {dgettext("errors", "The archive could not be read. Showing the stored skill content.")}
          </.dm_alert>
          <h2 class="break-all font-mono text-lg font-semibold">{@preview_file || @preview.entrypoint}</h2>

          <%= if @preview_file in [nil, @preview.entrypoint] do %>
            <% {origin, yaml} = @preview.frontmatter %>
            <section :if={yaml not in [nil, ""]}>
              <h3 class="mb-2 text-sm font-semibold">
                {if origin == :original, do: dgettext("admin", "YAML front matter"), else: dgettext("admin", "Stored metadata (YAML)")}
              </h3>
              <.skill_yaml source={yaml} />
            </section>
            <.skill_markdown :if={@preview.body != ""} id="skill-markdown" source={@preview.body} />
          <% else %>
            <%= case SkillPreview.file(@preview, @preview_file) do %>
              <% {:markdown, markdown} -> %>
                <.skill_markdown id="skill-markdown" source={markdown} />
              <% {:text, content, language} -> %>
                <div class="markdown-body overflow-x-auto">{raw(SkillPreview.code(content, language))}</div>
              <% {:image, uri} -> %>
                <img src={uri} alt={@preview_file} class="max-w-full" />
              <% :too_large -> %>
                <p class="text-on-surface-variant">{dgettext("admin", "This file is too large to preview.")}</p>
              <% :binary -> %>
                <p class="text-on-surface-variant">{dgettext("admin", "Preview unavailable for this file type.")}</p>
            <% end %>
          <% end %>
        </div>
      </div>
    </section>
    """
  end

  defp skill_markdown(assigns) do
    ~H"""
    <div id={@id} class="markdown-body min-w-0 overflow-x-auto">{raw(SkillPreview.markdown(@source))}</div>
    """
  end

  defp skill_yaml(assigns) do
    {style, lines} = SkillPreview.yaml_lines(assigns.source)
    assigns = assign(assigns, style: style, lines: Enum.with_index(lines, 1))

    ~H"""
    <div id="skill-frontmatter" class="rounded bg-surface-container p-4 text-sm" style={@style}>
      <code class="language-yaml block font-mono">
        <span :for={{line, number} <- @lines} data-line-number={number} class="flex gap-3 leading-6">
          <span aria-hidden="true" class="w-12 shrink-0 select-none bg-surface-container px-2 text-right text-on-surface-variant tabular-nums">{number}</span>
          <span class="min-w-0 flex-1 whitespace-pre-wrap break-words">{raw(line)}</span>
        </span>
      </code>
    </div>
    """
  end
end
