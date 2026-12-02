defmodule Backplane.Plugins do
  @moduledoc "Immutable plugin publication, selected channels and consumer installation reports."
  import Ecto.Query
  alias Backplane.Repo
  alias Backplane.PluginProtocol
  alias Backplane.PluginProtocol.Archive
  alias Backplane.Plugins.{Channel, Installation, Plugin, Release, Source}

  def list_plugins(_opts \\ []), do: Repo.all(from p in Plugin, order_by: p.identity)
  def get_plugin(id), do: get(Plugin, id)
  def get_installation(id), do: get(Installation, id)
  def get_release(id), do: get(Release, id)

  @doc "Set availability for one plugin or atomically for a selection of plugin IDs."
  def set_enabled(ids, enabled) when is_list(ids) and is_boolean(enabled) do
    with {:ok, ids} <- Ecto.Type.cast({:array, Ecto.UUID}, ids) do
      ids = Enum.uniq(ids)

      query = from p in Plugin, where: p.id in ^ids

      Repo.transact(fn ->
        with :ok <- check_sources(query, enabled) do
          {count, _} = update_enabled(query, enabled)
          if count == length(ids), do: {:ok, count}, else: {:error, :not_found}
        end
      end)
    else
      _ -> {:error, :not_found}
    end
  end

  def set_enabled(id, enabled) when is_boolean(enabled) do
    with {:ok, id} <- Ecto.UUID.cast(id) do
      query = from p in Plugin, where: p.id == ^id

      Repo.transact(fn ->
        with :ok <- check_sources(query, enabled) do
          case update_enabled(select(query, [p], p), enabled) do
            {1, [plugin]} -> {:ok, plugin}
            _ -> {:error, :not_found}
          end
        end
      end)
    else
      _ -> {:error, :not_found}
    end
  end

  defp check_sources(_plugins, false), do: :ok

  defp check_sources(plugins, true) do
    source_ids = select(plugins, [p], p.source_id)

    states =
      Repo.all(
        from s in Source,
          where: s.id in subquery(source_ids),
          order_by: s.id,
          lock: "FOR SHARE",
          select: s.enabled
      )

    if Enum.all?(states), do: :ok, else: {:error, :source_disabled}
  end

  defp update_enabled(query, enabled),
    do: Repo.update_all(query, set: [enabled: enabled, updated_at: DateTime.utc_now()])

  def list_releases(plugin_id),
    do:
      Repo.all(
        from r in Release, where: r.plugin_id == ^plugin_id, order_by: [desc: r.inserted_at]
      )

  @doc "The stable release for the admin detail page, falling back to the latest import."
  def get_detail_release(plugin_id) do
    Repo.one(
      from r in Release,
        left_join: c in Channel,
        on: c.plugin_id == r.plugin_id and c.name == "stable" and c.release_id == r.id,
        where: r.plugin_id == ^plugin_id,
        order_by: [asc: is_nil(c.id), desc: r.inserted_at, desc: r.id],
        limit: 1
    )
  end

  @doc "Fetch the requested version only if it belongs to this plugin."
  def get_detail_release!(plugin_id, release_id) do
    case Ecto.UUID.cast(release_id) do
      {:ok, id} -> Repo.get_by!(Release, plugin_id: plugin_id, id: id)
      :error -> raise Ecto.NoResultsError, queryable: Release
    end
  end

  def list_channels, do: Repo.all(from c in Channel, order_by: [c.name, c.plugin_id])

  @doc "Release metadata for selection lists, without loading package archives."
  def list_release_summaries(plugin_id \\ nil) do
    fields = Release.__schema__(:fields) -- [:artifact, :raw_manifest]

    query =
      from r in Release, order_by: [r.plugin_id, desc: r.inserted_at], select: struct(r, ^fields)

    query = if plugin_id, do: where(query, [r], r.plugin_id == ^plugin_id), else: query
    Repo.all(query)
  end

  def list_sources, do: Repo.all(from s in Source, order_by: s.name)
  def get_source(id), do: get(Source, id)

  def create_source(attrs), do: %Source{} |> Source.changeset(attrs) |> Repo.insert()

  def update_source(%Source{id: id}, attrs) do
    Repo.transact(fn ->
      with %Source{} = source <-
             Repo.one(from s in Source, where: s.id == ^id, lock: "FOR UPDATE"),
           {:ok, saved} <- source |> Source.changeset(attrs) |> Repo.update() do
        if source.enabled and not saved.enabled do
          update_enabled(from(p in Plugin, where: p.source_id == ^id and p.enabled), false)
        end

        {:ok, saved}
      else
        nil -> {:error, :not_found}
        error -> error
      end
    end)
  end

  def delete_source(%Source{} = source), do: Repo.delete(source, allow_stale: true)
  def sync_source(id, opts \\ []), do: Backplane.Plugins.Sync.run(id, opts)

  def import_archive(bytes, attrs \\ %{}) when is_binary(bytes) do
    with {:ok, %{files: files, modes: modes}} <- Archive.unpack_with_metadata(bytes),
         do: import_files(files, Map.put(attrs, :file_modes, modes))
  end

  def import_files(files, attrs \\ %{}) do
    with {:ok, prepared} <- prepare_import(files, attrs), do: import_prepared(prepared)
  end

  @doc false
  def prepare_import(files, attrs) do
    with {:ok, files, modes} <-
           Backplane.Plugins.Package.normalize(files, value(attrs, :file_modes, %{})),
         {:ok, package} <- PluginProtocol.load(files),
         {:ok, artifact} <- Archive.pack(files, modes: modes) do
      manifest = package.manifest
      publisher = value(attrs, :publisher, "local")
      path = value(attrs, :source_path)

      {:ok,
       %{
         plugin: %{
           identity: value(attrs, :identity, publisher <> "/" <> manifest["name"]),
           publisher: publisher,
           name: manifest["name"],
           source_id: value(attrs, :source_id)
         },
         create_only: value(attrs, :create_only, false),
         release: %{
           manifest: manifest,
           raw_manifest: Map.fetch!(files, "plugin.json"),
           upstream_version: manifest["version"],
           artifact: artifact,
           artifact_digest: Archive.digest(artifact),
           source_commit: value(attrs, :source_commit),
           source_path: if(path == "", do: ".", else: path),
           provenance: value(attrs, :provenance, %{}),
           diagnostics: json(package.diagnostics)
         }
       }}
    end
  end

  @doc false
  def import_prepared(%{plugin: attrs, release: release_attrs, create_only: create_only}) do
    Repo.transact(fn ->
      source_id = import_source_id(attrs.identity, attrs.source_id)
      lock_import_source(source_id)
      lock("plugin:" <> attrs.identity)

      existing = Repo.get_by(Plugin, identity: attrs.identity)

      if existing && existing.source_id != source_id, do: Repo.rollback(:source_mismatch)
      if existing && create_only, do: Repo.rollback(:plugin_exists)

      plugin =
        existing ||
          unwrap(Repo.insert(Plugin.changeset(%Plugin{}, %{attrs | source_id: source_id})))

      query =
        from r in Release,
          where: r.plugin_id == ^plugin.id and r.artifact_digest == ^release_attrs.artifact_digest

      query =
        if is_nil(release_attrs.source_commit),
          do: where(query, [r], is_nil(r.source_commit)),
          else: where(query, [r], r.source_commit == ^release_attrs.source_commit)

      release =
        Repo.one(query) ||
          unwrap(
            Repo.insert(
              Release.changeset(%Release{}, Map.put(release_attrs, :plugin_id, plugin.id))
            )
          )

      {:ok, release}
    end)
  end

  defp import_source_id(identity, supplied_id) do
    identity_id = identity_source_id(identity)

    if identity_id && supplied_id && identity_id != supplied_id,
      do: Repo.rollback(:source_mismatch)

    supplied_id || identity_id ||
      Repo.one(from p in Plugin, where: p.identity == ^identity, select: p.source_id)
  end

  defp identity_source_id("source:" <> identity) do
    case String.split(identity, "/", parts: 2) do
      [id, _key] -> if Ecto.UUID.cast(id) == {:ok, id}, do: id
      _ -> nil
    end
  end

  defp identity_source_id(_identity), do: nil

  defp lock_import_source(nil), do: :ok

  defp lock_import_source(id) do
    case Repo.one(from s in Source, where: s.id == ^id, lock: "FOR SHARE", select: s.enabled) do
      true -> :ok
      false -> Repo.rollback(:source_disabled)
      nil -> Repo.rollback(:not_found)
    end
  end

  @doc "Compose from exact immutable skill revisions, including every file in each bundle."
  def compose(manifest, selections, files \\ %{}, attrs \\ %{}) do
    initial_modes = value(attrs, :file_modes, %{})

    Enum.reduce_while(selections, {:ok, files, initial_modes}, fn selection, {:ok, acc, modes} ->
      case skill_files(selection) do
        {:ok, skill_files, skill_modes} ->
          if Enum.any?(Map.keys(skill_files), &Map.has_key?(acc, &1)),
            do: {:halt, {:error, :component_collision}},
            else: {:cont, {:ok, Map.merge(acc, skill_files), Map.merge(modes, skill_modes)}}

        error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, composed, modes} ->
        import_files(
          put_manifest(composed, manifest),
          Map.put(attrs, :file_modes, modes)
        )

      error ->
        error
    end
  end

  defp put_manifest(files, manifest) do
    if is_binary(files["plugin.json"]) and
         Formata.JSON.decode(files["plugin.json"]) == {:ok, manifest},
       do: files,
       else: Map.put(files, "plugin.json", Formata.JSON.encode!(manifest))
  end

  @doc "Available hosted MCP surfaces for plugin composition."
  def mcp_options do
    [{"Main MCP Hub", ""} | Enum.map(hosted_mcp_endpoints(), &{&1.name, &1.name})]
  end

  @doc """
  Compose immutable skill bundles and selected hosted MCP endpoints.

  The empty endpoint name selects the main MCP Hub. Other names must identify
  enabled named endpoints with MCP enabled. MCP URLs use `:api_base_url`;
  authentication is configured by the consumer for each server. Optional `:mcp`
  attributes supply standard MCP declarations to merge with the hosted servers.
  """
  def compose_from_services(manifest, selections, endpoint_names, attrs \\ %{})

  def compose_from_services(manifest, selections, endpoint_names, attrs)
      when is_map(manifest) and is_list(selections) and is_list(endpoint_names) and is_map(attrs) do
    with {:ok, config, provenance} <- service_configuration(selections, endpoint_names, attrs) do
      files = %{"mcp.json" => Formata.JSON.encode!(config)}
      compose(manifest, selections, files, Map.put(attrs, :provenance, provenance))
    end
  end

  def compose_from_services(_, _, _, _), do: {:error, :invalid_service_selection}

  @doc false
  def service_configuration(selections, endpoint_names, attrs) do
    with true <- Enum.all?(selections, &is_map/1),
         {:ok, hosted} <- hosted_mcp_servers(endpoint_names, value(attrs, :api_base_url)),
         {:ok, servers} <- merge_mcp_servers(value(attrs, :mcp), hosted) do
      config = %{
        "$schema" => "https://agent-plugins.org/schemas/1.0.0/mcp.schema.json",
        "mcpServers" => servers
      }

      composition = %{
        "api_base_url" =>
          if(endpoint_names == [],
            do: nil,
            else: String.trim_trailing(value(attrs, :api_base_url), "/")
          ),
        "mcp_endpoints" => Enum.uniq(endpoint_names)
      }

      pins =
        for selection <- selections do
          Map.new(~w(skill_id revision name)a, &{Atom.to_string(&1), value(selection, &1)})
        end

      composition = if pins == [], do: composition, else: Map.put(composition, "skills", pins)
      {:ok, config, Map.put(value(attrs, :provenance, %{}), "composition", composition)}
    else
      false -> {:error, :invalid_service_selection}
      error -> error
    end
  end

  defp merge_mcp_servers(nil, hosted), do: {:ok, hosted}

  defp merge_mcp_servers(config, hosted) when is_map(config) do
    case Backplane.PluginProtocol.MCP.discover(Formata.JSON.encode!(config), []) do
      {custom, []} ->
        if Enum.any?(Map.keys(hosted), &Map.has_key?(custom, &1)),
          do: {:error, :component_collision},
          else: {:ok, Map.merge(custom, hosted)}

      _ ->
        {:error, :invalid_mcp_config}
    end
  end

  defp merge_mcp_servers(_, _), do: {:error, :invalid_mcp_config}

  defp hosted_mcp_servers([], _base_url), do: {:ok, %{}}

  defp hosted_mcp_servers(endpoint_names, base_url) do
    available = ["" | Enum.map(hosted_mcp_endpoints(), & &1.name)]

    with true <- Enum.all?(endpoint_names, &(&1 in available)),
         {:ok, base_url} <- public_api_base_url(base_url) do
      servers =
        endpoint_names
        |> Enum.uniq()
        |> Map.new(fn name ->
          {server_name, path} =
            if name == "",
              do: {"backplane", "/mcp"},
              else: {"backplane-" <> name, "/endpoints/" <> name <> "/mcp"}

          {server_name,
           %{
             "type" => "streamable-http",
             "url" => base_url <> path
           }}
        end)

      {:ok, servers}
    else
      false -> {:error, :unavailable_mcp_endpoint}
      error -> error
    end
  end

  defp hosted_mcp_endpoints do
    Enum.filter(Backplane.Endpoints.list(), &(&1.enabled and &1.mcp_enabled))
  end

  defp public_api_base_url(base_url) when is_binary(base_url) do
    with {:ok, uri} <- URI.new(base_url),
         true <- is_nil(uri.query) and is_nil(uri.fragment),
         true <-
           Backplane.PluginProtocol.MCP.valid?(%{
             "type" => "streamable-http",
             "url" => base_url
           }) do
      {:ok, String.trim_trailing(base_url, "/")}
    else
      _ -> {:error, :invalid_api_base_url}
    end
  end

  defp public_api_base_url(_), do: {:error, :invalid_api_base_url}

  def publish_release(release_id, channel \\ "stable") do
    Repo.transact(fn ->
      release = get_release(release_id) || Repo.rollback(:not_found)
      lock("plugin:" <> release.plugin_id)

      release =
        if release.published_at,
          do: release,
          else:
            unwrap(Repo.update(Ecto.Changeset.change(release, published_at: DateTime.utc_now())))

      current = Repo.get_by(Channel, plugin_id: release.plugin_id, name: channel) || %Channel{}

      unwrap(
        Repo.insert_or_update(
          Channel.changeset(current, %{
            plugin_id: release.plugin_id,
            release_id: release.id,
            name: channel
          })
        )
      )

      {:ok, release}
    end)
  end

  def catalog(opts \\ []) do
    channel = Keyword.get(opts, :channel, "stable")

    rows =
      Repo.all(
        from p in Plugin,
          join: c in Channel,
          on: c.plugin_id == p.id,
          join: r in Release,
          on: r.id == c.release_id,
          where: p.enabled and c.name == ^channel,
          order_by: p.identity,
          select: {p, r}
      )

    %{data: Enum.map(rows, fn {p, r} -> descriptor(p, r) end), next_cursor: nil}
  end

  def resolve(plugin_id, release_id \\ nil, opts \\ []) do
    with %Plugin{enabled: true} = plugin <- get_plugin(plugin_id),
         %Release{} = release <- selected_release(plugin.id, release_id, opts),
         true <- release.plugin_id == plugin.id and not is_nil(release.published_at) do
      {:ok, descriptor(plugin, release)}
    else
      _ -> {:error, :not_found}
    end
  end

  def artifact(plugin_id, release_id) do
    with {:ok, descriptor} <- resolve(plugin_id, release_id),
         do: artifact_by_digest(descriptor.artifact_digest)
  end

  def artifact_by_digest(digest) do
    artifact =
      Repo.one(
        from r in Release,
          join: p in Plugin,
          on: p.id == r.plugin_id,
          where: p.enabled and r.artifact_digest == ^digest and not is_nil(r.published_at),
          select: r.artifact,
          limit: 1
      )

    verify_artifact(artifact, digest)
  end

  @doc false
  def verify_artifact(nil, _digest), do: {:error, :not_found}

  def verify_artifact(bytes, digest) do
    if Archive.digest(bytes) == digest,
      do: {:ok, bytes},
      else: {:error, :integrity_mismatch}
  end

  def list_installations(opts \\ []) do
    query = from i in Installation, order_by: [asc: i.target, asc: i.plugin_id]

    query =
      if target = Keyword.get(opts, :target),
        do: where(query, [i], i.target == ^target),
        else: query

    Repo.all(query)
  end

  def set_desired(target, plugin_id, release_id, attrs \\ %{}) do
    with {:ok, _} <- resolve(plugin_id, release_id) do
      Repo.transact(fn ->
        lock("installation:" <> target <> ":" <> plugin_id)

        installation =
          Repo.get_by(Installation, target: target, plugin_id: plugin_id) || %Installation{}

        attrs = %{
          target: target,
          plugin_id: plugin_id,
          desired_release_id: release_id,
          enabled: value(attrs, :enabled, true)
        }

        {:ok, unwrap(Repo.insert_or_update(Installation.changeset(installation, attrs)))}
      end)
    end
  end

  def report_installation(id, attrs) do
    case get(Installation, id) do
      nil ->
        {:error, :not_found}

      installation ->
        actual = value(attrs, :actual_release_id, installation.actual_release_id)

        with :ok <- check_actual(installation.plugin_id, actual) do
          installation
          |> Installation.changeset(%{
            actual_release_id: actual,
            status: value(attrs, :status, "installed"),
            actual_enabled:
              value(attrs, :actual_enabled, value(attrs, :enabled, installation.actual_enabled)),
            components: safe_components(value(attrs, :components, installation.components)),
            diagnostics: safe_diagnostics(value(attrs, :diagnostics, installation.diagnostics)),
            reported_at: DateTime.utc_now()
          })
          |> Repo.update()
        end
    end
  end

  defp safe_components(components) when is_map(components) do
    Map.new(components, fn {name, report} ->
      status = if is_map(report), do: value(report, :status), else: report

      status =
        if is_binary(status) or is_atom(status),
          do: to_string(status || "unavailable"),
          else: "unavailable"

      status =
        if status in ~w(ready available unavailable pending installed enabled disabled failed authentication_required),
          do: status,
          else: "unavailable"

      {to_string(name), %{"status" => status}}
    end)
  end

  defp safe_components(_), do: %{}

  defp safe_diagnostics(diagnostics) when is_list(diagnostics) do
    Enum.map(diagnostics, fn _ ->
      %{"code" => "consumer_report", "message" => "Consumer reported a component issue"}
    end)
  end

  defp safe_diagnostics(_), do: []

  defp check_actual(_plugin_id, nil), do: :ok

  defp check_actual(plugin_id, release_id) do
    with {:ok, id} <- Ecto.UUID.cast(release_id),
         true <-
           Repo.exists?(
             from r in Release,
               where: r.id == ^id and r.plugin_id == ^plugin_id and not is_nil(r.published_at)
           ) do
      :ok
    else
      _ -> {:error, :not_found}
    end
  end

  defp selected_release(plugin_id, nil, opts) do
    channel = Keyword.get(opts, :channel, "stable")

    Repo.one(
      from r in Release,
        join: c in Channel,
        on: c.release_id == r.id,
        where: c.plugin_id == ^plugin_id and c.name == ^channel
    )
  end

  defp selected_release(_plugin_id, id, _opts), do: get_release(id)

  @doc false
  def descriptor(plugin, release) do
    %{
      plugin_id: plugin.id,
      identity: plugin.identity,
      publisher: plugin.publisher,
      name: release.manifest["name"],
      release_id: release.id,
      manifest: release.manifest,
      upstream_version: release.upstream_version,
      artifact_digest: release.artifact_digest,
      artifact_url: "/plugin-protocol/v1/artifacts/" <> release.artifact_digest,
      source_commit: release.source_commit,
      source_path: release.source_path,
      diagnostics: release.diagnostics,
      published_at: release.published_at
    }
  end

  defp skill_files(selection) do
    id = value(selection, :skill_id)
    revision = value(selection, :revision)
    name = value(selection, :name)

    if is_binary(revision) and is_binary(name) and Regex.match?(~r/\A[a-z0-9][a-z0-9-]*\z/, name) do
      with {:ok, bytes} <- Backplane.Skills.Publication.artifact(id, revision) do
        dir = Path.join(System.tmp_dir!(), "plugin-skill-" <> Ecto.UUID.generate())
        File.mkdir_p!(dir)
        path = Path.join(dir, "skill.tar.gz")

        try do
          File.write!(path, bytes)

          with {:ok, bundle} <- Backplane.Skills.Publication.inspect_archive(path, id) do
            {:ok, entries} = :erl_tar.table(String.to_charlist(path), [:verbose, :compressed])

            entrypoint =
              Enum.find(entries, fn {path, type, _, _, _, _, _} ->
                type == :regular and Path.basename(to_string(path)) == "SKILL.md"
              end)

            root = entrypoint |> elem(0) |> to_string() |> Path.dirname()

            modes =
              entries
              |> Enum.filter(fn {_, type, _, _, _, _, _} -> type == :regular end)
              |> Map.new(fn {path, _, _, _, mode, _, _} ->
                {"skills/" <> name <> "/" <> Path.relative_to(to_string(path), root),
                 Bitwise.band(mode, 0o777)}
              end)

            {:ok,
             Map.new(bundle.files, fn {path, bytes} ->
               {"skills/" <> name <> "/" <> path, bytes}
             end), modes}
          end
        after
          File.rm_rf!(dir)
        end
      end
    else
      {:error, :exact_skill_revision_required}
    end
  end

  defp get(schema, id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Repo.get(schema, id)
      :error -> nil
    end
  end

  defp value(map, key, default \\ nil),
    do: Map.get(map, key, Map.get(map, to_string(key), default))

  defp json(value), do: value |> Formata.JSON.encode!() |> Formata.JSON.decode!()

  defp lock(value),
    do: Ecto.Adapters.SQL.query!(Repo, "SELECT pg_advisory_xact_lock(hashtext($1))", [value])

  defp unwrap({:ok, value}), do: value
  defp unwrap({:error, reason}), do: Repo.rollback(reason)
end
