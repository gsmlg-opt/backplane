defmodule Backplane.Admin.ModelCatalogForm do
  @moduledoc "Editable Codex descriptor fields. Preserve unedited properties and effort descriptions."
  use Backplane.Admin, :html

  def params(model) do
    %{
      "slug" => model["slug"] || "",
      "display_name" => model["display_name"] || "",
      "description" => model["description"] || "",
      "priority" => to_string(model["priority"] || 100),
      "context_window" => to_string(model["context_window"]),
      "input_modalities" => model["input_modalities"] || ["text"],
      "supported_reasoning_levels" => efforts(model),
      "default_reasoning_level" => model["default_reasoning_level"] || ""
    }
  end

  def efforts(%{"supported_reasoning_levels" => levels}) when is_list(levels),
    do: Enum.map_join(levels, ", ", &effort/1)

  def efforts(_), do: ""

  defp effort(%{"effort" => name}) when is_binary(name), do: name
  defp effort(name) when is_binary(name), do: name
  defp effort(_), do: ""

  def apply_changes(model, params) do
    Enum.reduce(params(model), model, fn {key, previous}, result ->
      case Map.get(params, key, previous) do
        ^previous ->
          result

        "" when key == "display_name" ->
          Map.delete(result, key)

        values when key == "input_modalities" and is_list(values) ->
          values = values |> Enum.reject(&(&1 == "")) |> Enum.uniq()

          if Enum.sort(values) == Enum.sort(previous),
            do: result,
            else: Map.put(result, key, values)

        value when is_binary(value) ->
          Map.put(result, key, parse(key, String.trim(value), model))

        _ ->
          result
      end
    end)
  end

  defp parse("supported_reasoning_levels", value, model) do
    existing = Map.new(model["supported_reasoning_levels"] || [], &{effort(&1), &1})

    for name <- split(value),
        do: Map.get(existing, name, %{"effort" => name, "description" => name})
  end

  defp parse(key, "", _model)
       when key in ["context_window", "default_reasoning_level", "description"],
       do: nil

  defp parse(key, value, _model) when key in ["priority", "context_window"] do
    case Integer.parse(value) do
      {number, ""} -> number
      _ -> value
    end
  end

  defp parse(_key, value, _model), do: value

  defp split(value) do
    value
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  def editor(assigns) do
    ~H"""
    <.dm_modal id="catalog-editor" size="lg" phx-hook="OpenAIServiceModal" phx-remove={JS.pop_focus()}>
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
          <p :if={@error} role="alert" class="break-words text-sm text-error">{@error}</p>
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
            <.dm_input field={@form[:supported_reasoning_levels]} label={dgettext("admin", "Reasoning efforts")} placeholder="low, medium, high"
              helper={dgettext("admin", "Separate levels with commas. Leave blank for none.")}/>
            <.dm_input field={@form[:default_reasoning_level]} label={dgettext("admin", "Default reasoning effort")} list="catalog-efforts"
              placeholder={dgettext("admin", "Choose a listed effort")} autocomplete="off"/>
            <datalist id="catalog-efforts">
              <option :for={value <- split(@form[:supported_reasoning_levels].value || "")} value={value} />
            </datalist>
          </div>
          <.dm_textarea field={@form[:description]} label={dgettext("admin", "Description")} rows={2} />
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
