defmodule Backplane.Plugins.Craft do
  @moduledoc "Create local plugins and compose new candidates from their immutable packages."
  import Ecto.Query
  alias Backplane.{Plugins, Repo}
  alias Backplane.PluginProtocol.Archive
  alias Backplane.Plugins.{Builds, PackageDiff, Plugin, Release}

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

  @doc "Read one exact package. Require an explicit build whenever a release has multiple origins."
  def draft(plugin_id, release_id \\ nil, build_id \\ nil) do
    with {:ok, plugin} <- local_plugin(plugin_id),
         %Release{plugin_id: ^plugin_id} = release <- base_release(plugin.id, release_id),
         {:ok, snapshot} <- unpack(release),
         {:ok, build} <- Builds.select_base(release, build_id, snapshot),
         endpoints = Builds.endpoints(build.provenance),
         {:ok, mcp} <- custom_mcp(snapshot.files["mcp.json"], endpoints) do
      {:ok,
       %{
         plugin: plugin,
         release_id: release.id,
         build_id: build.id,
         manifest: release.manifest,
         skills: Builds.pins(build.inputs),
         mcp_endpoints: endpoints,
         mcp: mcp
       }}
    else
      nil when is_nil(release_id) -> {:error, :no_releases}
      {:error, _} = error -> error
      _ -> {:error, :not_found}
    end
  end

  defp base_release(plugin_id, nil) do
    Repo.one(
      from r in Release,
        where: r.plugin_id == ^plugin_id,
        order_by: [desc: r.inserted_at, desc: r.id],
        limit: 1
    )
  end

  defp base_release(_, release_id), do: Plugins.get_release(release_id)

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
  def revise(plugin_id, base_release_id, manifest, skills, endpoints, attrs) do
    with {:ok, prepared, _} <-
           prepare(plugin_id, base_release_id, manifest, skills, endpoints, attrs),
         do: Plugins.import_prepared(prepared)
  end

  @doc "Compare the package that would be saved, without writing or executing anything."
  def preview(plugin_id, base_release_id, manifest, skills, endpoints, attrs) do
    with {:ok, prepared, before} <-
           prepare(plugin_id, base_release_id, manifest, skills, endpoints, attrs),
         {:ok, candidate} <- Archive.unpack_with_metadata(prepared.release.artifact) do
      {:ok, PackageDiff.compare(before, candidate)}
    end
  end

  defp prepare(plugin_id, base_release_id, manifest, skills, endpoints, attrs)
       when is_map(manifest) and is_list(skills) and is_list(endpoints) and is_map(attrs) do
    with {:ok, plugin} <- local_plugin(plugin_id),
         %Release{plugin_id: ^plugin_id} = base <- Plugins.get_release(base_release_id),
         true <- manifest["name"] == plugin.name,
         {:ok, snapshot} <- unpack(base),
         {:ok, build} <- Builds.select_base(base, attrs[:build_id], snapshot),
         {:ok, mcp, provenance} <- services(build, snapshot.files, skills, endpoints, attrs),
         selected = get_in(provenance, ["composition", "skills"]) || [],
         {:ok, files, retained, added} <- update_skills(snapshot.files, build.inputs, selected),
         files = update_mcp(files, mcp),
         {:ok, prepared} <-
           Plugins.prepare_composition(manifest, added, files, %{
             identity: plugin.identity,
             publisher: plugin.publisher,
             provenance: provenance,
             file_modes: Map.take(snapshot.modes, Map.keys(files)),
             base: build,
             retained_inputs: retained
           }) do
      {:ok, prepared, snapshot}
    else
      false -> {:error, :plugin_name_mismatch}
      {:error, _} = error -> error
      _ -> {:error, :not_found}
    end
  end

  defp prepare(_, _, _, _, _, _), do: {:error, :invalid_service_selection}

  defp services(build, files, skills, endpoints, attrs) do
    previous = Builds.endpoints(build.provenance)

    with {:ok, custom} <- custom_mcp(files["mcp.json"], previous) do
      attrs = attrs |> Map.put(:provenance, build.provenance) |> Map.put_new(:mcp, custom)

      case build.provenance do
        %{"composition" => %{"api_base_url" => url}}
        when endpoints == previous and is_binary(url) ->
          Plugins.service_configuration(skills, endpoints, Map.put(attrs, :api_base_url, url))

        _ ->
          Plugins.service_configuration(skills, endpoints, attrs)
      end
    end
  end

  defp local_plugin(id) do
    plugin = Plugins.get_plugin(id)
    if local?(plugin), do: {:ok, plugin}, else: {:error, :not_found}
  end

  defp unpack(release) do
    with {:ok, bytes} <- Plugins.verify_artifact(release.artifact, release.artifact_digest),
         do: Archive.unpack_with_metadata(bytes)
  end

  # Previous packages without recorded skill pins retain their bundled skill files.
  defp update_skills(files, inputs, selected) do
    previous = Builds.pins(inputs)
    removed = previous -- selected
    added = selected -- previous
    removed_paths = MapSet.new(removed, &("skills/" <> &1["name"]))
    retained = Enum.reject(inputs, &MapSet.member?(removed_paths, &1.path))
    prefixes = Enum.map(removed_paths, &(&1 <> "/"))
    files = Map.reject(files, fn {path, _} -> String.starts_with?(path, prefixes) end)
    previous_ids = Map.new(previous, &{&1["name"], &1["skill_id"]})

    # Changing an existing mount must never select a different same-named source.
    if Enum.any?(added, fn pin ->
         Map.get(previous_ids, pin["name"], pin["skill_id"]) != pin["skill_id"]
       end),
       do: {:error, :component_collision},
       else: {:ok, files, retained, added}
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
