defmodule Backplane.HostAgent.SkillInventoryTest do
  use ExUnit.Case, async: true

  alias Backplane.HostAgent.SkillInventory

  @moduletag :tmp_dir

  test "root aliases count once, prioritizing the first deployment path", %{tmp_dir: tmp} do
    root = Path.join(tmp, "store")
    link = Path.join(tmp, "link")
    other = Path.join(tmp, "other")

    for path <- [root, other] do
      File.mkdir_p!(Path.join(path, "sample"))
      File.write!(Path.join([path, "sample", "SKILL.md"]), "# Sample")
    end

    File.ln_s!(root, link)
    config = %{host_id: "local", targets: [%{name: "agents", path: root}]}
    policy = %{"skill_directories" => [link, root, other]}
    assert {:ok, effective} = SkillInventory.deployment_config(config, policy)
    assert SkillInventory.target_paths(effective) == %{"agents" => Enum.sort([link, other])}
    inventory = SkillInventory.scan(config, effective)
    assert inventory["active_directories"] == [link, other]

    assert [
             %{"path" => ^link, "skills" => [%{"name" => "sample"}]},
             %{"path" => ^other, "skills" => [%{"name" => "sample"}]}
           ] = Enum.filter(inventory["directories"], &String.starts_with?(&1["path"], tmp))
  end

  test "larger inventories require a gateway that advertises the higher limit", %{tmp_dir: tmp} do
    for i <- 1..1001 do
      dir = Path.join(tmp, "skill-#{i}")
      File.mkdir!(dir)
      File.write!(Path.join(dir, "SKILL.md"), "# Sample")
    end

    policy = %{"skill_directories" => [tmp]}
    {:ok, effective} = SkillInventory.deployment_config(%{}, policy)
    legacy = SkillInventory.scan(%{}, effective)
    assert legacy["truncated"]
    assert length(hd(legacy["directories"])["skills"]) == 1000

    policy = Map.put(policy, "skill_inventory_limit", 1500)
    {:ok, effective} = SkillInventory.deployment_config(%{}, policy)
    current = SkillInventory.scan(%{}, effective)
    assert length(hd(current["directories"])["skills"]) == 1001
  end
end
