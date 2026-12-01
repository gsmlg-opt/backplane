defmodule Backplane.Admin.Components.OutboundProxySelect do
  @moduledoc false

  use Phoenix.Component
  use Gettext, backend: Backplane.Admin.Gettext

  import DuskmoonPhoenix.Component.DataEntry.Select, only: [dm_select: 1]

  alias Backplane.OutboundProxies

  attr(:field, Phoenix.HTML.FormField, required: true)
  attr(:error, :string, default: nil)

  def outbound_proxy_select(assigns) do
    options = Enum.map(OutboundProxies.list(), &{&1.id, &1.name})
    errors = Enum.map(assigns.field.errors, fn {message, _opts} -> message end)
    errors = if assigns.error, do: [assigns.error | errors], else: errors
    assigns = assign(assigns, options: options, errors: errors)

    ~H"""
    <.dm_select
      field={@field}
      label={dgettext("admin", "Outbound proxy")}
      prompt={dgettext("admin", "No configured proxy")}
      options={@options}
      errors={@errors}
    />
    """
  end
end
