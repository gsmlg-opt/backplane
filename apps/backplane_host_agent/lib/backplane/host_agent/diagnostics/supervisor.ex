defmodule Backplane.HostAgent.Diagnostics.Supervisor do
  @moduledoc false

  use Supervisor

  alias Backplane.DiagnosticsClient.{Envelope, Receipt, Redaction}
  alias Backplane.HostAgent.Diagnostics.{Spool, Uploader}
  alias Backplane.HostAgent.Diagnostics.Collectors.Runner

  @runtime Backplane.HostAgent.Diagnostics.RuntimeSupervisor

  def ensure_started(%{enabled: true} = config, previous) do
    if is_pid(previous) and Process.alive?(previous) do
      previous
    else
      case DynamicSupervisor.start_child(@runtime, {__MODULE__, config}) do
        {:ok, child} -> child
        {:error, _} -> nil
      end
    end
  end

  def ensure_started(_config, _previous), do: nil

  def stop(child) when is_pid(child), do: DynamicSupervisor.terminate_child(@runtime, child)
  def stop(_child), do: :ok

  def child_spec(config) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [config]},
      restart: :temporary,
      type: :supervisor
    }
  end

  def start_link(config), do: Supervisor.start_link(__MODULE__, config)

  @impl true
  def init(config) do
    spool_opts =
      config
      |> Map.take([:path, :max_bytes, :source_max_bytes, :disk_max_bytes, :max_age_seconds])
      |> Map.to_list()

    uploader_opts = Keyword.new(Map.take(config, [:delivery_enabled, :interval_ms]))

    children = [
      {Spool, [name: Spool] ++ spool_opts},
      {Uploader, [name: Uploader] ++ uploader_opts}
    ]

    Supervisor.init(children ++ collector_children(config), strategy: :rest_for_one)
  end

  defp collector_children(%{collector_targets: [_ | _] = targets} = config) do
    [
      {Runner,
       targets: targets,
       cursor_path: config.path <> ".cursors",
       docker_socket: config.docker_socket,
       close_epoch: fn source_id, epoch -> Spool.close_epoch(Spool, source_id, epoch) end,
       prepare_observation: fn source_id, record ->
         prepare_observation(config.sources, source_id, record)
       end,
       emit: fn source_id, observation ->
         emit_observation(config.sources, source_id, observation)
       end}
    ]
  end

  defp collector_children(_), do: []

  @doc false
  def prepare_observation(sources, source_id, record, spool \\ Spool) do
    with %{enabled: true} = source <- Map.get(sources, source_id) do
      if is_binary(record["digest"]) do
        with {:ok, _, digest} <- Envelope.seal(record["fields"]),
             true <- digest == record["digest"],
             true <-
               record["fields"]["event_id"] == record["id"] and
                 record["fields"]["source_id"] == source_id and
                 record["fields"]["application"] == source.application do
          {:ok, record}
        else
          _ -> {:error, :invalid_frozen_observation}
        end
      else
        case Spool.collector_disposition(
               spool,
               source_id,
               record["id"],
               record["fields"]["producer_epoch"],
               record["fields"]["source_sequence"]
             ) do
          :unknown ->
            event = collector_event(source, record["id"], record["fields"])

            with {:ok, _, digest} <- Envelope.seal(event),
                 do: {:ok, %{"id" => record["id"], "fields" => event, "digest" => digest}}

          result ->
            result
        end
      end
    else
      _ -> {:error, :collector_source_unavailable}
    end
  catch
    :exit, _ -> {:error, :collector_intake_failed}
  end

  @doc false
  def emit_observation(
        sources,
        source_id,
        %{id: id, fields: event, digest: digest},
        spool \\ Spool
      ) do
    with %{enabled: true} = source <- Map.get(sources, source_id),
         true <-
           event["event_id"] == id and event["source_id"] == source_id and
             event["application"] == source.application,
         {:ok, _, ^digest} <- Envelope.seal(event) do
      source =
        Map.merge(source, %{
          repository: get_in(event, ["version", "repository"]),
          service_instance: event["service_instance"]
        })

      entries = [Receipt.entry(event, digest)]
      reply = Spool.ingest(spool, source, id, entries)

      case Receipt.reconcile(reply, :local, id, entries)[id] do
        %{"status" => status} when status in ~w(stored duplicate) ->
          :ok

        %{"status" => "permanent_rejection", "reason" => reason}
        when reason in ~w(expired dead_letter) ->
          {:terminal_loss, reason}

        _ ->
          {:error, :collector_intake_failed}
      end
    else
      _ -> {:error, :collector_intake_failed}
    end
  catch
    :exit, _ -> {:error, :collector_intake_failed}
  end

  defp collector_event(source, id, fields) do
    fields
    |> Map.merge(%{
      "event_id" => id,
      "schema_version" => 1,
      "source_id" => source.id,
      "application" => source.application
    })
    |> put_present("service_instance", source.service_instance)
    |> Map.update(
      "version",
      put_present(%{}, "repository", source.repository),
      &put_present(&1, "repository", source.repository)
    )
    |> Redaction.project()
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
