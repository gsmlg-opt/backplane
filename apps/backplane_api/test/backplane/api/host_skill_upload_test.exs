defmodule Backplane.Api.HostSkillUploadTest do
  use Backplane.Api.ChannelCase, async: false

  alias Backplane.HostAgent.{Channel, Connector, SkillActions, SkillInventory}
  alias Backplane.Skills.{AgentManage, Hosts, HostSkillActions}

  @tag :tmp_dir
  test "cloud import adopts the selected host directory and survives a fresh inventory", %{
    tmp_dir: tmp
  } do
    setting = "skills.blob.local_root"
    previous = Backplane.Settings.get(setting)
    :ets.insert(:backplane_settings, {setting, Path.join(tmp, "blobs")})
    on_exit(fn -> :ets.insert(:backplane_settings, {setting, previous}) end)

    {:ok, host, _, token} = Hosts.create_agent_with_token(%{"name" => "upload-socket"})

    endpoint =
      start_supervised!(
        {Gaoxy.HTTP, plug: {Backplane.Api.Endpoint, []}, ip: {127, 0, 0, 1}, port: 0}
      )

    %{local: {:ok, {_, port}}} = Gaoxy.info(endpoint, :http)

    unless Process.whereis(Backplane.HostAgent.ApiForwarderSupervisor) do
      start_supervised!(
        {DynamicSupervisor,
         name: Backplane.HostAgent.ApiForwarderSupervisor, strategy: :one_for_one}
      )
    end

    roots = [Path.join(tmp, "first"), Path.join(tmp, "second")]

    for root <- roots do
      File.mkdir_p!(Path.join(root, "upload-example"))

      File.write!(
        Path.join([root, "upload-example", "SKILL.md"]),
        "---\nname: upload-example\ndescription: Test upload\n---\nExample\n"
      )
    end

    config = %{
      host_id: host.id,
      token: token,
      wire_format: "etf_v1",
      socket_url: "ws://127.0.0.1:#{port}/host-agent/socket/websocket?host_id=#{host.id}",
      interval_ms: 60_000,
      targets: Enum.map(roots, &%{name: "agents", path: &1}),
      skill_inventory_limit: 2
    }

    assert {:ok, %{socket: socket, channel: channel}} = Connector.connect(config)
    on_exit(fn -> if Process.alive?(socket), do: Channel.retire_socket(socket) end)

    report(config, channel)
    assert managed_flags(host, roots) == [false, false]
    entry = %{"path" => hd(roots), "name" => "upload-example"}
    assert %{succeeded: [^entry], failed: []} = HostSkillActions.run(host.id, :upload, [entry])
    assert managed_flags(host, roots) == [true, false]
    report(config, channel)
    assert managed_flags(host, roots) == [true, false]
    assert [%{slug: "upload-example"}] = Backplane.Skills.list_all(source_kind: "archive")
  end

  defp report(config, channel) do
    {inventory, entries} = config |> SkillInventory.scan(config) |> SkillActions.snapshot()
    assert {:ok, _} = Channel.push(channel, "skill_inventory", inventory)
    SkillActions.report(channel, entries)
  end

  defp managed_flags(host, roots) do
    {:ok, %{skill_inventory: inventory}} = AgentManage.get_agent(host.id)

    for dir <- inventory["directories"],
        dir["path"] in roots,
        row <- dir["skills"],
        do: row["managed"]
  end
end
