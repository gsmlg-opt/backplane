defmodule Backplane.Admin.PluginDiagnosticsTest do
  use ExUnit.Case, async: true

  alias Backplane.Admin.PluginDiagnostics

  test "groups repeated diagnostics in first-seen order with human summaries" do
    diagnostics = [
      %{"code" => "sync_failed", "entry" => "entry:0", "message" => "git_failed:128"},
      %{
        "code" => "sync_failed",
        "entry" => "entry:1",
        "message" => "ambiguous_marketplace_entry"
      },
      %{"code" => "sync_failed", "entry" => "entry:2", "message" => "git_failed:128"},
      %{
        "code" => "custom_warning",
        "entry" => "entry:3",
        "message" => "custom_detail",
        "path" => "plugins/demo"
      }
    ]

    assert [first, second, third] = PluginDiagnostics.summarize(diagnostics)

    assert first.code == "sync_failed"
    assert first.message == "git_failed:128"
    assert first.summary == "Git command failed (exit 128)"
    assert first.severity == "error"
    assert first.count == 2
    assert first.entries == ["entry:0", "entry:2"]
    assert first.extras == []

    assert second.code == "sync_failed"
    assert second.message == "ambiguous_marketplace_entry"
    assert second.summary == "Duplicate plugin identifier in marketplace"
    assert second.count == 1
    assert second.entries == ["entry:1"]

    assert third.code == "custom_warning"
    assert third.message == "custom_detail"
    assert third.summary == nil
    assert third.severity == "warning"
    assert third.count == 1
    assert third.entries == ["entry:3"]
    assert third.extras == [{"entry:3", %{"path" => "plugins/demo"}}]
  end

  test "splits long entry lists into inline preview and overflow entries" do
    short = Enum.map(0..11, &"entry:#{&1}")
    assert {^short, []} = PluginDiagnostics.split_entries(short)

    long = Enum.map(0..14, &"entry:#{&1}")
    {visible, hidden} = PluginDiagnostics.split_entries(long)
    assert length(visible) == 8
    assert length(hidden) == 7
    assert visible ++ hidden == long
  end

  test "maps sync status badges for persisted and unpersisted rows" do
    assert {"neutral", "Not synchronized yet"} = PluginDiagnostics.sync_status_badge(nil, false)
    assert {"success", "Synced"} = PluginDiagnostics.sync_status_badge("synced", true)
    assert {"warning", "Partial"} = PluginDiagnostics.sync_status_badge("partial", true)
    assert {"error", "Failed"} = PluginDiagnostics.sync_status_badge("failed", true)
    assert {"neutral", "Pending"} = PluginDiagnostics.sync_status_badge("pending", true)
  end
end
