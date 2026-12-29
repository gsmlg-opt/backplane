defmodule Backplane.Skills.HostStatusReportTest do
  use ExUnit.Case, async: true

  alias Backplane.Skills.AgentManage.HostStatusReport

  test "Hermes health reports keep only known package filenames and repair capability" do
    row = %{
      "plugin" => "memory",
      "runtime" => "hermes",
      "installed" => true,
      "valid" => false,
      "repair_supported" => true,
      "missing_files" => ["capture.py", "/private/secret", "capture.py", "delivery.py"],
      "target_path" => "/private/profile",
      "config" => "sensitive"
    }

    assert %{plugins: [report]} = HostStatusReport.normalize(%{"plugins" => [row]})
    assert report["missing_files"] == ["capture.py", "delivery.py"]
    assert report["repair_supported"] == true
    refute Map.has_key?(report, "target_path")
    refute Map.has_key?(report, "config")
    refute inspect(report) =~ "private"
  end

  test "older reports stay usable and other runtimes cannot claim Hermes repair" do
    legacy = %{"plugin" => "memory", "runtime" => "hermes", "installed" => true, "valid" => false}

    other =
      Map.merge(legacy, %{
        "runtime" => "codex",
        "missing_files" => ["capture.py"],
        "repair_supported" => true
      })

    assert %{plugins: [^legacy, report]} =
             HostStatusReport.normalize(%{"plugins" => [legacy, other]})

    refute Map.has_key?(report, "repair_supported")
    refute Map.has_key?(report, "missing_files")

    oversized = Map.put(legacy, "missing_files", List.duplicate("capture.py", 8))
    assert %{plugins: [report]} = HostStatusReport.normalize(%{"plugins" => [oversized]})
    refute Map.has_key?(report, "missing_files")
  end
end
