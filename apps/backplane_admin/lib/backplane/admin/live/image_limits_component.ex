defmodule Backplane.Admin.ImageLimitsComponent do
  use Backplane.Admin, :live_component
  alias Backplane.Settings

  @fields [
    {"concurrency", "Concurrent operations", 1, 32},
    {"owner_concurrency", "Concurrent operations per owner", 1, 32},
    {"queue_limit", "Queued operations", 1, 1000},
    {"reference_limit", "Reference images per operation", 0, 5},
    {"upload_max_bytes", "Upload limit (bytes)", 1, 134_217_728},
    {"output_max_bytes", "Original output limit (bytes)", 1, 134_217_728},
    {"max_pixels", "Decoded pixel limit", 1, 64_000_000},
    {"preview_max_bytes", "Encoded preview limit (bytes)", 512, 8_388_608},
    {"resource_max_bytes", "Encoded MCP resource limit (bytes)", 512, 8_388_608},
    {"asset_days", "Asset retention (days)", 1, 3650},
    {"operation_days", "Operation and idempotency retention (days)", 90, 3650}
  ]

  @impl true
  def update(assigns, socket),
    do:
      {:ok,
       socket
       |> assign(assigns)
       |> assign_new(:editing, fn -> false end)
       |> assign_new(:error, fn -> nil end)
       |> load()}

  defp load(socket) do
    values = Map.new(@fields, fn {key, _, _, _} -> {key, Settings.get("image." <> key)} end)
    assign(socket, fields: @fields, values: values, form: to_form(values, as: :limits))
  end

  @impl true
  def handle_event("edit", _, socket), do: {:noreply, assign(socket, editing: true, error: nil)}

  def handle_event("cancel", _, socket),
    do: {:noreply, socket |> assign(editing: false, error: nil) |> load()}

  def handle_event("save", %{"limits" => params}, socket) do
    result =
      Enum.reduce_while(@fields, %{}, fn {key, label, min, max}, values ->
        case parse_number(params[key]) do
          {n, ""} when n >= min and n <= max -> {:cont, Map.put(values, "image." <> key, n)}
          _ -> {:halt, "#{label} must be between #{min} and #{max}."}
        end
      end)

    cond do
      is_binary(result) ->
        {:noreply, assign(socket, error: result, form: to_form(params, as: :limits))}

      Settings.set_many(result) == :ok ->
        Backplane.Admin.Audit.record("images.update_limits", "managed_service", "image")
        {:noreply, socket |> assign(editing: false, error: nil) |> load()}

      true ->
        {:noreply, assign(socket, error: dgettext("errors", "Settings could not be saved"))}
    end
  end

  defp parse_number(value) when is_binary(value), do: Integer.parse(value)
  defp parse_number(_), do: :error

  @impl true
  def render(assigns) do
    ~H"""
    <section id={@id} class="w-full min-w-0 space-y-3">
      <.dm_settings_list>
        <.dm_settings_section id={@id <> "-settings"} title={dgettext("admin", "Managed image limits")}
          description={dgettext("admin", "Assets expire after %{days} days. Operation receipts and idempotency keys expire after %{operations} days.", days: @values["asset_days"], operations: @values["operation_days"])}>
          <.dm_settings_tile :for={{key, label, _minimum, _maximum} <- @fields} title={label}>
            {@values[key]}
          </.dm_settings_tile>
          <.dm_settings_tile title={dgettext("admin", "Limit settings")}>
            <.dm_btn id="edit-image-limits" type="button" variant="outline" size="sm" phx-click={JS.push("edit", target: @myself) |> JS.push_focus()}>{dgettext("admin", "Edit limits")}</.dm_btn>
          </.dm_settings_tile>
        </.dm_settings_section>
      </.dm_settings_list>
      <.dm_modal :if={@editing} id="image-limits-modal" phx-hook="OpenAIServiceModal" phx-remove={JS.pop_focus()}>
        <:title>{dgettext("admin","Edit image limits")}</:title>
        <:body>
          <.form for={@form} id="image-limits-form" phx-submit="save" phx-target={@myself} class="space-y-4">
            <p :if={@error} role="alert" class="text-error">{@error}</p>
            <.dm_settings_list>
              <.dm_settings_section id="image-limit-fields" title={dgettext("admin", "Limits")} heading_level={3}>
                <.dm_settings_tile :for={{key, label, min, max} <- @fields} title={label}>
                  <.dm_input field={@form[key]} label={label} label_class="sr-only" type="number"
                    min={min} max={max} autofocus={key == "concurrency"} required />
                </.dm_settings_tile>
              </.dm_settings_section>
            </.dm_settings_list>
            <div class="flex gap-2">
              <.dm_btn type="button" phx-click="cancel" phx-target={@myself}>{dgettext("common","Cancel")}</.dm_btn>
              <.dm_btn type="submit" variant="primary" phx-disable-with={dgettext("common","Saving…")}>{dgettext("common","Save")}</.dm_btn>
            </div>
          </.form>
        </:body>
      </.dm_modal>
    </section>
    """
  end
end
