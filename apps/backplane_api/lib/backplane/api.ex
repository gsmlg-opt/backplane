defmodule Backplane.Api do
  @moduledoc """
  The entrypoint for defining the public/API interface.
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

  def channel do
    quote do
      use Phoenix.Channel
    end
  end

  def controller do
    quote do
      use Phoenix.Controller,
        formats: [:html, :json],
        layouts: [html: Backplane.Api.Layouts]

      import Plug.Conn

      use Gettext, backend: Backplane.Api.Gettext

      unquote(verified_routes())
    end
  end

  def html do
    quote do
      use Phoenix.Component

      import Phoenix.Controller,
        only: [get_csrf_token: 0, view_module: 1, view_template: 1]

      import Phoenix.HTML

      use Gettext, backend: Backplane.Api.Gettext

      use DuskmoonPhoenix.Component
      # Keep only the original Duskmoon icon renderer in HEEx.
      import DuskmoonPhoenix.Component.Icon.Icons, only: []
      import DuskmoonPhoenix.Component.Icon.Original, only: [dm_icon: 1]

      alias Phoenix.LiveView.JS

      unquote(verified_routes())
    end
  end

  def verified_routes do
    quote do
      use Phoenix.VerifiedRoutes,
        endpoint: Backplane.Api.Endpoint,
        router: Backplane.Api.Router,
        statics: Backplane.Api.static_paths()
    end
  end

  @doc """
  When used, dispatch to the appropriate controller, channel, or HTML macro.
  """
  defmacro __using__(which) when is_atom(which) do
    apply(__MODULE__, which, [])
  end
end
