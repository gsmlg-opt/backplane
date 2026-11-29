defmodule Backplane.Api.Layouts do
  @moduledoc """
  Layouts for the public/API endpoint.
  """

  use Backplane.Api, :html

  embed_templates("layouts/*")

  attr(:signed_in, :boolean, default: false)

  def account_link(assigns) do
    ~H"""
    <.dm_btn href={if @signed_in, do: ~p"/account", else: ~p"/login"} variant="ghost" size="sm">
      {if @signed_in, do: dgettext("navigation", "My account"), else: dgettext("navigation", "Sign in")}
    </.dm_btn>
    """
  end

  attr(:signed_in, :boolean, default: false)

  def portal_header(assigns) do
    ~H"""
    <header class="border-b border-outline-variant bg-surface-container-low">
      <div class="mx-auto flex max-w-5xl flex-wrap items-center justify-between gap-2 px-4 py-3 sm:px-6">
        <a href={~p"/"} class="inline-flex items-center gap-2 font-semibold">
          <img src={~p"/images/backplane-icon.png"} alt="" class="h-7 w-7" />
          Backplane
        </a>
        <nav class="flex items-center gap-2" aria-label={dgettext("navigation", "Backplane public gateway")}>
          <.dm_btn href={~p"/docs"} variant="ghost" size="sm">{dgettext("navigation", "Docs")}</.dm_btn>
          <.dm_theme_switcher
            id="portal-theme-switcher"
            hidden
            select_theme_label={dgettext("common", "Select theme")}
            button_text={dgettext("common", "Theme")}
            auto_label={dgettext("common", "Auto")}
            light_label={dgettext("common", "Sunshine")}
            dark_label={dgettext("common", "Moonlight")}
          />
          <.dm_form :if={@signed_in} action={~p"/logout"} method="post">
            <.dm_btn native_submit variant="ghost" size="sm">{dgettext("common", "Sign out")}</.dm_btn>
          </.dm_form>
        </nav>
      </div>
    </header>
    """
  end

  attr(:flash, :map, required: true)

  def portal_feedback(assigns) do
    assigns =
      assign(assigns,
        info: Phoenix.Flash.get(assigns.flash, :info),
        error: Phoenix.Flash.get(assigns.flash, :error)
      )

    ~H"""
    <p :if={@info} role="status" class="mb-4 rounded-md bg-surface-container-high p-3 text-sm">
      {@info}
    </p>
    <p :if={@error} role="alert" class="mb-4 rounded-md bg-surface-container-high p-3 text-sm text-error">
      {@error}
    </p>
    """
  end

  attr(:title, :string, required: true)
  attr(:flash, :map, default: %{})
  slot(:inner_block, required: true)

  def auth_panel(assigns) do
    ~H"""
    <.portal_header />
    <main class="mx-auto max-w-lg px-4 py-8 sm:px-6 sm:py-16">
      <section class="space-y-5 rounded-2xl border border-outline-variant bg-surface-container-low p-5 sm:p-8">
        <h1 class="text-3xl font-bold tracking-tight">{@title}</h1>
        <.portal_feedback flash={@flash} />
        {render_slot(@inner_block)}
      </section>
    </main>
    """
  end

  attr(:id, :string, required: true)
  attr(:label, :string, required: true)
  attr(:name, :string, default: "password")
  attr(:autocomplete, :string, default: "current-password")
  attr(:error_id, :any, default: nil)

  def password_input(assigns) do
    hint_id = if assigns.autocomplete == "new-password", do: "#{assigns.id}-hint"
    assigns = assign(assigns, :hint_id, hint_id)

    ~H"""
    <div class="space-y-1">
      <.dm_input
        type="password"
        id={@id}
        name={@name}
        label={@label}
        class="w-full"
        autocomplete={@autocomplete}
        minlength={if @hint_id, do: 8}
        aria-describedby={if @hint_id, do: String.trim("#{@hint_id} #{@error_id || ""}"), else: @error_id}
        required
      />
      <.dm_btn
        type="button"
        size="xs"
        variant="ghost"
        hidden
        aria-controls={@id}
        aria-pressed="false"
        data-password-toggle
      >
        {dgettext("common", "Show password")}
      </.dm_btn>
      <p :if={@hint_id} id={@hint_id} class="text-sm text-on-surface-variant">
        {dgettext("common", "Use at least 8 characters and at most 72 bytes.")}
      </p>
    </div>
    """
  end

  attr(:secret, :string, required: true)
  attr(:email, :string, required: true)

  def totp_setup(assigns) do
    assigns =
      assign(assigns, :qr, Backplane.Auth.TOTPSetup.qr_data_uri(assigns.email, assigns.secret))

    ~H"""
    <div class="space-y-3">
      <p class="text-sm text-on-surface-variant">
        {dgettext("common", "Scan this QR code with your authenticator app or enter the setup key manually.")}
      </p>
      <img src={@qr} width="220" height="220" class="h-auto max-w-full rounded" alt={dgettext("common", "Authenticator setup QR code")} />
      <dl>
        <dt class="text-sm text-on-surface-variant">{dgettext("common", "Setup key")}</dt>
        <dd><code class="break-all select-all">{@secret}</code></dd>
      </dl>
    </div>
    """
  end

  attr(:codes, :list, required: true)
  attr(:continue_to, :string, required: true)

  def recovery_codes_panel(assigns) do
    ~H"""
    <.auth_panel title={dgettext("common", "Save your recovery codes")}>
      <p class="text-sm text-on-surface-variant">
        {dgettext("common", "Store these codes somewhere safe. Each code can sign you in once if you lose your authenticator. These codes are shown only here.")}
      </p>
      <ul class="grid gap-2 rounded-lg bg-surface-container-high p-4 font-mono text-sm sm:grid-cols-2">
        <li :for={code <- @codes} class="break-all select-all">{code}</li>
      </ul>
      <.dm_btn href={@continue_to} variant="primary">{dgettext("common", "Continue")}</.dm_btn>
    </.auth_panel>
    """
  end
end
