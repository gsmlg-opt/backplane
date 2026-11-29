defmodule Backplane.Api.Auth.AccountHTML do
  use Backplane.Api, :html

  import Backplane.Api.Layouts,
    only: [password_input: 1, portal_header: 1, portal_feedback: 1, totp_setup: 1]

  embed_templates("account_html/*")

  attr(:page, :atom, required: true)
  attr(:title, :string, required: true)
  attr(:flash, :map, required: true)
  slot(:inner_block, required: true)

  def account_layout(assigns) do
    ~H"""
    <.portal_header signed_in />
    <main class="mx-auto max-w-5xl px-4 py-8 sm:px-6 sm:py-12">
      <nav aria-label={dgettext("navigation", "Account settings")} class="mb-8 flex flex-wrap gap-2 border-b border-outline-variant pb-4">
        <.dm_btn
          :for={{page, href, label} <- account_links()}
          href={href}
          size="sm"
          variant={if @page == page, do: "primary", else: "ghost"}
          aria-current={@page == page && "page"}
        >
          {label}
        </.dm_btn>
      </nav>
      <h1 class="mb-6 text-3xl font-bold tracking-tight">{@title}</h1>
      <.portal_feedback flash={@flash} />
      {render_slot(@inner_block)}
    </main>
    """
  end

  defp account_links do
    [
      {:overview, ~p"/account", dgettext("navigation", "Overview")},
      {:profile, ~p"/account/profile", dgettext("navigation", "Profile")},
      {:security, ~p"/account/security", dgettext("navigation", "Security")},
      {:identities, ~p"/account/identities", dgettext("navigation", "Sign-in methods")},
      {:sessions, ~p"/account/sessions", dgettext("navigation", "Sessions")},
      {:applications, ~p"/account/applications", dgettext("navigation", "Applications")}
    ]
  end

  attr(:action, :string, required: true)
  attr(:label, :string, required: true)
  attr(:description, :string, required: true)

  def revoke_form(assigns) do
    ~H"""
    <details>
      <summary class="cursor-pointer text-sm font-medium text-error underline underline-offset-4">{@label}</summary>
      <.dm_form action={@action} method="post" class="mt-3 space-y-3">
        <p class="text-sm text-on-surface-variant">{@description}</p>
        <.dm_btn native_submit variant="error" size="sm">{@label}</.dm_btn>
      </.dm_form>
    </details>
    """
  end

  defp local_time(nil), do: dgettext("common", "Unavailable")
  defp local_time(time), do: Calendar.strftime(time, "%Y-%m-%d %H:%M UTC")
end
