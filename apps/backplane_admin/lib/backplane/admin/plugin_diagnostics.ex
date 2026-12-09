defmodule Backplane.Admin.PluginDiagnostics do
  @moduledoc "Grouping and presentation helpers for upstream plugin source diagnostics."

  use Gettext, backend: Backplane.Admin.Gettext

  @standard_keys ~w(code message entry severity)
  @inline_entry_limit 12
  @inline_entry_preview 8

  @spec summarize(list() | nil) :: [map()]
  def summarize(diagnostics) when is_list(diagnostics) do
    {order, groups} =
      Enum.reduce(diagnostics, {[], %{}}, fn item, {order, groups} ->
        normalized = normalize_item(item)
        key = {normalized.code, normalized.message, normalized.severity}

        case Map.fetch(groups, key) do
          {:ok, group} ->
            updated = %{
              group
              | count: group.count + 1,
                entries: prepend_if_present(group.entries, normalized.entry),
                extras: prepend_extra(group.extras, normalized.entry, normalized.extra)
            }

            {order, Map.put(groups, key, updated)}

          :error ->
            group = %{
              code: normalized.code,
              message: normalized.message,
              summary: human_message(normalized.message, normalized.code),
              severity: normalized.severity,
              count: 1,
              entries: prepend_if_present([], normalized.entry),
              extras: prepend_extra([], normalized.entry, normalized.extra)
            }

            {[key | order], Map.put(groups, key, group)}
        end
      end)

    order
    |> Enum.reverse()
    |> Enum.map(fn key ->
      group = Map.fetch!(groups, key)

      %{
        group
        | entries: Enum.reverse(group.entries),
          extras: Enum.reverse(group.extras)
      }
    end)
  end

  def summarize(_), do: []

  @spec split_entries([String.t()]) :: {[String.t()], [String.t()]}
  def split_entries(entries) when is_list(entries) do
    if length(entries) <= @inline_entry_limit do
      {entries, []}
    else
      Enum.split(entries, @inline_entry_preview)
    end
  end

  @spec sync_status_badge(String.t() | nil, boolean()) :: {String.t(), String.t()}
  def sync_status_badge(_status, false),
    do: {"neutral", dgettext("admin", "Not synchronized yet")}

  def sync_status_badge("synced", true), do: {"success", dgettext("admin", "Synced")}
  def sync_status_badge("partial", true), do: {"warning", dgettext("admin", "Partial")}
  def sync_status_badge("failed", true), do: {"error", dgettext("admin", "Failed")}
  def sync_status_badge("pending", true), do: {"neutral", dgettext("admin", "Pending")}

  def sync_status_badge(status, true),
    do: {"neutral", if(status in [nil, ""], do: dgettext("admin", "Unknown"), else: status)}

  @spec encode_json(list() | nil) :: String.t()
  def encode_json(diagnostics) when is_list(diagnostics),
    do: Formata.JSON.encode!(diagnostics, pretty: true)

  def encode_json(_), do: "[]"

  defp normalize_item(item) when is_map(item) do
    string_map = Map.new(item, fn {key, value} -> {to_string(key), value} end)
    code = string_or_nil(string_map["code"])
    message = string_or_nil(string_map["message"])
    entry = string_or_nil(string_map["entry"])
    severity = normalize_severity(string_map["severity"], code, message)
    extra = Map.drop(string_map, @standard_keys)

    %{
      code: code,
      message: message,
      entry: entry,
      severity: severity,
      extra: extra
    }
  end

  defp normalize_item(other) do
    %{
      code: nil,
      message: inspect(other),
      entry: nil,
      severity: "warning",
      extra: %{}
    }
  end

  defp normalize_severity(value, _code, _message) when value in ["error", :error], do: "error"

  defp normalize_severity(value, _code, _message) when value in ["warning", :warning],
    do: "warning"

  defp normalize_severity(value, _code, _message) when value in ["info", :info], do: "info"

  defp normalize_severity(_value, code, message) do
    cond do
      is_binary(code) and String.ends_with?(code, "_failed") ->
        "error"

      is_binary(message) and String.starts_with?(message, ["git_failed:", "invalid_", "unsafe_"]) ->
        "error"

      true ->
        "warning"
    end
  end

  defp human_message("git_failed:" <> status, _code) when status != "",
    do: dgettext("admin", "Git command failed (exit %{status})", status: status)

  defp human_message("invalid_git_url", _code),
    do: dgettext("admin", "Invalid Git repository URL")

  defp human_message("invalid_marketplace", _code),
    do: dgettext("admin", "Marketplace manifest is missing or invalid")

  defp human_message("ambiguous_marketplace_entry", _code),
    do: dgettext("admin", "Duplicate plugin identifier in marketplace")

  defp human_message("unsupported_marketplace_source", _code),
    do: dgettext("admin", "Unsupported plugin source declaration")

  defp human_message("invalid_marketplace_source", _code),
    do: dgettext("admin", "Invalid plugin source declaration")

  defp human_message("invalid_marketplace_entry", _code),
    do: dgettext("admin", "Malformed marketplace entry")

  defp human_message("invalid_plugin_identity", _code),
    do: dgettext("admin", "Invalid plugin identifier")

  defp human_message("missing_plugin_path", _code),
    do: dgettext("admin", "Plugin directory not found in repository")

  defp human_message("unsafe_plugin_path", _code),
    do: dgettext("admin", "Unsafe plugin path rejected")

  defp human_message("catalog_commit_mismatch", _code),
    do: dgettext("admin", "Catalog commit changed during synchronization")

  defp human_message("snapshot_too_large", _code),
    do: dgettext("admin", "Repository snapshot exceeded size or file limits")

  defp human_message("unsupported_git_credential", _code),
    do: dgettext("admin", "Selected vault credential is not supported for Git authentication")

  defp human_message("plugin_validation_failed", _code),
    do: dgettext("admin", "Plugin package failed validation")

  defp human_message("source_changed", _code),
    do: dgettext("admin", "Source configuration changed during synchronization")

  defp human_message("source_disabled", _code),
    do: dgettext("admin", "Source is disabled")

  defp human_message("sync_failed", _code),
    do: dgettext("admin", "Synchronization failed")

  defp human_message(_message, _code), do: nil

  defp string_or_nil(nil), do: nil
  defp string_or_nil(""), do: nil
  defp string_or_nil(value) when is_binary(value), do: value
  defp string_or_nil(value) when is_atom(value), do: Atom.to_string(value)
  defp string_or_nil(value), do: to_string(value)

  defp prepend_if_present(list, nil), do: list
  defp prepend_if_present(list, value), do: [value | list]

  defp prepend_extra(list, _entry, extra) when map_size(extra) == 0, do: list
  defp prepend_extra(list, entry, extra), do: [{entry, extra} | list]
end
