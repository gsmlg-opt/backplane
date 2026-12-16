defmodule Backplane.Admin.ImageSettingsLive do
  use Backplane.Admin, :live_view
  alias Backplane.Settings
  alias Backplane.LLM.OpenAI.Service

  @impl true
  def mount(_, _, socket) do
    {:ok,
     socket |> assign(current_path: "/mcp/managed/image", editing: false, error: nil) |> load()}
  end

  @impl true
  def handle_event("edit", _, socket), do: {:noreply, assign(socket, editing: true, error: nil)}

  def handle_event("cancel", _, socket),
    do: {:noreply, socket |> assign(editing: false, error: nil) |> load()}

  def handle_event("toggle", _, socket) do
    case Settings.set("image.accept_submissions", !socket.assigns.accepting) do
      :ok ->
        {:noreply,
         socket |> put_flash(:info, dgettext("admin", "Image admission updated")) |> load()}

      _ ->
        {:noreply, put_flash(socket, :error, dgettext("errors", "Settings could not be saved"))}
    end
  end

  def handle_event("save", %{"defaults" => params}, socket) do
    routes = Service.list(:images)

    with {:ok, generation} <- binding(routes, params["generate"], :image_generation_enabled),
         {:ok, edit} <- binding(routes, params["edit"], :image_edit_enabled),
         :ok <-
           Settings.set_many(%{
             "image.default_generate_service" => generation,
             "image.default_edit_service" => edit
           }) do
      Backplane.Admin.Audit.record("managed_service.update", "managed_service", "image")

      {:noreply,
       socket
       |> assign(editing: false)
       |> put_flash(:info, dgettext("admin", "Default image routes saved"))
       |> load()}
    else
      _ ->
        {:noreply,
         assign(socket,
           form: to_form(params, as: :defaults),
           error:
             dgettext(
               "errors",
               "Choose an image route with a default model and the corresponding operation enabled."
             )
         )}
    end
  end

  defp binding(_, "", _), do: {:ok, nil}

  defp binding(routes, id, flag) do
    if Enum.any?(
         routes,
         &(&1.id == id and &1.enabled and Map.fetch!(&1, flag) and is_binary(&1.default_model))
       ), do: {:ok, id}, else: :error
  end

  defp load(socket) do
    routes = Service.list(:images)

    defaults =
      Map.new(~w(generate edit), &{&1, Settings.get("image.default_#{&1}_service") || ""})

    options = [
      {"", dgettext("admin", "No default")}
      | Enum.map(routes, &{&1.id, "#{&1.provider.name} / #{&1.default_model || "—"}"})
    ]

    assign(socket,
      accepting: Settings.get("image.accept_submissions") == true,
      enabled: Settings.get("services.image.enabled") == true,
      defaults: defaults,
      options: options,
      form: to_form(defaults, as: :defaults)
    )
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="w-full min-w-0 space-y-6">
      <div>
        <h1 class="text-3xl font-bold">{dgettext("admin", "Image service")}</h1>
        <p class="text-sm text-on-surface-variant">{dgettext("admin", "Generate and edit images through MCP. Manage providers, models and limits in Llama → Images.")}</p>
      </div>
      <.dm_settings_list id="image-service-settings">
        <.dm_settings_section id="image-admission-settings" title={dgettext("admin", "New operations")}>
          <.dm_settings_tile title={dgettext("admin", "Image access")}>
            <.dm_badge variant={if @enabled, do: "success", else: "ghost"}>
              {if @enabled, do: dgettext("common", "Enabled"), else: dgettext("common", "Disabled")}
            </.dm_badge>
          </.dm_settings_tile>
          <.dm_settings_switch_tile id="image-admission" title={dgettext("admin", "Accept new operations")}
            description={if @accepting, do: dgettext("admin", "Admission is open when image access is enabled."), else: dgettext("admin", "Admission is paused. Authorized clients can still retrieve and cancel operations while image access is enabled.")}
            checked={@accepting} phx-click="toggle" />
          <.dm_settings_link_tile title={dgettext("admin", "Managed services")}
            description={dgettext("admin", "Control image access in Managed services.")}
            navigate={~p"/mcp/managed"} />
        </.dm_settings_section>
        <.dm_settings_section id="image-default-route-settings" title={dgettext("admin", "Default image routes")}>
          <.dm_settings_tile :for={{action, label} <- [{"generate", dgettext("admin", "Generate")}, {"edit", dgettext("admin", "Edit")}]}
            title={label}>
            <span class="break-all">{Enum.find_value(@options, dgettext("admin", "Unavailable route"), fn {id, name} -> if id == @defaults[action], do: name end)}</span>
          </.dm_settings_tile>
          <.dm_settings_tile title={dgettext("admin", "Route selection")}>
            <.dm_btn id="edit-image-defaults" type="button" variant="outline" size="sm"
              phx-click={JS.push("edit") |> JS.push_focus()}>{dgettext("admin", "Edit defaults")}</.dm_btn>
          </.dm_settings_tile>
          <.dm_settings_link_tile title={dgettext("admin", "Configure image routes and limits")}
            navigate={~p"/llama/openai/images"} />
        </.dm_settings_section>
      </.dm_settings_list>
      <.dm_modal :if={@editing} id="image-defaults-modal" phx-hook="OpenAIServiceModal" phx-remove={JS.pop_focus()}>
        <:title>{dgettext("admin","Edit default image routes")}</:title>
        <:body>
          <.form id="image-defaults-form" for={@form} phx-submit="save" class="space-y-4">
            <p :if={@error} role="alert" class="text-error">{@error}</p>
            <.dm_settings_list>
              <.dm_settings_section id="image-default-fields" title={dgettext("admin", "Default image routes")} heading_level={3}>
                <.dm_settings_tile title={dgettext("admin", "Generation route")}>
                  <.dm_select field={@form[:generate]} options={@options}
                    label={dgettext("admin", "Generation route")} label_class="sr-only" autofocus />
                </.dm_settings_tile>
                <.dm_settings_tile title={dgettext("admin", "Edit route")}>
                  <.dm_select field={@form[:edit]} options={@options}
                    label={dgettext("admin", "Edit route")} label_class="sr-only" />
                </.dm_settings_tile>
              </.dm_settings_section>
            </.dm_settings_list>
            <div class="flex gap-2">
              <.dm_btn type="button" phx-click="cancel">{dgettext("common","Cancel")}</.dm_btn>
              <.dm_btn type="submit" variant="primary" phx-disable-with={dgettext("common","Saving…")}>{dgettext("common","Save")}</.dm_btn>
            </div>
          </.form>
        </:body>
      </.dm_modal>
    </div>
    """
  end
end
