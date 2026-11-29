defmodule Backplane.Api.PageHTML do
  use Backplane.Api, :html

  import Backplane.Api.Layouts, only: [account_link: 1]

  embed_templates("page_html/*")
end
