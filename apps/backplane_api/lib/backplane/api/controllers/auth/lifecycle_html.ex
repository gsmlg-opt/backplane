defmodule Backplane.Api.Auth.LifecycleHTML do
  use Backplane.Api, :html

  import Backplane.Api.Layouts, only: [auth_panel: 1, password_input: 1]

  embed_templates("lifecycle_html/*")
end
