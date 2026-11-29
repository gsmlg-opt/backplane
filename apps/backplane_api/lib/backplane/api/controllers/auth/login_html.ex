defmodule Backplane.Api.Auth.LoginHTML do
  use Backplane.Api, :html

  import Backplane.Api.Layouts, only: [auth_panel: 1, password_input: 1, recovery_codes_panel: 1]

  embed_templates("login_html/*")
end
