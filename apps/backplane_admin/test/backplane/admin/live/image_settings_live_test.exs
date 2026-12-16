defmodule Backplane.Admin.ImageSettingsLiveTest do
  use Backplane.Admin.LiveCase, async: false
  alias Backplane.Settings

  setup do
    keys =
      ~w(image.accept_submissions image.default_generate_service image.default_edit_service image.queue_limit)

    rows = Enum.map(keys, &{&1, :ets.lookup(:backplane_settings, &1)})

    on_exit(fn ->
      for {k, v} <- rows do
        :ets.delete(:backplane_settings, k)
        :ets.insert(:backplane_settings, v)
      end
    end)

    :ok
  end

  test "admission and explicit default service selection are independent", %{conn: conn} do
    {:ok, view, html} = live(conn, "/mcp/managed/image")
    assert html =~ "New operations"

    assert has_element?(
             view,
             "#image-service-settings.settings-list #image-admission[role=switch]"
           )

    assert has_element?(
             view,
             "#image-default-route-settings a.settings-row[href='/llama/openai/images']"
           )

    view |> element("#edit-image-defaults") |> render_click()
    assert has_element?(view, "#image-defaults-modal")

    render_submit(view, "save", %{
      "defaults" => %{"generate" => Ecto.UUID.generate(), "edit" => ""}
    })

    assert has_element?(view, "[role='alert']", "Choose an image route")
    assert has_element?(view, "#image-defaults-modal")
    render_click(view, "cancel")
    refute has_element?(view, "#image-defaults-modal")
    previous = Settings.get("image.accept_submissions")
    view |> element("#image-admission") |> render_click()
    assert Settings.get("image.accept_submissions") == !previous

    assert has_element?(
             view,
             "#image-admission[role=switch]#{if previous, do: ":not([checked])", else: "[checked]"}"
           )

    view |> element("#edit-image-defaults") |> render_click()
    view |> form("#image-defaults-form") |> render_submit()
    refute has_element?(view, "#image-defaults-modal")
    assert is_nil(Settings.get("image.default_generate_service"))
  end

  test "Llama image limits validate without partial saves", %{conn: conn} do
    {:ok, view, _} = live(conn, "/llama/openai/images")
    assert has_element?(view, ".settings-section", "Queued operations")
    view |> element("#edit-image-limits") |> render_click()

    assert has_element?(
             view,
             "#image-limits-form .settings-row input[name='limits[queue_limit]']"
           )

    view |> form("#image-limits-form", limits: %{queue_limit: "-7"}) |> render_submit()
    assert has_element?(view, "#image-limits-modal [role='alert']", "Queued operations")
    assert Settings.get("image.queue_limit") != -7
    view |> form("#image-limits-form", limits: %{queue_limit: "11"}) |> render_submit()
    refute has_element?(view, "#image-limits-modal")
    assert Settings.get("image.queue_limit") == 11
  end
end
