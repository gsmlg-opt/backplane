defmodule Backplane.Api.PublicReadTest do
  use Backplane.Api.ConnCase, async: false

  alias Backplane.Auth.PublicRead
  alias Backplane.Clients
  alias Backplane.Repo
  alias Backplane.Settings.Setting

  setup do
    previous = Application.fetch_env!(:backplane_auth, :resource_auth_mode)
    Application.put_env(:backplane_auth, :resource_auth_mode, :required)
    on_exit(fn -> Application.put_env(:backplane_auth, :resource_auth_mode, previous) end)
    {:ok, _, _} = Clients.issue_client(%{name: "public-read-guard", scopes: ["*"]})
    :ok
  end

  test "public read settings open skills, plugins, and the marketplace without credentials", %{
    conn: conn
  } do
    refs = "/marketplaces/backplane/info/refs?service=git-upload-pack"

    assert conn |> get("/skill-protocol/v1/catalog") |> response(401)
    assert conn |> get("/plugin-protocol/v1/catalog") |> response(401)
    assert conn |> get(refs) |> response(401)
    assert conn |> post("/plugin-protocol/v1/compose", %{}) |> response(401)
    assert conn |> post("/skill-protocol/v1/skills", %{}) |> response(401)

    set_public_read(:skills, true)
    set_public_read(:plugins, true)
    set_public_read(:marketplace, true)

    assert %{"data" => data} = conn |> get("/skill-protocol/v1/catalog") |> json_response(200)
    assert is_list(data)
    assert %{"data" => plugins} = conn |> get("/plugin-protocol/v1/catalog") |> json_response(200)
    assert is_list(plugins)

    assert <<"001e# service=git-upload-pack\n0000", _::binary>> =
             conn
             |> put_req_header("authorization", "Bearer placeholder")
             |> get(refs)
             |> response(200)

    assert conn |> post("/plugin-protocol/v1/compose", %{}) |> response(401)
    assert conn |> post("/skill-protocol/v1/skills", %{}) |> response(401)
    assert conn |> get("/plugin-protocol/v1/sources") |> response(401)
  end

  defp set_public_read(kind, enabled) do
    Repo.insert!(
      %Setting{
        key: PublicRead.key(kind),
        value: %{"v" => enabled},
        value_type: "boolean"
      },
      on_conflict: {:replace, [:value]},
      conflict_target: :key
    )
  end
end
