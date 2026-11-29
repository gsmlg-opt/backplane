defmodule Backplane.Api.Auth.ConsentHTML do
  use Backplane.Api, :html
  alias Backplane.Api.Layouts

  def show(assigns) do
    ~H"""
    <Layouts.auth_panel title={dgettext("common","Authorize application")}>
      <p>{dgettext("common","%{app} requests access as %{user}.",app: @client.name, user: @user.email)}</p>
      <p>{dgettext("common","Callback")} <code class="break-all">{@params["redirect_uri"]}</code></p>
      <p :if={@params["resource"]}>{dgettext("common","Shared instance resource")} <code class="break-all">{@params["resource"]}</code></p>
      <ul aria-label={dgettext("common","Requested permissions")}><li :for={scope <- String.split(@params["scope"])}>{scope}</li></ul>
      <.dm_form id="oauth-consent-form" action="/oauth/consent" method="post">
        <input type="hidden" name="transaction" value={@token} />
        <button class="btn btn-ghost" name="decision" value="switch">{dgettext("common","Switch account")}</button>
        <button class="btn btn-primary" name="decision" value="allow">{dgettext("common","Allow")}</button>
        <button class="btn" name="decision" value="deny">{dgettext("common","Deny")}</button>
      </.dm_form>
    </Layouts.auth_panel>
    """
  end

  def invalid(assigns) do
    ~H"""
    <Layouts.auth_panel title={dgettext("common","Authorization unavailable")}>
      <p>{dgettext("common","Return to the application to start a new authorization request.")}</p>
      <a href="/account">{dgettext("common","My account")}</a>
    </Layouts.auth_panel>
    """
  end
end
