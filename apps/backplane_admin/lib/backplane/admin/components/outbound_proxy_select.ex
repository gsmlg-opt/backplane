defmodule Backplane.Admin.Components.OutboundProxySelect do
  @moduledoc false

  use Phoenix.Component
  use Gettext, backend: Backplane.Admin.Gettext

  import DuskmoonPhoenix.Component.DataEntry.Select, only: [dm_select: 1]

  alias Backplane.OutboundProxies

  attr(:field, Phoenix.HTML.FormField, default: nil)
  attr(:name, :string, default: nil)
  attr(:id, :string, default: nil)
  attr(:value, :string, default: nil)
  attr(:options, :list, default: nil)
  attr(:label, :string, default: nil)
  attr(:label_class, :string, default: nil)
  attr(:error, :string, default: nil)

  def outbound_proxy_select(assigns) do
    field = assigns.field
    options = assigns.options || Enum.map(OutboundProxies.list(), &{&1.id, &1.name})
    errors = Enum.map((field && field.errors) || [], fn {message, _opts} -> message end)
    errors = if assigns.error, do: [assigns.error | errors], else: errors

    assigns =
      assign(assigns,
        options: options,
        errors: errors,
        name: assigns.name || (field && field.name),
        id: assigns.id || (field && field.id),
        value: if(field, do: field.value, else: assigns.value)
      )

    ~H"""
    <.dm_select
      name={@name}
      id={@id}
      value={@value}
      label={@label || dgettext("admin", "Outbound proxy")}
      label_class={@label_class}
      prompt={dgettext("admin", "No configured proxy")}
      options={@options}
      errors={@errors}
    />
    """
  end
end
