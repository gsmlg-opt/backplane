defmodule Backplane.Admin.ModelCatalogLive do
  @moduledoc "Manage the models offered to each client under a single Llama menu."
  use Backplane.Admin, :live_view

  alias Backplane.Admin.{Audit, ModelCatalogForm}
  alias Backplane.Admin.Components.{GridQuery, Pagination}
  alias Backplane.LLM.{ClientCatalog, CodexCatalog}

  @catalogs [codex: "Codex", sigma: "Sigma", synapsis: "Synapsis"]

  @impl true
  def mount(_params, _session, socket) do
    client = socket.assigns.live_action

    {:ok,
     socket
     |> assign(
       current_path: catalog_path(client),
       client: client,
       name: @catalogs[client],
       catalogs: @catalogs,
       protocols: ClientCatalog.protocols(client),
       selected: MapSet.new(),
       q: "",
       filters: [],
       statuses: [],
       page: 1,
       page_size: 20,
       import_provider_id: "",
       busy: nil,
       modal: nil,
       confirmation: nil,
       preview: [],
       error: nil
     )
     |> allow_upload(:catalog_file,
       accept: ~w(.json),
       max_entries: 1,
       max_file_size: ClientCatalog.max_bytes()
     )
     |> load()}
  end

  defp catalog_path(:codex), do: ~p"/llama/model-catalog"
  defp catalog_path(client), do: "/llama/model-catalog/#{client}"

  defp api_path(:sigma, :anthropic_messages),
    do: "/v1/model-catalog/sigma?protocol=anthropic_messages"

  defp api_path(client, _protocol), do: "/v1/model-catalog/#{client}"

  defp load(socket) do
    client = socket.assigns.client
    choices = ClientCatalog.choices(client)
    rows = ClientCatalog.rows(client, choices)
    providers = if client == :codex, do: CodexCatalog.providers(), else: []

    counts =
      rows
      |> Enum.filter(& &1.imported)
      |> Enum.frequencies_by(&source_provider(&1.entry.source_model))

    provider_rows =
      for provider <- providers,
          count = counts[provider.name],
          do: %{provider: provider, count: count}

    socket
    |> assign(
      all_rows: rows,
      choices: choices,
      selected: MapSet.intersection(socket.assigns.selected, MapSet.new(rows, & &1.id)),
      saved_count: length(rows),
      published_count: Enum.count(rows, &(&1.status == :published)),
      providers: providers,
      provider_rows: provider_rows
    )
    |> paginate()
  end

  defp source_provider(source_model), do: hd(String.split(source_model, "/", parts: 2))

  defp paginate(socket) do
    %{all_rows: rows, q: q, filters: filters, statuses: statuses, page_size: size} =
      socket.assigns

    query = String.downcase(String.trim(q))

    matches =
      Enum.filter(rows, fn row ->
        name = "#{row.model["slug"]} #{row.model["display_name"]} #{row.entry.source_model}"

        (filters == [] or Enum.any?(row.protocols, &(to_string(&1) in filters))) and
          (statuses == [] or to_string(row.status) in statuses) and
          String.contains?(String.downcase(name), query)
      end)

    total = length(matches)
    page = Pagination.page(socket.assigns.page, total, size)
    rows = Enum.slice(matches, (page - 1) * size, size)
    assign(socket, rows: rows, page: page, page_ids: MapSet.new(rows, & &1.id), total: total)
  end

  @impl true
  def handle_event("filter", params, socket) do
    {:noreply,
     socket
     |> assign(
       q: params["q"] || "",
       filters: GridQuery.enum_values(params["protocol"]),
       statuses: GridQuery.enum_values(params["status"]),
       page: 1
     )
     |> paginate()}
  end

  def handle_event("page", %{"refresh" => "true"}, socket), do: {:noreply, load(socket)}

  def handle_event("page", %{"page_size" => size}, socket) do
    size = Pagination.page_size(size, socket.assigns.page_size)
    {:noreply, socket |> assign(page_size: size, page: 1) |> paginate()}
  end

  def handle_event("page", %{"current" => page}, socket),
    do: {:noreply, socket |> assign(page: page) |> paginate()}

  def handle_event("select", %{"id" => id}, socket) do
    if MapSet.member?(socket.assigns.page_ids, id),
      do: {:noreply, toggle(socket, MapSet.new([id]))},
      else: {:noreply, socket}
  end

  def handle_event("select-page", _params, socket),
    do: {:noreply, toggle(socket, socket.assigns.page_ids)}

  def handle_event("preview", _params, socket) do
    preview =
      for protocol <- socket.assigns.protocols do
        {body, _} = CodexCatalog.response(socket.assigns.client, protocol)
        {protocol, Formata.JSON.encode!(body, pretty: true)}
      end

    {:noreply, assign(socket, preview: preview)}
  end

  def handle_event("copy-json", %{"protocol" => name}, socket) do
    case Enum.find(socket.assigns.preview, fn {protocol, _} -> to_string(protocol) == name end) do
      {_, json} -> {:noreply, push_event(socket, "copy-to-clipboard", %{text: json})}
      nil -> {:noreply, socket}
    end
  end

  def handle_event("export", _params, socket) do
    %{client: client, selected: selected, all_rows: rows} = socket.assigns

    models =
      for row <- rows,
          MapSet.size(selected) == 0 or MapSet.member?(selected, row.id),
          do: row.model

    {:noreply,
     push_event(socket, "download", %{
       content: Formata.JSON.encode!(%{"models" => models}, pretty: true),
       filename: "#{client}-models.json",
       content_type: "application/json"
     })}
  end

  def handle_event("cancel", _params, socket), do: {:noreply, close_modal(socket)}

  def handle_event(_event, _params, %{assigns: %{busy: busy}} = socket) when not is_nil(busy),
    do: {:noreply, socket}

  def handle_event("add", _params, socket), do: {:noreply, editor(socket, :add, nil)}

  def handle_event("open-providers", _params, %{assigns: %{client: :codex}} = socket),
    do: {:noreply, socket |> clear_flash() |> assign(modal: :providers, confirmation: nil)}

  def handle_event(
        "confirm-action",
        %{"token" => token},
        %{assigns: %{modal: :confirm, confirmation: %{token: token} = confirmation}} = socket
      ) do
    {:noreply,
     socket
     |> close_modal()
     |> apply_row_action(confirmation.action, confirmation.row)}
  end

  def handle_event("confirm-action", _params, socket), do: {:noreply, socket}

  def handle_event(event, %{"id" => id}, socket) when event in ~w(edit copy toggle delete) do
    case Enum.find(socket.assigns.rows, &(&1.id == id)) do
      nil -> {:noreply, put_flash(socket, :error, dgettext("errors", "Catalog entry not found"))}
      row -> {:noreply, row_action(socket, event, row)}
    end
  end

  def handle_event(
        "change-model",
        %{"model" => attrs} = params,
        %{assigns: %{modal: mode}} = socket
      )
      when mode in [:edit, :copy, :add] do
    %{modal: modal, client: current, destination: previous, model: model} = socket.assigns
    destination = if modal == :copy, do: client(params["destination"], previous), else: current

    choices =
      if destination == previous,
        do: socket.assigns.edit_choices,
        else: ClientCatalog.choices(destination)

    {model, attrs} =
      if modal == :add and attrs["slug"] != model["slug"] and Map.has_key?(choices, attrs["slug"]) do
        template = CodexCatalog.template(choices[attrs["slug"]])
        {template, ModelCatalogForm.params(template)}
      else
        {model, attrs}
      end

    {:noreply,
     assign(socket,
       destination: destination,
       edit_choices: choices,
       model: model,
       form: to_form(attrs, as: "model"),
       error: nil
     )}
  end

  def handle_event(
        "save-model",
        %{"model" => attrs} = params,
        %{assigns: %{modal: modal}} = socket
      )
      when modal in [:add, :edit, :copy] do
    %{client: current, model: model, editing: entry} = socket.assigns

    destination =
      if modal == :copy,
        do: client(params["destination"], socket.assigns.destination),
        else: current

    with {:ok, model} <- ModelCatalogForm.apply_changes(model, attrs),
         {:ok, saved} <- ClientCatalog.save(destination, entry, model) do
      Audit.record("model_catalog.#{modal}", "model_catalog_entry", saved.id)

      {:noreply,
       socket
       |> close_modal()
       |> load()
       |> put_flash(
         :info,
         dgettext("admin", "Saved %{slug} in %{catalog}.",
           slug: saved.public_model_id,
           catalog: @catalogs[destination]
         )
       )}
    else
      {:error, reason} ->
        {:noreply,
         assign(socket, error: error_message(reason), form: to_form(attrs, as: "model"))}
    end
  end

  def handle_event("open-import", _params, socket) do
    {:noreply,
     assign(socket,
       modal: :import,
       review: nil,
       destination: socket.assigns.client,
       error: nil,
       json: ""
     )}
  end

  def handle_event("import-change", %{"json" => json}, socket),
    do: {:noreply, assign(socket, error: nil, json: json)}

  def handle_event("back-to-import", _params, %{assigns: %{modal: :import}} = socket),
    do: {:noreply, assign(socket, review: nil, error: nil)}

  def handle_event("remove-file", _params, socket),
    do: {:noreply, clear_uploads(socket)}

  def handle_event("review-import", params, %{assigns: %{modal: :import}} = socket) do
    pasted = String.trim(params["json"] || "")
    uploads = socket.assigns.uploads.catalog_file.entries

    cond do
      uploads != [] and pasted != "" ->
        {:noreply,
         assign(socket, error: dgettext("errors", "Choose a file or paste JSON, not both."))}

      Enum.any?(uploads, &(not &1.done? or not &1.valid?)) ->
        {:noreply,
         assign(socket, error: dgettext("errors", "Choose a valid JSON file up to 4 MB."))}

      true ->
        json =
          case consume_uploaded_entries(socket, :catalog_file, fn %{path: path}, _ ->
                 {:ok, File.read!(path)}
               end) do
            [content] -> content
            [] -> pasted
          end

        case ClientCatalog.decode(json) do
          {:ok, models} ->
            {:noreply, socket |> assign(json: json) |> review(socket.assigns.client, models)}

          {:error, reason} ->
            {:noreply, assign(socket, json: pasted, error: error_message(reason))}
        end
    end
  end

  def handle_event("copy-selected", _params, socket) do
    %{all_rows: rows, selected: selected, client: current} = socket.assigns
    models = for row <- rows, MapSet.member?(selected, row.id), do: ClientCatalog.copy_model(row)
    destination = hd(ClientCatalog.clients() -- [current])
    qualified = Enum.any?(rows, &(&1.imported and MapSet.member?(selected, &1.id)))

    {:noreply,
     socket
     |> assign(modal: :transfer, transfer: models, qualified: qualified)
     |> review(destination, models)}
  end

  def handle_event(
        "change-destination",
        %{"destination" => value},
        %{assigns: %{modal: :transfer}} = socket
      ) do
    {:noreply, review(socket, client(value, socket.assigns.destination), socket.assigns.transfer)}
  end

  def handle_event(
        "apply-import",
        _params,
        %{assigns: %{modal: modal, review: %{new: [_ | _] = models}}} = socket
      )
      when modal in [:transfer, :import] do
    destination = socket.assigns.destination

    case ClientCatalog.import_new(destination, models) do
      {:ok, count} ->
        Audit.record("model_catalog.#{modal}", "model_catalog", destination)

        {:noreply,
         socket
         |> close_modal()
         |> assign(selected: MapSet.new())
         |> load()
         |> put_flash(
           :info,
           dngettext(
             "admin",
             "Added one model to %{catalog}.",
             "Added %{count} models to %{catalog}.",
             count,
             catalog: @catalogs[destination]
           )
         )}

      {:error, reason} ->
        {:noreply, assign(socket, error: error_message(reason), review: nil)}
    end
  end

  def handle_event(
        "select_provider",
        %{"import" => %{"provider_id" => id}},
        %{assigns: %{modal: :providers}} = socket
      ),
      do: {:noreply, assign(socket, import_provider_id: id)}

  def handle_event(
        "import",
        %{"import" => %{"provider_id" => id}},
        %{assigns: %{modal: :providers}} = socket
      ) do
    if Enum.any?(socket.assigns.providers, &(&1.id == id)) do
      {:noreply,
       socket
       |> clear_flash()
       |> assign(import_provider_id: id, busy: {:import, id})
       |> start_async({:import, id}, fn -> CodexCatalog.import_provider(id) end)}
    else
      {:noreply,
       put_flash(socket, :error, dgettext("errors", "Select a configured Codex provider"))}
    end
  end

  def handle_event("refresh_provider", %{"id" => id}, %{assigns: %{modal: :providers}} = socket) do
    if Enum.any?(socket.assigns.provider_rows, &(&1.provider.id == id)) do
      {:noreply,
       socket
       |> clear_flash()
       |> assign(busy: {:refresh, id})
       |> start_async({:refresh, id}, fn -> CodexCatalog.import_provider(id) end)}
    else
      {:noreply,
       put_flash(socket, :error, dgettext("errors", "Select a configured Codex provider"))}
    end
  end

  def handle_event(_, _, socket), do: {:noreply, socket}

  @impl true
  def handle_async({:import, provider_id}, {:ok, {:ok, counts}}, socket) do
    Backplane.Admin.Audit.record("codex_catalog.import", "llm_provider", provider_id)

    {:noreply,
     socket
     |> assign(busy: nil)
     |> put_flash(
       :info,
       dgettext(
         "admin",
         "Codex models imported: %{created} new, %{refreshed} refreshed, %{retained} retained",
         created: counts.created,
         refreshed: counts.refreshed,
         retained: counts.retained
       )
     )
     |> load()}
  end

  def handle_async({:refresh, provider_id}, {:ok, {:ok, counts}}, socket) do
    Backplane.Admin.Audit.record("codex_catalog.refresh", "llm_provider", provider_id)

    {:noreply,
     socket
     |> assign(busy: nil)
     |> put_flash(
       :info,
       dgettext(
         "admin",
         "Codex models refreshed: %{created} new, %{updated} updated, %{retained} retained",
         created: counts.created,
         updated: counts.refreshed,
         retained: counts.retained
       )
     )
     |> load()}
  end

  def handle_async({:import, _id}, {:ok, {:error, {:model_conflict, slug}}}, socket) do
    async_failure(
      socket,
      dgettext("errors", "Model %{slug} is already assigned to another provider", slug: slug)
    )
  end

  def handle_async({action, _id}, {:ok, {:error, _reason}}, socket)
      when action in [:import, :refresh],
      do: async_failure(socket, failure_message(action))

  def handle_async({action, _id}, {:exit, _reason}, socket)
      when action in [:import, :refresh],
      do: async_failure(socket, failure_message(action))

  defp async_failure(socket, message),
    do: {:noreply, socket |> assign(busy: nil) |> put_flash(:error, message) |> load()}

  defp failure_message(:import),
    do: dgettext("errors", "Could not import Codex models. Check the provider and try again.")

  defp failure_message(:refresh),
    do: dgettext("errors", "Could not refresh Codex models. The saved models were kept.")

  defp toggle(socket, ids) do
    selected = socket.assigns.selected

    updated =
      if MapSet.subset?(ids, selected),
        do: MapSet.difference(selected, ids),
        else: MapSet.union(selected, ids)

    assign(socket, selected: updated)
  end

  defp selection_header(assigns) do
    state =
      cond do
        MapSet.disjoint?(assigns.page_ids, assigns.selected) -> "false"
        MapSet.subset?(assigns.page_ids, assigns.selected) -> "true"
        true -> "mixed"
      end

    assigns = assign(assigns, :state, state)

    ~H"""
    <.dm_checkbox id="catalog-select-page" name="select-page" hidden_input={false}
      aria-label={dgettext("admin", "Select all models on this page")}
      checked={@state == "true"} aria-checked={@state} phx-hook="SkillConfigSelection"
      phx-click="select-page" disabled={MapSet.size(@page_ids) == 0} size="sm" />
    """
  end

  defp protocol_name(:openai_responses), do: "OpenAI Responses"
  defp protocol_name(:anthropic_messages), do: "Anthropic Messages"

  defp client(value, default) do
    Enum.find(ClientCatalog.clients(), default, &(to_string(&1) == value))
  end

  defp clear_uploads(socket) do
    Enum.reduce(socket.assigns.uploads.catalog_file.entries, socket, fn entry, socket ->
      cancel_upload(socket, :catalog_file, entry.ref)
    end)
  end

  defp close_modal(socket) do
    socket
    |> clear_uploads()
    |> assign(
      modal: nil,
      confirmation: nil,
      editing: nil,
      model: nil,
      edit_choices: %{},
      form: nil,
      error: nil,
      json: "",
      review: nil,
      transfer: []
    )
  end

  defp editor(socket, modal, row) do
    model =
      case modal do
        :add -> %{}
        :edit -> row.model
        :copy -> ClientCatalog.copy_model(row)
      end

    destination =
      if modal == :copy,
        do: hd(ClientCatalog.clients() -- [socket.assigns.client]),
        else: socket.assigns.client

    choices =
      if modal == :copy, do: ClientCatalog.choices(destination), else: socket.assigns.choices

    assign(socket,
      modal: modal,
      editing: if(modal == :edit, do: row.entry),
      qualified: modal == :copy and row.imported,
      destination: destination,
      edit_choices: choices,
      model: model,
      form: to_form(ModelCatalogForm.params(model), as: "model"),
      error: nil
    )
  end

  defp review(socket, destination, models) do
    case ClientCatalog.review(destination, models) do
      {:ok, plan} ->
        assign(socket, destination: destination, review: plan, error: nil)

      {:error, reason} ->
        assign(socket, destination: destination, review: nil, error: error_message(reason))
    end
  end

  defp row_action(socket, "edit", row), do: editor(socket, :edit, row)
  defp row_action(socket, "copy", row), do: editor(socket, :copy, row)

  defp row_action(socket, action, row) do
    assign(socket,
      modal: :confirm,
      confirmation: %{token: Ecto.UUID.generate(), action: action, row: row}
    )
  end

  defp apply_row_action(socket, action, row) do
    result =
      if action == "toggle",
        do: CodexCatalog.toggle(row.entry),
        else: CodexCatalog.delete(row.entry)

    case result do
      {:ok, entry} ->
        if entry.catalog == :codex,
          do: Audit.record("codex_catalog.#{action}", "codex_catalog_entry", entry.id),
          else: Audit.record("model_catalog.#{action}", "model_catalog_entry", entry.id)

        load(socket)

      {:error, %Ecto.Changeset{} = changeset} ->
        socket |> load() |> put_flash(:error, error_message(changeset))

      {:error, _} ->
        socket
        |> load()
        |> put_flash(
          :error,
          dgettext("errors", "Could not change this model. Check the route and try again.")
        )
    end
  end

  defp error_message(%Ecto.Changeset{errors: errors}) do
    if Keyword.has_key?(errors, :public_model_id),
      do: dgettext("errors", "This catalog already contains that model ID."),
      else: dgettext("errors", "This model has changed. Refresh before editing it again.")
  end

  defp error_message(:invalid_catalog),
    do: dgettext("errors", "Provide Codex JSON with a non-empty models array.")

  defp error_message(:too_large), do: dgettext("errors", "Choose a valid JSON file up to 4 MB.")

  defp error_message(:conflict),
    do: dgettext("errors", "The destination catalog changed. Review the import again.")

  defp error_message(:invalid_route),
    do: dgettext("errors", "Select an available model ID or alias for this catalog.")

  defp error_message(:default_reasoning_level),
    do: dgettext("errors", "The default effort must be one of the listed reasoning efforts.")

  defp error_message(:slug), do: dgettext("errors", "Choose a model ID without spaces.")

  defp error_message(:display_name),
    do:
      dgettext(
        "errors",
        "Enter a display name of up to 255 characters for Synapsis, or keep the route default."
      )

  defp error_message(:input_modalities), do: dgettext("errors", "Select at least one input type.")

  defp error_message(:extensions),
    do: dgettext("errors", "Enter a JSON object containing only additional model fields.")

  defp error_message({:json_object, field}),
    do: dgettext("errors", "Enter a JSON object for %{field} or leave it blank.", field: field)

  defp error_message({:json_list, "service_tiers"}),
    do: dgettext("errors", "Enter a JSON array of objects for service_tiers.")

  defp error_message({:json_list, field}),
    do: dgettext("errors", "Enter a JSON array of names for %{field}.", field: field)

  defp error_message({:duplicate, slug}),
    do: dgettext("errors", "Duplicate model ID in this import: %{slug}", slug: slug)

  defp error_message({:unavailable, slug}),
    do: dgettext("errors", "No compatible route for %{slug} in this catalog.", slug: slug)

  defp error_message({:invalid_model, index, :invalid_text}),
    do: dgettext("errors", "Model %{index} contains a null character.", index: index)

  defp error_message({:invalid_model, index, field}),
    do: dgettext("errors", "Model %{index} has an invalid %{field}.", index: index, field: field)

  defp error_message(field), do: dgettext("errors", "Check the value of %{field}.", field: field)

  defp status_label(:published), do: dgettext("admin", "Published")
  defp status_label(:hidden), do: dgettext("admin", "Hidden")
  defp status_label(:unavailable), do: dgettext("admin", "Unavailable")
  defp status_color(:published), do: "success"
  defp status_color(:hidden), do: "neutral"
  defp status_color(:unavailable), do: "warning"

  defp bulk_tools(assigns) do
    ~H"""
    <div class="flex shrink-0 items-center gap-1">
      <.dm_tooltip :let={attrs} content={dgettext("admin", "Copy selected to another catalog")} position="bottom">
        <.dm_btn {attrs} id="catalog-copy-selected" type="button" variant="outline" size="sm" shape="square"
          aria-label={dgettext("admin", "Copy selected to another catalog")} phx-click={JS.push("copy-selected") |> JS.push_focus()}
          disabled={@busy != nil or MapSet.size(@selected) == 0}>
          <.dm_icon name="ui:copy" class="h-4 w-4"/>
        </.dm_btn>
      </.dm_tooltip>
    </div>
    """
  end

  defp tools(assigns) do
    ~H"""
    <div id="catalog-toolbar" class="flex shrink-0 items-center gap-1">
      <.dm_tooltip :if={@client == :codex} :let={attrs} content={dgettext("admin", "Codex provider")} position="bottom">
        <.dm_btn {attrs} id="catalog-provider" type="button" variant="outline" size="sm" shape="square"
          aria-label={dgettext("admin", "Configure Codex providers")} phx-click={JS.push("open-providers") |> JS.push_focus()} disabled={@busy != nil}>
          <.dm_icon name="ui:settings" class="h-4 w-4"/>
        </.dm_btn>
      </.dm_tooltip>
      <% export_label = if MapSet.size(@selected) > 0, do: dgettext("admin", "Export selected models"), else: dgettext("admin", "Export all saved models") %>
      <.dm_tooltip :let={attrs} content={export_label} position="bottom">
        <.dm_btn {attrs} id="catalog-export" type="button" variant="outline" size="sm" shape="square"
          aria-label={export_label} phx-click="export" disabled={@saved_count == 0 or @busy != nil}>
          <.dm_icon name="ui:download" class="h-4 w-4"/>
        </.dm_btn>
      </.dm_tooltip>
      <.dm_tooltip :let={attrs} content={dgettext("admin", "Import JSON")} position="bottom">
        <.dm_btn {attrs} id="catalog-import" type="button" variant="outline" size="sm" shape="square"
          aria-label={dgettext("admin", "Import JSON")} phx-click={JS.push("open-import") |> JS.push_focus()} disabled={@busy != nil}>
          <.dm_icon name="ui:upload" class="h-4 w-4"/>
        </.dm_btn>
      </.dm_tooltip>
      <.dm_tooltip :let={attrs} content={dgettext("admin", "Add model")} position="bottom">
        <.dm_btn {attrs} id="catalog-add" type="button" variant="primary" size="sm" shape="square"
          aria-label={dgettext("admin", "Add model")} phx-click={JS.push("add") |> JS.push_focus()} disabled={@busy != nil}>
          <.dm_icon name="ui:add" class="h-4 w-4"/>
        </.dm_btn>
      </.dm_tooltip>
    </div>
    """
  end

  defp endpoint(assigns) do
    assigns =
      assign(assigns,
        url: Backplane.WebOrigins.api_url(api_path(assigns.client, :openai_responses))
      )

    ~H"""
    <div class="flex flex-wrap items-center justify-between gap-x-4 gap-y-2">
      <div class="flex min-w-0 items-center gap-2">
        <.dm_badge variant="neutral" soft size="sm">GET</.dm_badge>
        <code id="catalog-url" class="min-w-0 break-all text-xs">{@url}</code>
        <.dm_tooltip :let={attrs} content={dgettext("admin", "Copy URL")} position="bottom">
          <.dm_btn {attrs} id="catalog-copy-url" type="button" variant="ghost" size="xs" shape="square"
            aria-label={dgettext("admin", "Copy catalog URL")} phx-click={JS.dispatch("phx:copy-to-clipboard", detail: %{text: @url})}>
            <.dm_icon name="ui:copy" class="h-4 w-4"/>
          </.dm_btn>
        </.dm_tooltip>
      </div>
      <div class="flex items-center gap-3">
        <span id="catalog-counts" class="text-xs text-on-surface-variant">
          {dgettext("admin", "%{saved} saved · %{published} published", saved: @saved_count, published: @published_count)}
        </span>
        <.dm_modal id="catalog-preview-dialog" size="xl">
          <:trigger :let={id}>
            <.dm_btn id="catalog-preview" type="button" size="sm" variant="outline" command="show-modal" commandfor={id} phx-click="preview">
              <.dm_icon name="ui:code-block" class="h-4 w-4" /> {dgettext("admin", "Preview JSON")}
            </.dm_btn>
          </:trigger>
          <:title>{dgettext("admin", "Published %{name} catalog", name: @name)}</:title>
          <:body class="space-y-5">
            <p :if={@preview == []}>{dgettext("admin", "Loading preview…")}</p>
            <div :for={{protocol, json} <- @preview} class="min-w-0 space-y-2">
              <div class="flex items-center justify-between gap-2">
                <code class="min-w-0 break-all text-xs">GET {api_path(@client, protocol)}</code>
                <.dm_tooltip :let={attrs} content={dgettext("admin", "Copy JSON")} position="bottom">
                  <.dm_btn {attrs} id={"copy-json-#{protocol}"} type="button" size="xs" variant="outline" shape="square"
                    aria-label={dgettext("admin", "Copy %{protocol} JSON", protocol: protocol_name(protocol))}
                    phx-click="copy-json" phx-value-protocol={protocol}>
                    <.dm_icon name="ui:copy" class="h-4 w-4"/>
                  </.dm_btn>
                </.dm_tooltip>
              </div>
              <pre id={"catalog-preview-#{protocol}"} class="max-h-[48vh] overflow-auto rounded-lg bg-surface-container p-4 text-on-surface text-xs whitespace-pre-wrap break-all">{json}</pre>
            </div>
          </:body>
          <:footer>
            <.dm_btn id="catalog-preview-close" type="button" variant="outline" command="close" commandfor="catalog-preview-dialog">{dgettext("common", "Close")}</.dm_btn>
          </:footer>
        </.dm_modal>
      </div>
    </div>
    """
  end

  defp codex_sources(assigns) do
    ~H"""
    <.dm_modal id="catalog-provider-dialog" size="lg" phx-hook="OpenAIServiceModal" phx-remove={JS.pop_focus()}>
      <:title>{dgettext("admin", "Codex provider")}</:title>
      <:body>
        <section id="catalog-providers" class="min-w-0 space-y-4">
          <p :if={Phoenix.Flash.get(@flash, :error)} role="alert" class="break-words text-sm text-error">{Phoenix.Flash.get(@flash, :error)}</p>
          <p :if={Phoenix.Flash.get(@flash, :info)} role="status" class="text-sm text-success">{Phoenix.Flash.get(@flash, :info)}</p>
          <p :if={@busy != nil} role="status" class="text-sm text-on-surface-variant">{dgettext("admin", "Updating Codex models…")}</p>
          <.form :if={@providers != []} for={%{}} as={:import} id="codex-provider-import-form" phx-change="select_provider" phx-submit="import"
            class="flex min-w-0 flex-col gap-3 sm:flex-row sm:items-end">
            <.dm_select id="codex-import-provider" name="import[provider_id]" label={dgettext("admin", "Import models from")} value={@import_provider_id}
              class="min-w-0 flex-1" prompt={dgettext("admin", "Select a Codex provider")}
              options={Enum.map(@providers, &{&1.id, &1.name})} disabled={@busy != nil} autofocus />
            <.dm_btn id="codex-provider-submit" type="submit" variant="primary" disabled={@busy != nil or @import_provider_id == ""}>
              {if match?({:import, _}, @busy), do: dgettext("admin", "Importing…"), else: dgettext("admin", "Import Models")}
            </.dm_btn>
          </.form>
          <p :if={@providers == []} class="text-sm text-on-surface-variant">
            {dgettext("admin", "To import a provider snapshot, configure an OpenAI Codex provider.")}
            <.dm_link navigate={~p"/llama/providers"}>{dgettext("navigation", "Providers")}</.dm_link>
          </p>
          <div :for={row <- @provider_rows} class="flex min-w-0 items-center gap-2 rounded-md bg-surface-container px-3 py-2">
            <span class="min-w-0 flex-1 break-all text-sm">{row.provider.name}</span>
            <span class="whitespace-nowrap text-xs text-on-surface-variant">{dgettext("admin", "%{count} saved", count: row.count)}</span>
            <.dm_tooltip :let={attrs} content={dgettext("admin", "Refresh Models")} position="bottom">
              <.dm_btn {attrs} id={"refresh-codex-provider-#{row.provider.id}"} type="button" size="xs" shape="square" variant="ghost"
                aria-label={dgettext("admin", "Refresh %{name} models", name: row.provider.name)}
                phx-click="refresh_provider" phx-value-id={row.provider.id} disabled={@busy != nil}>
                <.dm_icon name="ui:refresh" class={["h-4 w-4", @busy == {:refresh, row.provider.id} && "animate-spin"]} />
              </.dm_btn>
            </.dm_tooltip>
          </div>
        </section>
      </:body>
      <:footer>
        <.dm_btn id="catalog-provider-close" type="button" variant="ghost" command="close" commandfor="catalog-provider-dialog">{dgettext("common", "Close")}</.dm_btn>
      </:footer>
    </.dm_modal>
    """
  end

  defp confirmation_dialog(assigns) do
    confirmation = assigns.confirmation

    label =
      cond do
        confirmation.action == "delete" -> dgettext("common", "Remove")
        confirmation.row.entry.enabled -> dgettext("common", "Disable")
        true -> dgettext("common", "Enable")
      end

    assigns = assign(assigns, :action_label, label)

    ~H"""
    <.dm_modal id="catalog-confirm-dialog" phx-hook="OpenAIServiceModal"
      phx-remove={JS.dispatch("click", to: "#catalog-confirm-dialog .dialog-close") |> JS.pop_focus()}>
      <:title><span class="break-all">{@action_label}: {wrap_id(@confirmation.row.entry.public_model_id)}</span></:title>
      <:body class="break-words">
        <p :if={@confirmation.action == "delete"}>
          {dgettext("admin", "Remove %{name} from the %{catalog} catalog? Other catalogs and the underlying route are unchanged.", name: @confirmation.row.entry.public_model_id, catalog: @name)}
        </p>
        <p :if={@confirmation.action == "toggle" and @confirmation.row.entry.enabled}>
          {dgettext("admin", "Disable %{name} in the %{catalog} catalog? It will no longer be published to this client.", name: @confirmation.row.entry.public_model_id, catalog: @name)}
        </p>
        <p :if={@confirmation.action == "toggle" and not @confirmation.row.entry.enabled}>
          {dgettext("admin", "Enable %{name} in the %{catalog} catalog? It will be published when its route is available.", name: @confirmation.row.entry.public_model_id, catalog: @name)}
        </p>
      </:body>
      <:footer>
        <.dm_btn id="catalog-confirm-cancel" type="button" variant="ghost" command="close" commandfor="catalog-confirm-dialog" autofocus>{dgettext("common", "Cancel")}</.dm_btn>
        <.dm_btn id="catalog-confirm-action" type="button" variant={if @confirmation.action == "delete", do: "error", else: "primary"}
          phx-click="confirm-action" phx-value-token={@confirmation.token} phx-disable-with={dgettext("admin", "Applying…")} disabled={@busy != nil}>
          {@action_label}
        </.dm_btn>
      </:footer>
    </.dm_modal>
    """
  end

  defp transfer_dialog(assigns) do
    ~H"""
    <.dm_modal id="catalog-import-dialog" size="lg" phx-hook="OpenAIServiceModal"
      phx-remove={JS.dispatch("click", to: "#catalog-import-dialog .dialog-close") |> JS.pop_focus()}>
      <:title>
        {if @modal == :transfer, do: dgettext("admin", "Copy selected models"), else: dgettext("admin", "Import into %{name}", name: @name)}
      </:title>
      <:body class="space-y-4">
        <p :if={@error} role="alert" class="break-all text-sm text-error">{@error}</p>
        <form :if={@modal == :transfer} id="catalog-destination-form" phx-change="change-destination">
          <p :if={@qualified} class="mb-2 text-sm text-on-surface-variant">
            {dgettext("admin", "Codex provider models use their full route IDs so these copies work independently.")}
          </p>
          <.dm_select id="catalog-destination" name="destination" value={@destination} autofocus
            label={dgettext("admin", "Destination catalog")} options={Enum.reject(@catalogs, &(elem(&1, 0) == @client))}/>
        </form>
        <form :if={@modal == :import and @review == nil} id="catalog-import-form" phx-change="import-change" phx-submit="review-import" class="space-y-4">
          <div class="space-y-2">
            <label for={@uploads.catalog_file.ref} class="text-sm font-medium">{dgettext("admin", "Codex JSON file (up to 4 MB)")}</label>
            <.live_file_input upload={@uploads.catalog_file} class="file-input w-full" />
            <div :for={entry <- @uploads.catalog_file.entries} class="flex min-w-0 items-center gap-2 text-sm">
              <span class="min-w-0 break-all">{entry.client_name}</span>
              <span :if={upload_errors(@uploads.catalog_file, entry) != []} class="text-error">{dgettext("errors", "Invalid file or size.")}</span>
              <.dm_btn type="button" variant="ghost" size="xs" phx-click="remove-file">{dgettext("common", "Remove")}</.dm_btn>
            </div>
          </div>
          <.dm_textarea id="catalog-json" name="json" phx-debounce="300" spellcheck="false" label={dgettext("admin", "Or paste a catalog")} rows={7} autofocus
            value={@json} placeholder={~s({"models": [{"slug": "provider/model"}]})} />
        </form>
        <div :if={@review} id="catalog-import-review" class="space-y-2">
          <p class="text-sm font-medium">
            {dgettext("admin", "%{new} new · %{skipped} already saved", new: length(@review.new), skipped: length(@review.skipped))}
          </p>
          <div class="max-h-64 overflow-y-auto divide-y divide-outline-variant">
            <div :for={model <- @review.new} class="flex items-center justify-between gap-2 py-2">
              <code class="break-all text-xs">{model["slug"]}</code>
              <.dm_badge soft size="sm" variant="success">{dgettext("common", "Add")}</.dm_badge>
            </div>
            <div :for={model <- @review.skipped} class="flex items-center justify-between gap-2 py-2">
              <code class="break-all text-xs">{model["slug"]}</code>
              <.dm_badge soft size="sm" variant="neutral">{dgettext("admin", "Skip")}</.dm_badge>
            </div>
          </div>
          <p class="text-sm text-on-surface-variant">{dgettext("admin", "New models are enabled. Existing models keep their settings.")}</p>
        </div>
      </:body>
      <:footer>
        <.dm_btn id="catalog-import-cancel" type="button" variant="ghost" phx-click="cancel">{dgettext("common", "Cancel")}</.dm_btn>
        <.dm_btn :if={@modal == :import and @review} type="button" id="catalog-back" variant="outline" phx-click="back-to-import">{dgettext("common", "Back")}</.dm_btn>
        <.dm_btn :if={@modal == :import and @review == nil} id="catalog-review" type="submit" form="catalog-import-form" variant="primary"
          phx-disable-with={dgettext("admin", "Checking…")}>{dgettext("admin", "Review import")}</.dm_btn>
        <.dm_btn :if={@review} id="catalog-apply" type="button" variant="primary" phx-click="apply-import"
          disabled={@review.new == []} phx-disable-with={dgettext("common", "Saving…")}>
          {dgettext("admin", "Add to %{name}", name: @catalogs[@destination])}
        </.dm_btn>
      </:footer>
    </.dm_modal>
    """
  end

  defp actions(assigns) do
    assigns =
      assign(assigns, enabled: assigns.row.entry.enabled, slug: assigns.row.entry.public_model_id)

    ~H"""
    <div class="flex items-center justify-center">
      <.dm_tooltip :let={attrs} content={dgettext("common", "Edit")} position="bottom">
        <.dm_btn {attrs} id={"catalog-edit-#{@row.id}"} type="button" shape="circle" size="xs" variant="ghost"
          phx-click={JS.push("edit") |> JS.push_focus()} phx-value-id={@row.id} disabled={@busy != nil}
          aria-label={dgettext("admin", "Edit %{name}", name: @slug)}>
          <.dm_icon name="ui:edit" class="h-4 w-4"/>
        </.dm_btn>
      </.dm_tooltip>
      <.dm_tooltip :let={attrs} content={if @enabled, do: dgettext("common", "Disable"), else: dgettext("common", "Enable")} position="bottom">
        <.dm_btn {attrs} id={"catalog-toggle-#{@row.id}"} type="button" shape="circle" size="xs" variant="ghost"
          phx-click={JS.push("toggle") |> JS.push_focus()} phx-value-id={@row.id} disabled={@busy != nil or (not @enabled and @row.status == :unavailable)}
          aria-label={if @enabled, do: dgettext("admin", "Disable %{name}", name: @slug), else: dgettext("admin", "Enable %{name}", name: @slug)}>
          <.dm_icon name={if @enabled, do: "ui:disable", else: "ui:enable"} class="h-4 w-4"/>
        </.dm_btn>
      </.dm_tooltip>
      <.dm_tooltip :let={attrs} content={dgettext("admin", "Copy model")} position="bottom">
        <.dm_btn {attrs} id={"catalog-copy-#{@row.id}"} type="button" shape="circle" size="xs" variant="ghost"
          phx-click={JS.push("copy") |> JS.push_focus()} phx-value-id={@row.id} disabled={@busy != nil}
          aria-label={dgettext("admin", "Copy %{name}", name: @slug)}>
          <.dm_icon name="ui:copy" class="h-4 w-4"/>
        </.dm_btn>
      </.dm_tooltip>
      <.dm_tooltip :let={attrs} content={dgettext("common", "Remove")} position="bottom">
        <.dm_btn {attrs} id={"catalog-delete-#{@row.id}"} type="button" shape="circle" size="xs" variant="ghost" class="text-error"
          phx-click={JS.push("delete") |> JS.push_focus()} phx-value-id={@row.id} disabled={@busy != nil}
          aria-label={dgettext("admin", "Remove %{name}", name: @slug)}>
          <.dm_icon name="ui:trash" class="h-4 w-4"/>
        </.dm_btn>
      </.dm_tooltip>
    </div>
    """
  end

  @impl true
  def render(assigns) do
    ~H"""
    <section class="w-full min-w-0 space-y-5">
      <header class="space-y-2">
        <div class="flex items-center justify-between gap-2">
          <h1 class="min-w-0 text-xl font-bold sm:text-3xl">{dgettext("navigation", "Model Catalog")}</h1>
          {bulk_tools(assigns)}
        </div>
        <p class="text-sm text-on-surface-variant">
          {dgettext("admin", "Choose which models each client discovers. Changes to one catalog leave the others untouched.")}
        </p>
      </header>
      <nav id="model-catalog-tabs" aria-label={dgettext("admin", "Client catalogs")} class="tabs tabs-lifted flex-wrap">
        <.link :for={{client, label} <- @catalogs} id={"catalog-tab-#{client}"} navigate={catalog_path(client)}
          class={["tab", @client == client && "tab-active"]} aria-current={if client == @client, do: "page"}>
          {label}
        </.link>
      </nav>
      {endpoint(assigns)}
      <%= if @client == :codex and @modal == :providers do %>
        {codex_sources(assigns)}
      <% end %>
      <div :if={@saved_count == 0} id="catalog-empty" class="space-y-2 rounded-lg border border-dashed border-outline-variant px-4 py-8 text-center">
        <h2 class="font-semibold">{dgettext("admin", "No saved %{name} models", name: @name)}</h2>
        <p class="text-sm text-on-surface-variant">
          {dgettext("admin", "Add a model, import Codex JSON or copy models from another catalog.")}
        </p>
        <.dm_link :if={map_size(@choices) == 0} navigate={~p"/llama/llm"}>{dgettext("admin", "Configure LLM models")}</.dm_link>
      </div>
      <div class="min-w-0 overflow-x-auto">
        <.admin_data_grid id="model-catalog-table" data={@rows} hover zebra server_page show_empty
          keyword_field="q" filter_event="filter" filter_values={%{"q" => @q, "protocol" => @filters, "status" => @statuses}}>
          <:toolbar>{tools(assigns)}</:toolbar>
          <:col :let={row} id="selection" header={selection_header(assigns)} pin="left" width={40} label={dgettext("admin", "Select")}>
            <.dm_checkbox id={"catalog-model-#{row.id}"} name="model" hidden_input={false} size="sm"
              data-grid-row-id={row.id} aria-label={dgettext("admin", "Select %{name}", name: row.entry.public_model_id)}
              checked={MapSet.member?(@selected, row.id)} phx-click="select" phx-value-id={row.id}/>
          </:col>
          <:col :let={row} id="model" label={dgettext("admin", "Model ID")} width={116} pin="left">
            <code class="text-xs">{wrap_id(row.entry.public_model_id)}</code>
          </:col>
          <:col :let={row} label={dgettext("admin", "Display name")}>
            {row.model["display_name"] || row.entry.display_name || "—"}
          </:col>
          <:col :let={row} label={dgettext("admin", "Status")} width={104} filter_field="status"
            filter_options={enum_options(Enum.map([:published, :hidden, :unavailable], &{&1, status_label(&1)}))}>
            <.dm_badge variant={status_color(row.status)} soft size="sm">{status_label(row.status)}</.dm_badge>
          </:col>
          <:col :let={row} label={dgettext("admin", "Context")} width={94}>{row.model["context_window"] || "—"}</:col>
          <:col :let={row} label={dgettext("admin", "Priority")} width={76}>{row.entry.priority}</:col>
          <:col :let={row} label={dgettext("admin", "Protocol")} width={154} filter_field="protocol"
            filter_options={enum_options(Enum.map(@protocols, &{&1, protocol_name(&1)}))}>
            <span :for={protocol <- row.protocols} class="block">{protocol_name(protocol)}</span>
          </:col>
          <:col :if={@client == :codex} :let={row} label={dgettext("admin", "Source model")} width={134}>
            <code class="text-xs">{wrap_id(row.entry.source_model)}</code>
          </:col>
          <:col :let={row} label={dgettext("admin", "Reasoning")} width={123}>
            {if row.model["supported_reasoning_levels"] in [nil, []], do: "—", else: ModelCatalogForm.efforts(row.model)}
          </:col>
          <:col :let={row} label={dgettext("common", "Actions")} pin="right" width={112}>
            <.actions row={row} busy={@busy}/>
          </:col>
        </.admin_data_grid>
        <p :if={@saved_count > 0 and @total == 0} class="text-sm">{dgettext("admin", "No models match the current search.")}</p>
      </div>
      <Pagination.pagination :if={@saved_count > 0} id="catalog-pagination" selected_count={MapSet.size(@selected)}
        page={@page} page_size={@page_size} total={@total} refresh_disabled={@busy != nil}/>
      <ModelCatalogForm.editor :if={@modal in [:add, :edit, :copy]} modal={@modal} form={@form}
        error={@error} qualified={@qualified} routes={Enum.sort_by(Map.values(@edit_choices), & &1.id)}
        destination={@destination} destinations={@catalogs}/>
      <%= if @modal in [:import, :transfer] do %>
        {transfer_dialog(assigns)}
      <% end %>
      <%= if @modal == :confirm do %>
        {confirmation_dialog(assigns)}
      <% end %>
    </section>
    """
  end

  # Prefer wrapping at provider and model boundaries without changing copied text.
  defp wrap_id(id), do: id |> String.split("/") |> Enum.intersperse(Phoenix.HTML.raw("/<wbr>"))
end
