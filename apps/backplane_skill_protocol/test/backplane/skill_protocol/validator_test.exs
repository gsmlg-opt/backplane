defmodule Backplane.SkillProtocol.ValidatorTest do
  use ExUnit.Case, async: true

  alias Backplane.SkillProtocol.{Diagnostic, Error, Parser, Validator}

  test "path mismatches expose the declared and expected names without changing the document" do
    bytes = "---\nname: declared-skill\ndescription: Example\n---\nBody"
    assert {:ok, document} = Parser.parse(bytes)
    assert {:ok, ^document} = Validator.validate(document)

    assert {:error,
            %Diagnostic{
              code: :name_directory_mismatch,
              phase: :validate,
              severity: :error,
              context: %{
                field: "name",
                path: "skills/expected-skill/SKILL.md",
                declared_name: "declared-skill",
                expected_name: "expected-skill"
              }
            } = diagnostic} =
             Validator.validate_path(document, "skills/expected-skill/SKILL.md")

    assert diagnostic.message =~ ~s("declared-skill")
    assert diagnostic.message =~ ~s("expected-skill")
    assert document.raw == bytes

    assert {:error, ^diagnostic} =
             Validator.validate_path("declared-skill", "skills/expected-skill/SKILL.md")
  end

  test "matching package-relative paths use the immediate parent and allow UTF-8 ancestors" do
    assert {:ok, document} =
             Parser.parse("---\nname: example-skill\ndescription: Example\n---\nBody")

    for path <- [
          "example-skill/SKILL.md",
          "skills/example-skill/SKILL.md",
          ".agents/skills/example-skill/SKILL.md",
          "技能/example-skill/SKILL.md"
        ] do
      assert :ok = Validator.validate_path(document, path)
      assert :ok = Validator.validate_path("example-skill", path)
    end

    assert {:error, %Diagnostic{context: %{expected_name: "nested"}}} =
             Validator.validate_path("example-skill", "example-skill/nested/SKILL.md")
  end

  test "path validation leaves legacy metadata and document validation independent" do
    bytes = "---\nname: Legacy Skill\n---\nPublished body\r\n"
    assert {:ok, document} = Parser.parse(bytes)
    assert {:ok, legacy} = Validator.validate(document, profile: :legacy)
    assert legacy.raw == bytes
    assert legacy.description == nil
    assert :ok = Validator.validate_path(legacy, "published/Legacy Skill/SKILL.md")
    assert {:error, %Error{code: :invalid_document}} = Validator.validate(document)
    assert [%Diagnostic{code: :missing_description, severity: :warning}] = legacy.diagnostics
  end

  test "valid filename bytes and percent sequences are compared literally without URL decoding" do
    for expected <- ["%2e-literal", "%2E%2e", "line\nbreak", "tab\tname"] do
      path = "skills/" <> expected <> "/SKILL.md"
      assert :ok = Validator.validate_path(expected, path)

      assert {:error,
              %Diagnostic{
                code: :name_directory_mismatch,
                context: %{
                  field: "name",
                  path: ^path,
                  declared_name: "declared-skill",
                  expected_name: ^expected
                }
              } = diagnostic} = Validator.validate_path("declared-skill", path)

      assert diagnostic.message =~ inspect("declared-skill")
      assert diagnostic.message =~ inspect(expected)
    end
  end

  test "invalid or parentless paths return actionable diagnostics instead of raising" do
    for path <- [
          "SKILL.md",
          "",
          "/example-skill/SKILL.md",
          "../example-skill/SKILL.md",
          "skills/../example-skill/SKILL.md",
          "skills/./example-skill/SKILL.md",
          "skills//example-skill/SKILL.md",
          "skills/example-skill/",
          "skills\\example-skill\\SKILL.md",
          "C:/example-skill/SKILL.md",
          "skills/C:/example-skill/SKILL.md",
          "skills/example-skill/\0SKILL.md",
          <<255, "/example-skill/SKILL.md">>,
          nil,
          42
        ] do
      assert {:error,
              %Diagnostic{
                code: :invalid_path,
                phase: :validate,
                severity: :error,
                context: %{field: "path", path: ^path}
              } = diagnostic} = Validator.validate_path("example-skill", path)

      assert diagnostic.message =~ "package-relative"
      assert diagnostic.message =~ "parent directory"
    end
  end
end
