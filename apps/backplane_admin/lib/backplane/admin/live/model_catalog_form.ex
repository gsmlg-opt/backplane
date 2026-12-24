defmodule Backplane.Admin.ModelCatalogForm do
  @moduledoc "Edit client-visible model descriptors without overriding unchanged route defaults."
  use Backplane.Admin, :html

  @text_fields ~w(slug display_name description default_reasoning_level shell_type visibility
    default_reasoning_summary default_verbosity apply_patch_tool_type web_search_tool_type
    web_search_provider default_service_tier base_instructions comp_hash auto_review_model_override
    model_specialty tool_mode multi_agent_version multi_agent_reasoning_effort)
  @numbers ~w(priority context_window max_context_window auto_compact_token_limit effective_context_window_percent)
  @flags ~w(supported_in_api supports_reasoning_summary_parameter supports_reasoning_effort_updates
    support_verbosity include_skills_usage_instructions include_plugin_usage_instructions
    include_apps_usage_instructions supports_image_detail_original supports_search_tool
    supports_experimental_context use_responses_lite node_repl_auto_review_required node_repl_disabled)
  @objects ~w(model_messages available_access_programs availability_nux upgrade)
  @lists ~w(experimental_supported_tools service_tiers additional_speed_tiers)
  @fields @text_fields ++ @numbers ++ @flags ++ @objects ++ @lists
  @descriptor_keys @fields ++ ~w(input_modalities supported_reasoning_levels truncation_policy)

  def params(model) do
    policy = model["truncation_policy"] || %{}

    @fields
    |> Map.new(&{&1, form_value(&1, model[&1])})
    |> Map.merge(%{
      "input_modalities" => model["input_modalities"] || ["text"],
      "supported_reasoning_levels" => efforts(model),
      "effort_descriptions" => descriptions(model),
      "truncation_mode" => policy["mode"] || "bytes",
      "truncation_limit" => to_string(policy["limit"] || 10_000),
      "extensions" => Formata.JSON.encode!(Map.drop(model, @descriptor_keys), pretty: true)
    })
  end

  defp form_value("priority", nil), do: "100"
  defp form_value("effective_context_window_percent", nil), do: "95"
  defp form_value("supported_in_api", nil), do: "true"
  defp form_value(key, nil) when key in @flags, do: "false"
  defp form_value(key, nil) when key in @lists, do: "[]"
  defp form_value(_key, nil), do: ""

  defp form_value(key, value)
       when key in @objects or key in @lists or is_map(value) or is_list(value),
       do: Formata.JSON.encode!(value, pretty: true)

  defp form_value(_key, value), do: to_string(value)

  def efforts(%{"supported_reasoning_levels" => levels}) when is_list(levels),
    do: Enum.map_join(levels, ", ", &effort/1)

  def efforts(_), do: ""

  defp effort(%{"effort" => name}) when is_binary(name), do: name
  defp effort(name) when is_binary(name), do: name
  defp effort(_), do: ""

  defp descriptions(model) do
    for %{"effort" => name} = level <- model["supported_reasoning_levels"] || [],
        is_binary(name),
        into: %{},
        do: {effort_key(name), level["description"] || ""}
  end

  defp effort_key(name), do: Base.url_encode64(name, padding: false)

  def apply_changes(model, params) do
    original = params(model)

    changes =
      params
      |> Map.take(Map.keys(original))
      |> Map.reject(fn {key, value} -> value == original[key] end)

    with {:ok, result} <- apply_fields(model, changes),
         {:ok, result} <- apply_extensions(result, changes),
         {:ok, result} <- apply_truncation(result, changes, original) do
      result = apply_inputs(result, changes, original)
      {:ok, apply_efforts(result, changes, original)}
    end
  end

  defp apply_fields(model, changes) do
    changes
    |> Map.take(@fields)
    |> Enum.reduce_while({:ok, model}, fn {key, value}, {:ok, result} ->
      case parse(key, value) do
        {:ok, nil} when key == "display_name" -> {:cont, {:ok, Map.delete(result, key)}}
        {:ok, parsed} -> {:cont, {:ok, Map.put(result, key, parsed)}}
        :error when key in @objects -> {:halt, {:error, {:json_object, key}}}
        :error when key in @lists -> {:halt, {:error, {:json_list, key}}}
        :error -> {:halt, {:error, key}}
      end
    end)
  end

  defp apply_extensions(model, %{"extensions" => value}) do
    with true <- is_binary(value),
         {:ok, fields} when is_map(fields) <- Formata.JSON.decode(value),
         false <- Enum.any?(@descriptor_keys, &Map.has_key?(fields, &1)) do
      {:ok, Map.merge(Map.take(model, @descriptor_keys), fields)}
    else
      _ -> {:error, :extensions}
    end
  end

  defp apply_extensions(model, _changes), do: {:ok, model}

  defp apply_truncation(model, changes, original)
       when is_map_key(changes, "truncation_mode") or is_map_key(changes, "truncation_limit") do
    mode = Map.get(changes, "truncation_mode", original["truncation_mode"])
    limit = Map.get(changes, "truncation_limit", original["truncation_limit"])

    case is_binary(limit) && Integer.parse(limit) do
      {number, ""} ->
        policy =
          Map.merge(model["truncation_policy"] || %{}, %{"mode" => mode, "limit" => number})

        {:ok, Map.put(model, "truncation_policy", policy)}

      _ ->
        {:error, :truncation_policy}
    end
  end

  defp apply_truncation(model, _changes, _original), do: {:ok, model}

  defp apply_inputs(model, %{"input_modalities" => values}, original) when is_list(values) do
    values = values |> Enum.reject(&(&1 == "")) |> Enum.uniq()

    if Enum.sort(values) == Enum.sort(original["input_modalities"]),
      do: model,
      else: Map.put(model, "input_modalities", values)
  end

  defp apply_inputs(model, _changes, _original), do: model

  defp apply_efforts(model, changes, original)
       when is_map_key(changes, "supported_reasoning_levels") or
              is_map_key(changes, "effort_descriptions") do
    names = Map.get(changes, "supported_reasoning_levels", original["supported_reasoning_levels"])
    existing = Map.new(model["supported_reasoning_levels"] || [], &{effort(&1), &1})
    descriptions = changes["effort_descriptions"] || %{}

    levels =
      for name <- split(names) do
        level = Map.get(existing, name, %{"effort" => name, "description" => name})
        key = effort_key(name)

        case descriptions[key] do
          value when is_binary(value) and is_map(level) ->
            if value == original["effort_descriptions"][key],
              do: level,
              else: Map.put(level, "description", value)

          _ ->
            level
        end
      end

    Map.put(model, "supported_reasoning_levels", levels)
  end

  defp apply_efforts(model, _changes, _original), do: model

  defp parse(_key, value) when not is_binary(value), do: :error

  defp parse(key, value) when key in @flags and value in ["true", "false"],
    do: {:ok, value == "true"}

  defp parse(key, _) when key in @flags, do: :error
  defp parse("base_instructions", value), do: {:ok, value}
  defp parse("effective_context_window_percent", ""), do: :error
  defp parse(key, "") when key not in @lists, do: {:ok, nil}

  defp parse(key, value) when key in @numbers do
    case Integer.parse(value) do
      {number, ""} when key == "priority" -> {:ok, number}
      {number, ""} when key == "effective_context_window_percent" and number > 100 -> :error
      {number, ""} when number in 1..9_223_372_036_854_775_807 -> {:ok, number}
      _ -> :error
    end
  end

  defp parse(key, value) when key in @objects or key in @lists do
    case Formata.JSON.decode(value) do
      {:ok, object} when key in @objects and is_map(object) ->
        {:ok, object}

      {:ok, list} when key == "service_tiers" and is_list(list) ->
        if Enum.all?(list, &is_map/1), do: {:ok, list}, else: :error

      {:ok, list} when key in @lists and is_list(list) ->
        if Enum.all?(list, &is_binary/1), do: {:ok, list}, else: :error

      _ ->
        :error
    end
  end

  defp parse(_key, value), do: {:ok, String.trim(value)}

  defp split(value) do
    value
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp section(assigns) do
    ~H"""
    <details id={@id} phx-mounted={JS.ignore_attributes(["open"])} class="min-w-0 rounded-md border border-outline-variant p-3">
      <summary class="cursor-pointer text-sm font-medium">{@title}</summary>
      <div class="mt-4 grid min-w-0 gap-4 sm:grid-cols-2">{render_slot(@inner_block)}</div>
    </details>
    """
  end

  attr(:field, Phoenix.HTML.FormField, required: true)
  attr(:label, :string, required: true)
  attr(:values, :list, required: true)
  attr(:required, :boolean, default: false)

  defp choice(assigns) do
    values = Enum.uniq(assigns.values ++ [assigns.field.value]) -- [nil, ""]
    assigns = assign(assigns, options: Enum.map(values, &{&1, &1}))

    ~H"""
    <.dm_select field={@field} label={@label} options={@options}
      prompt={if @field.value in [nil, ""] or not @required, do: dgettext("admin", "Not specified")} />
    """
  end

  # credo:disable-for-next-line Credo.Check.Design.TagTODO
  # TODO(upstream): duskmoon-dev/duskmoon-web#16 Remove explicit checked after upgrading and verifying field inference.
  # WORKAROUND(upstream): duskmoon-dev/duskmoon-web#16 The switch defaults to unchecked even for true form values.
  defp flag(assigns) do
    ~H"""
    <.dm_switch field={@field} checked={@field.value in [true, "true"]} label={@label} class="self-center" />
    """
  end

  attr(:field, Phoenix.HTML.FormField, required: true)
  attr(:label, :string, required: true)
  attr(:rows, :integer, default: 4)
  attr(:helper, :string, default: nil)

  defp json_field(assigns) do
    ~H"""
    <.dm_textarea field={@field} label={@label} rows={@rows} helper={@helper}
      textarea_class="font-mono text-sm" spellcheck="false" phx-debounce="300" />
    """
  end

  defp reasoning(assigns) do
    ~H"""
    <.section id="catalog-reasoning" title={dgettext("admin", "Reasoning and verbosity")}>
      <.dm_input field={@form[:supported_reasoning_levels]} label={dgettext("admin", "Reasoning efforts")} placeholder="low, medium, high"
        helper={dgettext("admin", "Separate levels with commas. Leave blank for none.")} />
      <.dm_input field={@form[:default_reasoning_level]} label={dgettext("admin", "Default reasoning effort")} list="catalog-efforts"
        placeholder={dgettext("admin", "Choose a listed effort")} autocomplete="off" />
      <datalist id="catalog-efforts">
        <option :for={value <- @efforts} value={value} />
      </datalist>
      <.dm_input :for={name <- @efforts} id={"catalog-effort-#{effort_key(name)}"}
        name={"model[effort_descriptions][#{effort_key(name)}]"}
        value={(@form[:effort_descriptions].value || %{})[effort_key(name)] || name}
        label={dgettext("admin", "Description for %{effort}", effort: name)} />
      <.choice field={@form[:default_reasoning_summary]} label={dgettext("admin", "Default reasoning summary")} values={~w(auto concise detailed none)} />
      <.choice field={@form[:default_verbosity]} label={dgettext("admin", "Default verbosity")} values={~w(low medium high)} />
      <.flag field={@form[:supports_reasoning_summary_parameter]} label={dgettext("admin", "Reasoning summary parameter")} />
      <.flag field={@form[:supports_reasoning_effort_updates]} label={dgettext("admin", "Reasoning effort updates")} />
      <.flag field={@form[:support_verbosity]} label={dgettext("admin", "Verbosity control")} />
    </.section>
    """
  end

  defp context_settings(assigns) do
    ~H"""
    <.section id="catalog-context" title={dgettext("admin", "Context and truncation")}>
      <.dm_input field={@form[:max_context_window]} label={dgettext("admin", "Maximum context window (tokens)")} type="number" min="1" />
      <.dm_input field={@form[:auto_compact_token_limit]} label={dgettext("admin", "Auto-compact limit (tokens)")} type="number" min="1" />
      <.dm_input field={@form[:effective_context_window_percent]} label={dgettext("admin", "Effective context window (%)")} type="number" min="1" max="100" required />
      <.dm_input field={@form[:comp_hash]} label={dgettext("admin", "Compaction hash")} spellcheck="false" />
      <.choice field={@form[:truncation_mode]} label={dgettext("admin", "Truncation unit")} values={~w(bytes tokens)} required />
      <.dm_input field={@form[:truncation_limit]} label={dgettext("admin", "Truncation limit")} type="number" min="1" required />
      <.flag field={@form[:supports_experimental_context]} label={dgettext("admin", "Experimental context")} />
    </.section>
    """
  end

  defp tools(assigns) do
    ~H"""
    <.section id="catalog-tools" title={dgettext("admin", "Tools and runtime")}>
      <.choice field={@form[:shell_type]} label={dgettext("admin", "Shell type")} values={~w(unified_exec disabled default local shell_command)} required />
      <.choice field={@form[:apply_patch_tool_type]} label={dgettext("admin", "Apply patch tool")} values={~w(freeform function)} />
      <.choice field={@form[:web_search_tool_type]} label={dgettext("admin", "Web search tool")} values={~w(text text_and_image)} />
      <.dm_input field={@form[:web_search_provider]} label={dgettext("admin", "Web search provider")} />
      <.dm_input field={@form[:tool_mode]} label={dgettext("admin", "Tool mode")} />
      <.dm_input field={@form[:auto_review_model_override]} label={dgettext("admin", "Auto-review model override")} />
      <.dm_input field={@form[:multi_agent_version]} label={dgettext("admin", "Multi-agent version")} />
      <.dm_input field={@form[:multi_agent_reasoning_effort]} label={dgettext("admin", "Multi-agent reasoning effort")} list="catalog-efforts" />
      <.flag field={@form[:supports_search_tool]} label={dgettext("admin", "Search tool")} />
      <.flag field={@form[:supports_image_detail_original]} label={dgettext("admin", "Original image detail")} />
      <.flag field={@form[:use_responses_lite]} label={dgettext("admin", "Use Responses Lite")} />
      <.flag field={@form[:node_repl_auto_review_required]} label={dgettext("admin", "Require Node REPL auto-review")} />
      <.flag field={@form[:node_repl_disabled]} label={dgettext("admin", "Disable Node REPL")} />
      <div class="sm:col-span-2">
        <.json_field field={@form[:experimental_supported_tools]} label={dgettext("admin", "Experimental tools (JSON array of names)")} rows={2} />
      </div>
    </.section>
    """
  end

  defp instructions(assigns) do
    ~H"""
    <.section id="catalog-instructions" title={dgettext("admin", "Instructions and messages")}>
      <.flag field={@form[:include_skills_usage_instructions]} label={dgettext("admin", "Include skill instructions")} />
      <.flag field={@form[:include_plugin_usage_instructions]} label={dgettext("admin", "Include plugin instructions")} />
      <.flag field={@form[:include_apps_usage_instructions]} label={dgettext("admin", "Include app instructions")} />
      <div class="space-y-4 sm:col-span-2">
        <.dm_textarea field={@form[:base_instructions]} label={dgettext("admin", "Base instructions")} rows={6} phx-debounce="300" />
        <.json_field field={@form[:model_messages]} label={dgettext("admin", "Model messages (JSON object)")} rows={6} />
      </div>
    </.section>
    """
  end

  defp access(assigns) do
    ~H"""
    <.section id="catalog-access" title={dgettext("admin", "Service tiers and availability")}>
      <.dm_input field={@form[:default_service_tier]} label={dgettext("admin", "Default service tier")} />
      <.dm_input field={@form[:model_specialty]} label={dgettext("admin", "Model specialty")} />
      <.json_field field={@form[:service_tiers]} label={dgettext("admin", "Service tiers (JSON array of objects)")} />
      <.json_field field={@form[:additional_speed_tiers]} label={dgettext("admin", "Additional speed tiers (JSON array of names)")} />
      <.json_field field={@form[:available_access_programs]} label={dgettext("admin", "Access programs (JSON object)")} />
      <.json_field field={@form[:availability_nux]} label={dgettext("admin", "Availability notice (JSON object)")} />
      <.json_field field={@form[:upgrade]} label={dgettext("admin", "Upgrade (JSON object)")} />
    </.section>
    """
  end

  def editor(assigns) do
    ~H"""
    <.dm_modal id="catalog-editor" size="xl" phx-hook="OpenAIServiceModal"
      phx-remove={JS.dispatch("click", to: "#catalog-editor .dialog-close") |> JS.pop_focus()}>
      <:title>
        <%= case @modal do %>
          <% :edit -> %>{dgettext("admin", "Edit model")}
          <% :copy -> %>{dgettext("admin", "Copy model")}
          <% :add -> %>{dgettext("admin", "Add model")}
        <% end %>
        <.dm_badge :if={@modal != :copy} variant="neutral" soft size="sm">{@destinations[@destination]}</.dm_badge>
      </:title>
      <:body>
        <.form for={@form} id="catalog-model-form" phx-change="change-model" phx-submit="save-model" class="space-y-4">
          <p :if={@error} id="catalog-editor-error" role="alert" tabindex="-1" phx-mounted={JS.focus()} class="break-words text-sm text-error">{@error}</p>
          <.dm_select :if={@modal == :copy} label={dgettext("admin", "Destination catalog")} name="destination"
            id="catalog-copy-destination" value={@destination} options={@destinations} />
          <div>
            <.dm_input field={@form[:slug]} label={dgettext("admin", "Model ID (slug)")} list="catalog-routes"
              placeholder={dgettext("admin", "Search by model ID or alias")} autocomplete="off" spellcheck="false"
              readonly={@modal == :edit} autofocus={@modal != :edit} required />
            <datalist :if={@modal != :edit} id="catalog-routes">
              <option :for={choice <- @routes} value={choice.id}>{choice.name}</option>
            </datalist>
            <p class="mt-1 text-xs text-on-surface-variant">
              <%= cond do %>
                <% @modal == :add -> %>
                  {dgettext("admin", "Choose an existing route to fill in its model settings.")}
                <% @qualified -> %>
                  {dgettext("admin", "The full route ID keeps this copy available if the Codex entry is disabled.")}
                <% true -> %>
                  {dgettext("admin", "Clients send this exact model ID when making requests.")}
              <% end %>
            </p>
          </div>
          <div class="grid gap-4 sm:grid-cols-2">
            <.dm_input field={@form[:display_name]} label={dgettext("admin", "Display name")} placeholder={dgettext("admin", "Use route name")} autofocus={@modal == :edit} />
            <.dm_input field={@form[:priority]} label={dgettext("admin", "Priority (lowest first)")} type="number" min="0" max="2147483647" required />
            <.dm_input field={@form[:context_window]} label={dgettext("admin", "Context window (tokens)")} type="number" min="1"/>
            <fieldset class="min-w-0">
              <legend class="mb-2 text-sm font-medium">{dgettext("admin", "Input types")}</legend>
              <input type="hidden" name="model[input_modalities][]" value="" />
              <div class="grid min-h-12 grid-cols-3 items-center gap-2">
                <.dm_checkbox :for={{type, label} <- [{"text", dgettext("admin", "Text")}, {"image", dgettext("admin", "Image")}, {"audio", dgettext("admin", "Audio")}]}
                  id={"catalog-input-#{type}"} name="model[input_modalities][]" value={type} label={label}
                  hidden_input={false} checked={type in @form[:input_modalities].value} size="sm"/>
              </div>
            </fieldset>
            <.choice field={@form[:visibility]} label={dgettext("admin", "Visibility")} values={~w(list hide none)} required />
            <.flag field={@form[:supported_in_api]} label={dgettext("admin", "Supported in API")} />
          </div>
          <.dm_textarea field={@form[:description]} label={dgettext("admin", "Description")} rows={2} />
          <.reasoning form={@form} efforts={split(@form[:supported_reasoning_levels].value || "")} />
          <.context_settings form={@form} />
          <.tools form={@form} />
          <.instructions form={@form} />
          <.access form={@form} />
          <.section id="catalog-extensions" title={dgettext("admin", "Additional model fields")}>
            <div class="sm:col-span-2">
              <.json_field field={@form[:extensions]} label={dgettext("admin", "Extension fields (JSON object)")}
                helper={dgettext("admin", "Use this for provider-specific fields not listed above. Remove a key to stop overriding it.")} />
            </div>
          </.section>
        </.form>
      </:body>
      <:footer>
        <.dm_btn id="catalog-editor-cancel" type="button" variant="ghost" phx-click="cancel">{dgettext("common", "Cancel")}</.dm_btn>
        <.dm_btn id="catalog-editor-save" type="submit" form="catalog-model-form" variant="primary" phx-disable-with={dgettext("common", "Saving…")}>
          {if @modal == :copy, do: dgettext("admin", "Copy to %{name}", name: @destinations[@destination]), else: dgettext("common", "Save")}
        </.dm_btn>
      </:footer>
    </.dm_modal>
    """
  end
end
