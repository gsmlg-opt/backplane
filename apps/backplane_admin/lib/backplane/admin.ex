defmodule Backplane.Admin do
  @moduledoc """
  The entrypoint for defining the admin interface.
  """

  def static_paths, do: ~w(assets fonts images favicon.ico robots.txt)

  def router do
    quote do
      use Phoenix.Router, helpers: false

      import Plug.Conn
      import Phoenix.Controller
      import Phoenix.LiveView.Router
    end
  end

  def controller do
    quote do
      use Phoenix.Controller,
        formats: [:html, :json],
        layouts: [html: Backplane.Admin.Layouts]

      import Plug.Conn
      use Gettext, backend: Backplane.Admin.Gettext

      unquote(verified_routes())
    end
  end

  def live_view do
    quote do
      use Phoenix.LiveView,
        layout: {Backplane.Admin.Layouts, :app}

      on_mount(Backplane.Admin.ThemeHook)
      on_mount(Backplane.Admin.SidebarSessionHook)

      unquote(html_helpers())
    end
  end

  def live_component do
    quote do
      use Phoenix.LiveComponent

      unquote(html_helpers())
    end
  end

  def html do
    quote do
      use Phoenix.Component

      import Phoenix.Controller,
        only: [get_csrf_token: 0, view_module: 1, view_template: 1]

      unquote(html_helpers())
    end
  end

  defp html_helpers do
    quote do
      import Phoenix.HTML
      use Gettext, backend: Backplane.Admin.Gettext

      use DuskmoonPhoenix.Component
      # Keep only the original Duskmoon icon renderer in HEEx.
      import DuskmoonPhoenix.Component.Icon.Icons, only: []
      import DuskmoonPhoenix.Component.Icon.Original, only: [dm_icon: 1]
      import Backplane.Admin.Components.DataGrid

      import Backplane.Admin.Components.LocalTime

      alias Phoenix.LiveView.JS

      unquote(verified_routes())
    end
  end

  def verified_routes do
    quote do
      use Phoenix.VerifiedRoutes,
        endpoint: Backplane.Admin.Endpoint,
        router: Backplane.Admin.Router,
        statics: Backplane.Admin.static_paths()
    end
  end

  @doc """
  When used, dispatch to the appropriate controller/live_view/etc.
  """
  defmacro __using__(which) when is_atom(which) do
    apply(__MODULE__, which, [])
  end
end
