defmodule Backplane.Api.Auth.FederationHTML do
  use Backplane.Api, :html

  import Backplane.Api.Layouts, only: [auth_panel: 1]

  embed_templates("federation_html/*")
end
