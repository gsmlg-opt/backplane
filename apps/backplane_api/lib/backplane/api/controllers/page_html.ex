defmodule Backplane.Api.PageHTML do
  use Backplane.Api, :html

  import Backplane.Api.Layouts, only: [account_link: 1]

  embed_templates("page_html/*")

  attr(:code, :string, required: true)

  defp doc_code(assigns) do
    ~H"""
    <pre class="max-w-full overflow-x-auto rounded-md bg-surface-container-high p-4 text-xs text-on-surface"><code class="select-all">{@code}</code></pre>
    """
  end
end
