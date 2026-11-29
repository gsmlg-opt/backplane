defmodule Backplane.Plugins.Craft do
  @moduledoc "Create local plugins and compose new candidates from their immutable packages."
  import Ecto.Query
  alias Backplane.{Plugins, Repo}
  alias Backplane.PluginProtocol.Archive
  alias Backplane.Plugins.{Plugin, Release}

  def local?(%Plugin{source_id: nil, identity: identity}),
    do: not String.starts_with?(identity, "source:")

  def local?(_), do: false

  def create(manifest, skills, endpoints, attrs) do
    with {:ok, publisher} <- publisher(Map.get(attrs, :publisher, "local")) do
      attrs =
        Map.merge(Map.take(attrs, [:api_base_url, :mcp]), %{
          publisher: publisher,
          create_only: true
        })

      Plugins.compose_from_services(manifest, skills, endpoints, attrs)
    end
  end

  def import_archive(bytes, publisher) do
    with {:ok, publisher} <- publisher(publisher),
         do: Plugins.import_archive(bytes, %{publisher: publisher, create_only: true})
  end

  defp publisher(value) when is_binary(value) do
    name = String.trim(value)

    if name == "" or String.starts_with?(name, "source:"),
      do: {:error, :invalid_publisher},
      else: {:ok, name}
  end

  defp publisher(_), do: {:error, :invalid_publisher}

  @doc "Read form inputs for the newest version from its exact package and recorded service pins."
  def draft(plugin_id) do
    with {:ok, plugin} <- local_plugin(plugin_id),
         %Release{} = release <-
           Repo.one(
             from r in Release,
               where: r.plugin_id == ^plugin.id,
               order_by: [desc: r.inserted_at, desc: r.id],
               limit: 1
           ),
         {:ok, %{files: files}} <- unpack(release) do
      composition = release.provenance["composition"] || %{}
      endpoints = composition["mcp_endpoints"] || []

      with {:ok, mcp} <- custom_mcp(files["mcp.json"], endpoints) do
        {:ok,
         %{
           plugin: plugin,
           release_id: release.id,
           manifest: release.manifest,
           skills: composition["skills"] || [],
           mcp_endpoints: endpoints,
           mcp: mcp
         }}
      end
    else
      nil -> {:error, :no_releases}
      error -> error
    end
  end

  defp custom_mcp(nil, _endpoints), do: {:ok, nil}

  defp custom_mcp(bytes, endpoints) do
    case Formata.JSON.decode(bytes) do
      {:ok, %{"mcpServers" => servers} = config} when is_map(servers) ->
        hosted =
          Enum.map(endpoints, fn
            "" -> "backplane"
            name -> "backplane-" <> name
          end)

        custom = Map.put(config, "mcpServers", Map.drop(servers, hosted))
        if empty_mcp?(custom), do: {:ok, nil}, else: {:ok, custom}

      _ ->
        # Imported packages can carry a diagnostic for malformed MCP JSON. Expose
        # its original text in Craft so the operator can correct the next version.
        if String.valid?(bytes), do: {:ok, bytes}, else: {:error, :invalid_mcp_config}
    end
  end

  @doc "Build a candidate by applying new selections to one exact version of a local plugin."
  def revise(plugin_id, base_release_id, manifest, skills, endpoints, attrs)
      when is_map(manifest) and is_list(skills) and is_list(endpoints) and is_map(attrs) do
    with {:ok, plugin} <- local_plugin(plugin_id),
         %Release{plugin_id: ^plugin_id} = base <- Plugins.get_release(base_release_id),
         true <- manifest["name"] == plugin.name,
         {:ok, snapshot} <- unpack(base),
         attrs = Map.put(Map.take(attrs, [:api_base_url, :mcp]), :provenance, base.provenance),
         {:ok, mcp, provenance} <- Plugins.service_configuration(skills, endpoints, attrs),
         previous = get_in(base.provenance, ["composition", "skills"]) || [],
         selected = get_in(provenance, ["composition", "skills"]) || [],
         {:ok, files, new_selections} <- update_skills(snapshot.files, previous, selected) do
      files = update_mcp(files, mcp)

      Plugins.compose(manifest, new_selections, files, %{
        identity: plugin.identity,
        publisher: plugin.publisher,
        provenance: provenance,
        file_modes: Map.take(snapshot.modes, Map.keys(files))
      })
    else
      false -> {:error, :plugin_name_mismatch}
      {:error, _} = error -> error
      _ -> {:error, :not_found}
    end
  end

  def revise(_, _, _, _, _, _), do: {:error, :invalid_service_selection}

  defp local_plugin(id) do
    plugin = Plugins.get_plugin(id)
    if local?(plugin), do: {:ok, plugin}, else: {:error, :not_found}
  end

  defp unpack(release) do
    with {:ok, bytes} <- Plugins.verify_artifact(release.artifact, release.artifact_digest),
         do: Archive.unpack_with_metadata(bytes)
  end

  # Previous packages without recorded skill pins retain their bundled skill files.
  defp update_skills(files, previous, selected) do
    removed = previous -- selected
    added = selected -- previous
    prefixes = Enum.map(removed, &("skills/" <> &1["name"] <> "/"))
    files = Map.reject(files, fn {path, _} -> String.starts_with?(path, prefixes) end)
    added_prefixes = Enum.map(added, &"skills/#{&1["name"]}/")

    if Enum.any?(Map.keys(files), &String.starts_with?(&1, added_prefixes)),
      do: {:error, :component_collision},
      else: {:ok, files, added}
  end

  defp update_mcp(files, config) do
    unchanged =
      case files["mcp.json"] do
        nil -> empty_mcp?(config)
        bytes -> Formata.JSON.decode(bytes) == {:ok, config}
      end

    if unchanged, do: files, else: Map.put(files, "mcp.json", Formata.JSON.encode!(config))
  end

  defp empty_mcp?(config) do
    config == %{
      "$schema" => "https://agent-plugins.org/schemas/1.0.0/mcp.schema.json",
      "mcpServers" => %{}
    }
  end
end
