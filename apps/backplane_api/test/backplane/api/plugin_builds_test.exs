defmodule Backplane.Api.PluginBuildsTest do
  use Backplane.Api.ConnCase, async: false
  alias Backplane.PluginProtocol.{Archive, Manifest}
  alias Backplane.Plugins
  alias Backplane.Plugins.{Builds, Craft}

  @tag :tmp_dir
  test "legacy compose records the same pin as Craft without exposing private build metadata", %{
    conn: conn,
    tmp_dir: dir
  } do
    path = Path.join(dir, "review.tar.gz")

    entries = [
      {~c"review/SKILL.md", "---\nname: review\ndescription: Review HTTP changes\n---\n\nReview."}
    ]

    :ok = :erl_tar.create(String.to_charlist(path), entries, [:compressed])
    {:ok, skill} = Backplane.Skills.Ingest.ingest(path)
    on_exit(fn -> Backplane.Skills.Blob.delete(skill.archive_ref) end)
    pin = %{"skill_id" => skill.id, "revision" => skill.current_revision, "name" => "review"}
    manifest = %{"$schema" => Manifest.schema(), "name" => "api-review"}
    body = %{manifest: manifest, skills: [pin]}

    response = conn |> post("/plugin-protocol/v1/compose", body) |> json_response(201)
    refute Map.has_key?(response, "build_id")

    assert response ==
             conn |> recycle() |> post("/plugin-protocol/v1/compose", body) |> json_response(201)

    release = Plugins.get_release(response["id"])
    assert {:ok, files} = Archive.unpack(release.artifact)
    assert Enum.sort(Map.keys(files)) == ["plugin.json", "skills/review/SKILL.md"]

    assert {:ok, other} = Craft.create(%{manifest | "name" => "local-review"}, [pin], [], %{})
    assert [api_build] = Builds.list(release.id)
    assert [craft_build] = Builds.list(other.id)
    assert Builds.pins(api_build.inputs) == [pin]
    assert Builds.pins(craft_build.inputs) == [pin]
    assert release.provenance["composition"]["skills"] == [pin]
    assert hd(api_build.inputs).artifact_digest == hd(craft_build.inputs).artifact_digest
    refute release.published_at
  end
end
