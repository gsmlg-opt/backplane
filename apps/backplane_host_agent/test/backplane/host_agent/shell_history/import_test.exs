defmodule Backplane.HostAgent.ShellHistory.ImportTest do
  use ExUnit.Case, async: true

  alias Backplane.HostAgent.ShellHistory.Import

  @identity [source_id: "selected-source-1", generation: "inode-generation-1"]

  defp all(bytes, shell, opts \\ []) do
    assert {:ok, preview} = Import.preview(bytes, shell, Keyword.merge(@identity, opts))
    assert {:ok, %{done?: true} = plan} = Import.plan(bytes, preview.manifest)
    {preview, plan.events}
  end

  test "Bash timestamps delimit literal multiline commands and never invent missing metadata" do
    bytes = "printf old\n#1700000000\nprintf 'one\ntwo'\n#1700000001\nprintf again\n"
    {preview, [old, multiline, last]} = all(bytes, :bash)

    assert preview.summary == %{
             record_count: 3,
             unknown_timestamps: 1,
             multiline_commands: 1,
             approved_bytes: byte_size(bytes)
           }

    assert preview.warnings == [:bash_unmarked_boundaries]
    assert old["occurred_at"] == nil
    assert multiline["command"] == "printf 'one\ntwo'"
    assert multiline["occurred_at"] == 1_700_000_000
    assert last["occurred_at"] == 1_700_000_001

    for event <- [old, multiline, last] do
      assert event["cwd"] == nil
      assert event["exit_code"] == nil
      assert event["duration_ms"] == nil
      assert event["source"] == "import"
      assert event["revision"] == 1
      assert event["shell"] == "bash"
    end

    refute inspect(preview) =~ "printf"
  end

  test "plain Bash preserves explicit source continuations and reports ambiguous native boundaries" do
    {preview, [first, second]} = all("printf first \\\nsecond\nprintf third\n", :bash)
    assert first["command"] == "printf first \\\nsecond"
    assert second["occurred_at"] == nil
    assert preview.warnings == [:bash_unmarked_boundaries]
  end

  test "Bash here-doc bodies cannot become individual commands even across timestamp-like lines" do
    for bytes <- [
          "cat <<EOF\nsample internal notes\nEOF\nmix test\n",
          "cat <<-'EOF'\n\tbody\n\tEOF\n#1700000000\nmix test\n",
          "#1700000000\ncat <<EOF\n#1700000001\nsample internal notes\nEOF\n"
        ] do
      assert {:error, :ambiguous_bash_heredoc} = Import.preview(bytes, :bash, @identity)
    end
  end

  test "an import cannot replay a private span from native history" do
    for {shell, bytes} <- [
          {:bash,
           "export BACKPLANE_HISTORY_PRIVATE=1\nprintf simulated\nunset BACKPLANE_HISTORY_PRIVATE\n"},
          {:zsh, ": 123:0;BACKPLANE_HISTORY_PRIVATE=1\n: 124:0;printf simulated\n"},
          {:zsh, ": 123:0;HISTSIZE=0\n: 124:0;printf simulated\n"},
          {:fish, "- cmd: set -gx BACKPLANE_HISTORY_PRIVATE 1\n- cmd: printf simulated\n"},
          {:fish, "- cmd: set -e fish_private_mode\n- cmd: printf simulated\n"}
        ] do
      assert {:error, :private_history} = Import.preview(bytes, shell, @identity)
    end
  end

  test "checks are limited to the approved prefix and are repeated on a resumed import" do
    public = "mix test\n"
    changed = public <> "cat <<EOF\nsimulated\nEOF\n"
    assert {:ok, %{manifest: manifest}} = Import.preview(public, :bash, @identity)
    assert {:ok, %{events: [%{"command" => "mix test"}]}} = Import.plan(changed, manifest)

    legacy =
      Map.merge(manifest, %{
        "boundary_bytes" => byte_size(changed),
        "boundary_sha256" => Base.encode16(:crypto.hash(:sha256, changed), case: :lower),
        "record_count" => 4,
        "position" => 2
      })

    assert {:error, :ambiguous_bash_heredoc} = Import.pages(changed, legacy)
  end

  test "Zsh extended history decodes physical continuation and seconds duration" do
    {_preview, [first, second, third]} =
      all(": 1700000000:2;printf 'one\\\ntwo'\nprint unknown\n: 1700000001:0;false\n", :zsh)

    assert first["command"] == "printf 'one\ntwo'"
    assert first["occurred_at"] == 1_700_000_000
    assert first["duration_ms"] == 2_000
    assert second["occurred_at"] == nil
    assert second["duration_ms"] == nil
    # Native zero also represents an unfinished command or a pre-exec append.
    assert third["duration_ms"] == nil
    assert third["exit_code"] == nil

    {_, [unknown]} = all(": 0:0;print imported_old_history\n", :zsh)
    assert unknown["occurred_at"] == nil
  end

  test "Zsh native Meta bytes, escaped colon and backslash-newline round trip" do
    bytes =
      <<": 1700000000:1;printf ", 0xE4, 0xB8, 0xAD, 0xE6, 0x83, 0xB6, 0x83, 0xA7,
        "\\\\\nnext\n\\: ordinary\necho tail\\ \n">>

    {_, [first, second, third]} = all(bytes, :zsh)
    assert first["command"] == "printf 中文\\\nnext"
    assert second["command"] == ": ordinary"
    assert third["command"] == "echo tail\\"
  end

  test "Fish decodes its own escapes without interpreting YAML and ignores native paths" do
    bytes =
      "- cmd: printf one\\ntwo\\\\literal\n  when: 1700000000\n  paths:\n    - /synthetic/path\n- cmd: echo !!str not_yaml\n"

    {preview, [first, second]} = all(bytes, :fish)
    assert first["command"] == "printf one\ntwo\\literal"
    assert first["occurred_at"] == 1_700_000_000
    assert first["cwd"] == nil
    assert second["command"] == "echo !!str not_yaml"
    assert second["occurred_at"] == nil
    assert preview.warnings == [:fish_native_deduplication]
  end

  test "two identical commands are separate executions but replay has stable identity" do
    bytes = "echo same\necho same\n"
    {preview, [first, second] = events} = all(bytes, :bash)
    assert first["command"] == second["command"]
    refute first["event_id"] == second["event_id"]
    assert [first["seq"], second["seq"]] == [1, 2]
    assert first["session_id"] == second["session_id"]

    assert first["event_id"] =~
             ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-5[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/

    assert {:ok, %{events: ^events}} = Import.plan(bytes, preview.manifest)

    {_, [new | _]} = all(bytes, :bash, generation: "generation-2")
    refute new["event_id"] == first["event_id"]
    refute new["session_id"] == first["session_id"]
  end

  test "pages preserve their sealed prefix while appends wait for a new explicit preview" do
    bytes = "echo first\necho second\necho third\n"
    assert {:ok, preview} = Import.preview(bytes, :bash, @identity)
    appended = bytes <> "echo realtime\n"

    assert {:ok, %{events: [first], manifest: checkpoint, done?: false}} =
             Import.plan(appended, preview.manifest, limit: 1)

    assert checkpoint["position"] == 1
    assert first["seq"] == 1
    # Storage must persist this checkpoint even if privacy policy drops first.
    assert {:ok, %{events: [second, third], manifest: complete, done?: true}} =
             Import.plan(appended, checkpoint, limit: 2)

    assert [second["seq"], third["seq"]] == [2, 3]
    assert complete["position"] == 3
    assert complete["boundary_sha256"] == checkpoint["boundary_sha256"]
    assert {:ok, %{events: [], done?: true}} = Import.plan(appended, complete)
  end

  test "truncate or rotation with changed prefix is never silently reset" do
    bytes = "echo first\necho second\n"
    assert {:ok, preview} = Import.preview(bytes, :bash, @identity)
    assert {:error, :source_truncated} = Import.plan("echo first\n", preview.manifest)

    assert {:error, :invalid_or_changed_manifest} =
             Import.plan("echo other\necho second\n", preview.manifest)
  end

  test "pages parse once and lazily emit checkpoints including a resumed empty page" do
    bytes = Enum.map_join(1..251, "", &"echo #{&1}\n")
    assert {:ok, preview} = Import.preview(bytes, :bash, @identity)
    assert {:ok, pages} = Import.pages(bytes, preview.manifest, limit: 100)
    assert is_struct(pages, Stream) or is_function(pages)
    [first, second, last] = Enum.to_list(pages)
    assert [length(first.events), length(second.events), length(last.events)] == [100, 100, 51]

    assert [first.manifest["position"], second.manifest["position"], last.manifest["position"]] ==
             [100, 200, 251]

    assert [first.done?, second.done?, last.done?] == [false, false, true]
    assert {:ok, resumed} = Import.pages(bytes, second.manifest, limit: 100)
    assert Enum.to_list(resumed) == [last]
    assert {:ok, completed} = Import.pages(bytes, last.manifest)
    assert [%{events: [], done?: true}] = Enum.to_list(completed)
  end

  test "rejects invalid identities, format, data, oversized input and incomplete boundaries" do
    assert {:error, :invalid_identity} =
             Import.preview("echo ok\n", :bash, source_id: "/raw/path", generation: "one")

    assert {:error, :invalid_identity} =
             Import.preview("echo ok\n", :bash, @identity |> Keyword.put(:generation, 1))

    assert {:error, :unsupported_format} = Import.preview("echo ok\n", :unknown, @identity)
    assert {:error, :invalid_utf8} = Import.preview(<<255, 10>>, :bash, @identity)
    assert {:error, :nul_in_history} = Import.preview("echo\0bad\n", :bash, @identity)

    assert {:error, :unterminated_record_boundary} =
             Import.preview("echo partial", :bash, @identity)

    assert {:error, :source_too_large} =
             Import.preview("echo ok\n", :bash, @identity ++ [max_bytes: 1])

    assert {:error, :record_limit_exceeded} =
             Import.preview("one\ntwo\n", :bash, @identity ++ [max_records: 1])

    assert {:error, :unfinished_continuation} = Import.preview("echo \\\n", :zsh, @identity)
    assert {:error, :invalid_fish_escape} = Import.preview("- cmd: echo \\q\n", :fish, @identity)

    assert {:error, :unfinished_bash_record} =
             Import.preview("echo first\n#1700000000\n", :bash, @identity)

    assert {:error, :duplicate_fish_timestamp} =
             Import.preview("- cmd: echo one\n  when: 1\n  when: 2\n", :fish, @identity)
  end

  test "validates persisted manifest and page bounds without atom creation or exceptions" do
    assert {:ok, preview} = Import.preview("echo ok\n", :bash, @identity)

    for change <- [
          %{"version" => 2},
          %{"shell" => "untrusted-shell"},
          %{"position" => -1},
          %{"record_count" => "1"},
          %{"boundary_sha256" => nil}
        ] do
      assert {:error, :invalid_manifest} =
               Import.plan("echo ok\n", Map.merge(preview.manifest, change))
    end

    assert {:error, :invalid_or_changed_manifest} =
             Import.plan("echo ok\n", preview.manifest, limit: 0)

    assert {:error, :invalid_or_changed_manifest} =
             Import.plan("echo ok\n", Map.put(preview.manifest, "position", 2))

    assert {:ok, %{summary: %{record_count: 0}, manifest: empty}} =
             Import.preview("", :fish, @identity)

    assert {:ok, %{events: [], done?: true}} = Import.plan("", empty)
  end
end
