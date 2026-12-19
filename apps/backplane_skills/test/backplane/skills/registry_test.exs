defmodule Backplane.Skills.RegistryTest do
  use BackplaneSkills.DataCase, async: false

  alias Backplane.Repo
  alias Backplane.Skills.{Registry, Skill}

  setup do
    # Insert test data into PG
    insert_skill("reg/s1", "Elixir Patterns", "elixir patterns", ["elixir", "otp"],
      source_kind: "database"
    )

    insert_skill("reg/s2", "OTP Guide", "otp supervision", ["elixir", "otp"],
      source_kind: "archive",
      source_uri: "git:myskills",
      source_rev: "abc123",
      version: "2.0.0",
      license: "MIT",
      homepage: "https://example.com/otp",
      archive_ref:
        "sha256/0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef.tar.gz",
      size_bytes: 128,
      file_count: 3
    )

    insert_skill("reg/s3", "React Tips", "react frontend", ["react", "frontend"],
      source_kind: "database"
    )

    # Refresh ETS from PG
    Registry.refresh()

    :ok
  end

  test "only the owner can publish and a late snapshot cannot overwrite new rows" do
    [{:current, index, version}] = :ets.lookup(:backplane_skills, :current)
    assert_raise ArgumentError, fn -> :ets.delete_all_objects(index) end
    assert_raise ArgumentError, fn -> :ets.delete_all_objects(:backplane_skills) end
    assert :ok = Registry.refresh()
    assert :stale = GenServer.call(Registry, {:publish, version, nil, []})
    assert {:ok, %{content: body}} = Registry.fetch("reg/s1")
    assert is_binary(body)
    assert [%{id: "reg/s1"}] = Registry.search("patterns", tags: ["elixir", "otp"])
    assert [] == Registry.search("patterns", tags: ["elixir", "react"])
  end

  test "an explicit refresh inside a rolled-back transaction is private to its caller" do
    id = "reg/phantom"

    assert {:error, :cancel} =
             Repo.transact(fn ->
               insert_skill(id, "Phantom", "uncommitted", ["phantom"], source_kind: "database")
               assert :ok = Registry.refresh()
               assert {:ok, %{id: ^id}} = Registry.fetch(id)
               assert [%{id: ^id}] = Registry.search("phantom")
               reader = Task.async(fn -> Registry.fetch(id) end)
               assert {:error, :not_found} = Task.await(reader)
               Repo.rollback(:cancel)
             end)

    assert {:error, :not_found} = Registry.fetch(id)
  end

  describe "list/1" do
    test "returns all skills from ETS" do
      skills = Registry.list()
      ids = Enum.map(skills, & &1.id)
      assert "reg/s1" in ids
      assert "reg/s2" in ids
      assert "reg/s3" in ids
    end

    test "filters by tags (AND match)" do
      skills = Registry.list(tags: ["elixir"])
      ids = Enum.map(skills, & &1.id)
      assert "reg/s1" in ids
      assert "reg/s2" in ids
      refute "reg/s3" in ids
    end

    test "omits full content from listed entries" do
      [skill | _] = Registry.list(tags: ["elixir"])

      refute Map.has_key?(skill, :content)
    end

    test "includes v1 archive metadata in entries" do
      assert {:ok, skill} = Registry.fetch("reg/s2")
      assert skill.slug == "reg-s2"
      assert skill.version == "2.0.0"
      assert skill.license == "MIT"
      assert skill.homepage == "https://example.com/otp"

      assert skill.archive_ref ==
               "sha256/0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef.tar.gz"

      assert skill.size_bytes == 128
      assert skill.file_count == 3
      assert skill.source_kind == "archive"
      assert skill.source_uri == "git:myskills"
      assert skill.source_rev == "abc123"
    end
  end

  describe "search/2" do
    test "returns matching skills for a keyword" do
      results = Registry.search("elixir")
      ids = Enum.map(results, & &1.id)
      assert "reg/s1" in ids
    end

    test "omits full content from search results" do
      [skill | _] = Registry.search("elixir")

      refute Map.has_key?(skill, :content)
    end

    test "includes v1 archive metadata in search results" do
      assert [%{id: "reg/s2"} = skill | _] = Registry.search("otp", limit: 1)
      assert skill.slug == "reg-s2"
      assert skill.version == "2.0.0"
      assert skill.license == "MIT"
      assert skill.homepage == "https://example.com/otp"

      assert skill.archive_ref ==
               "sha256/0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef.tar.gz"

      assert skill.size_bytes == 128
      assert skill.file_count == 3
    end

    test "respects limit option" do
      results = Registry.search("e", limit: 1)
      assert length(results) <= 1
    end
  end

  describe "fetch/1" do
    test "returns skill by ID from ETS" do
      {:ok, skill} = Registry.fetch("reg/s1")
      assert skill.name == "Elixir Patterns"
    end

    test "returns full content for MCP load paths" do
      {:ok, skill} = Registry.fetch("reg/s1")

      assert skill.content == "# Elixir Patterns"
    end

    test "returns :not_found for missing" do
      assert {:error, :not_found} = Registry.fetch("nonexistent")
    end
  end

  describe "count/0" do
    test "returns total skill count" do
      assert Registry.count() >= 3
    end
  end

  describe "refresh/0" do
    test "reloads ETS from database" do
      # Add a new skill to PG
      insert_skill("reg/new", "New Skill", "brand new", [], source_kind: "database")

      # ETS shouldn't have it yet
      assert {:error, :not_found} = Registry.fetch("reg/new")

      # Refresh
      Registry.refresh()

      # Now it should be there
      {:ok, skill} = Registry.fetch("reg/new")
      assert skill.name == "New Skill"
    end
  end

  defp insert_skill(id, name, description, tags, attrs) do
    content = "# #{name}"
    hash = :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)

    base_attrs = %{
      id: id,
      slug: slugify(id),
      name: name,
      description: description,
      tags: tags,
      content: content,
      content_hash: hash,
      enabled: true
    }

    %Skill{}
    |> Skill.changeset(Map.merge(base_attrs, Map.new(attrs)))
    |> Repo.insert!()
  end

  defp slugify(id) do
    id
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
  end
end
