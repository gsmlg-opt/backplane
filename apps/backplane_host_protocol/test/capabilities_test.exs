defmodule Backplane.HostProtocol.CapabilitiesTest do
  use ExUnit.Case, async: true
  alias Backplane.HostProtocol.Capabilities, as: Caps

  test "selection intersects the actual transport with each independent business offer" do
    etf = Caps.offer("etf_v1")
    v2 = %{host_api: "host_api.v2", skill_bundle: "skill_bundle.v2"}
    assert Caps.select("etf_v1", etf) == v2
    assert {:ok, ^v2} = Caps.accept("etf_v1", Caps.reply("etf_v1", v2))

    for format <- ["json_v2", "etf_v1"] do
      v1 = %{host_api: "host_api.v1", skill_bundle: "skill_bundle.v1"}
      assert Caps.select(format, Caps.offer("json_v2")) == v1
      assert {:ok, ^v1} = Caps.accept(format, %{})
    end

    assert {:ok, %{host_api: "host_api.v2", skill_bundle: "skill_bundle.v1"}} =
             Caps.accept("etf_v1", %{"selected" => %{"host_api" => "host_api.v2"}})

    assert {:ok, %{host_api: nil, skill_bundle: "skill_bundle.v1"}} =
             Caps.accept("json_v2", %{"selected" => %{"host_api" => nil}})

    assert {:error, :invalid_protocol_selection} = Caps.accept("etf_v1", %{"selected" => false})

    assert Caps.select("json_v2", etf).host_api == "host_api.v1"
    assert Caps.select("etf_v1", put_in(etf, ["host_api", "versions"], ["other"])).host_api == nil
    assert Caps.select("etf_v1", %{}).host_api == nil

    assert {:error, :invalid_protocol_selection} =
             Caps.accept("json_v2", Caps.reply("etf_v1", v2))
  end
end
