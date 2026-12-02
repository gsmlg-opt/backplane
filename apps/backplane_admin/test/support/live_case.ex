defmodule Backplane.Admin.LiveCase do
  use ExUnit.CaseTemplate

  import ExUnit.Assertions

  using do
    quote do
      @endpoint Backplane.Admin.Endpoint

      import Phoenix.ConnTest
      import Phoenix.LiveViewTest

      import Backplane.Admin.LiveCase,
        only: [
          live_with_sandbox: 2,
          allow_sandbox_access!: 1,
          assert_server_page_grid!: 3,
          assert_server_page_grid!: 4
        ]
    end
  end

  setup tags do
    BackplaneDataCase.setup_sandbox(Backplane.Repo, tags)
    # Browser fixtures must not consume the session creation budget of later tests.
    :ok = Phoenix.SessionProcess.RateLimiter.reset()
    Backplane.Endpoints.Cache.clear()
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end

  @doc """
  Starts a LiveView and grants the LiveView process SQL sandbox access.
  """
  defmacro live_with_sandbox(conn, path) do
    quote do
      {:ok, view, _html} = Phoenix.LiveViewTest.live(unquote(conn), unquote(path))
      Backplane.Admin.LiveCase.allow_sandbox_access!(view)
      html = Phoenix.LiveViewTest.render_patch(view, unquote(path))
      {:ok, view, html}
    end
  end

  def allow_sandbox_access!(view) do
    Ecto.Adapters.SQL.Sandbox.allow(Backplane.Repo, self(), view.pid)
  end

  @doc """
  Asserts that a DataGrid uses server-side paging and exposes only the expected column filters.
  """
  def assert_server_page_grid!(view, grid, keyword_field, filter_fields \\ []) do
    assert Phoenix.LiveViewTest.has_element?(
             view,
             grid <>
               "[data-server-page='true'][data-pagination='false'][data-keyword-field='#{keyword_field}']"
           )

    [raw_columns] =
      view
      |> Phoenix.LiveViewTest.render()
      |> Floki.parse_fragment!()
      |> Floki.attribute(grid, "data-columns")

    columns = JSON.decode!(raw_columns)

    assert columns
           |> Enum.filter(&Map.has_key?(&1, "filter_field"))
           |> Enum.map(& &1["filter_field"]) == filter_fields

    refute Enum.any?(columns, fn col ->
             not Map.has_key?(col, "filter_field") and
               (Map.has_key?(col, "filter_options") or Map.has_key?(col, "filter_operators"))
           end)

    columns
  end
end
