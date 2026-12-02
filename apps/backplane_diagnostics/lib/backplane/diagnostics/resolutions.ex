defmodule Backplane.Diagnostics.Resolutions do
  @moduledoc "Auditable fix verification, deployment identity, coverage and recurrence."

  import Ecto.Query
  import Ecto.Changeset

  alias Backplane.Diagnostics.Events.Event
  alias Backplane.Diagnostics.Issues
  alias Backplane.Diagnostics.Issues.Issue
  alias Backplane.Diagnostics.Reports
  alias Backplane.Diagnostics.Runs.Run
  alias Backplane.DiagnosticsClient.Redaction
  alias Backplane.Repo

  @test_states ~w(reproduced fixed_in_test failed)
  @implementation_states ~w(proposed implemented merged)
  @issue_states ~w(open triaged fixing observing muted duplicate)
  @terminal_outcomes ~w(success failure cancelled rejected unknown_outcome)
  @coverage_invalidated "resolution_run_coverage_invalidated"

  defmodule Resolution do
    @moduledoc false
    use Ecto.Schema

    schema "diagnostics_resolutions" do
      field :issue_id, :id
      field :repository, :string
      field :fix_sha, :string
      field :fix_reference, :string
      field :change_identity, :string
      field :config_digest, :string
      field :supersedes_id, :id
      field :releases, {:array, :string}
      field :source_ids, {:array, :string}
      field :workload, :string
      field :min_runs, :integer, default: 10
      field :min_seconds, :integer, default: 3600
      field :test_state, :string, default: "not_added"
      field :implementation_state, :string, default: "proposed"
      field :deployment_state, :string, default: "not_observed"
      field :observation_state, :string, default: "insufficient_coverage"
      field :active, :boolean, default: true
      field :activation_at, :utc_datetime_usec
      field :deployed_at, :utc_datetime_usec
      field :recurrence_event_key, :id
      timestamps(type: :utc_datetime_usec)
    end
  end

  defmodule Check do
    @moduledoc false
    use Ecto.Schema

    schema "diagnostics_resolution_checks" do
      field :resolution_id, :id
      field :state, :string
      field :evidence_reference, :string
      field :actor, :string
      field :checked_at, :utc_datetime_usec
    end
  end

  defmodule Observation do
    @moduledoc false
    use Ecto.Schema

    @primary_key false
    schema "diagnostics_resolution_runs" do
      field :resolution_id, :id, primary_key: true
      field :source_id, :string, primary_key: true
      field :run_id, :string, primary_key: true
      field :event_key, :id
      field :outcome, :string
      field :observed_at, :utc_datetime_usec
    end
  end

  defmodule ManagementAction do
    @moduledoc false
    use Ecto.Schema

    schema "diagnostics_management_actions" do
      field :issue_id, :id
      field :entity_id, :id
      field :action, :string
      field :actor, :string
      field :recorded_at, :utc_datetime_usec
    end
  end

  def get(id) when is_integer(id), do: Repo.get(Resolution, id)
  def for_issue(issue_id), do: Repo.get_by(Resolution, issue_id: issue_id, active: true)

  def history(issue_id) do
    Repo.all(
      from r in Resolution, where: r.issue_id == ^issue_id, order_by: [desc: r.id], limit: 100
    )
  end

  def list do
    Repo.all(from r in Resolution, where: r.active, order_by: [desc: r.updated_at], limit: 50)
  end

  def propose(issue_id, attrs, actor) do
    Repo.transact(
      fn ->
        with %Issue{} <- lock_issue(issue_id),
             {:ok, resolution} <- changeset(issue_id, attrs) |> Repo.insert(log: false) do
          audit!(issue_id, "resolution_proposed", actor, resolution.id)
          refresh_report!(issue_id)
          {:ok, resolution}
        else
          nil -> {:error, :not_found}
          {:error, _} = error -> error
        end
      end,
      log: false
    )
  end

  @doc "Replaces the expected active revision atomically and preserves all of its evidence."
  def replace(id, attrs, actor) do
    Repo.transact(
      fn ->
        with %Resolution{} = previous <- get(id),
             %Issue{} = issue <- lock_issue(previous.issue_id),
             %Resolution{active: true} = current <- lock_resolution(id) do
          candidate = changeset(current.issue_id, attrs)

          if candidate.valid? do
            current |> change(active: false) |> Repo.update!(log: false)

            with {:ok, resolution} <-
                   candidate |> put_change(:supersedes_id, current.id) |> Repo.insert(log: false) do
              if issue.status not in ~w(muted duplicate),
                do: issue |> change(status: "fixing") |> Repo.update!(log: false)

              audit!(current.issue_id, "resolution_superseded", actor, current.id)
              audit!(current.issue_id, "resolution_proposed", actor, resolution.id)
              refresh_report!(current.issue_id)
              {:ok, resolution}
            end
          else
            {:error, candidate}
          end
        else
          %Resolution{active: false} -> {:error, :superseded}
          nil -> {:error, :not_found}
        end
      end,
      log: false
    )
  end

  def record_check(id, state, evidence, actor)
      when state in @test_states and is_binary(evidence) and byte_size(evidence) in 1..256 do
    modify(id, actor, "resolution_check_" <> state, fn issue, resolution ->
      Repo.insert!(
        %Check{
          resolution_id: id,
          state: state,
          evidence_reference: Redaction.summary(evidence, 256),
          actor: actor,
          checked_at: DateTime.utc_now()
        },
        log: false
      )

      activate(issue, resolution, %{test_state: state})
    end)
  end

  def record_check(_, _, _, _), do: {:error, :invalid_check}

  def implementation(id, state, actor) when state in @implementation_states do
    modify(id, actor, "resolution_implementation_" <> state, fn issue, resolution ->
      activate(issue, resolution, %{implementation_state: state})
    end)
  end

  def implementation(_, _, _), do: {:error, :invalid_state}

  def set_issue_state(issue_id, status, actor) when status in @issue_states do
    Repo.transact(
      fn ->
        case lock_issue(issue_id) do
          nil ->
            {:error, :not_found}

          issue ->
            next = issue |> change(status: status) |> Repo.update!(log: false)
            audit!(issue_id, "issue_" <> status, actor, nil)
            refresh_report!(issue_id)
            {:ok, next}
        end
      end,
      log: false
    )
  end

  def set_issue_state(_, _, _), do: {:error, :invalid_state}

  @doc "Records the actual terminal run and explicit occurrence identity in the projection transaction."
  def observe(%Event{} = event, run, issue_id, opts \\ []) do
    if incomplete_run?(run, opts), do: invalidate_coverage(run)

    if not is_integer(issue_id) and not Keyword.get(opts, :source_gap, false) and
         coverage_fact?(event, run),
       do: observe_coverage(event, run)

    if is_integer(issue_id), do: observe_recurrence(event, run, issue_id)
    :ok
  end

  def coverage(id) do
    Repo.one!(
      from row in Observation,
        join: resolution in Resolution,
        on: resolution.id == row.resolution_id,
        left_join: run in Run,
        on: run.source_id == row.source_id and run.run_id == row.run_id,
        left_join: invalidation in ManagementAction,
        on:
          invalidation.issue_id == resolution.issue_id and
            invalidation.action == @coverage_invalidated and invalidation.entity_id == run.id,
        where:
          row.resolution_id == ^id and
            (is_nil(resolution.activation_at) or row.observed_at >= resolution.activation_at) and
            is_nil(invalidation.id),
        select: %{
          runs: count(row.run_id),
          first: min(row.observed_at),
          last: max(row.observed_at),
          healthy: filter(count(row.run_id), row.outcome == "success")
        }
    )
  end

  def audit!(issue_id, action, actor, entity_id)
      when is_binary(actor) and byte_size(actor) in 1..128 do
    Repo.insert!(
      %ManagementAction{
        issue_id: issue_id,
        action: action,
        actor: actor,
        entity_id: entity_id,
        recorded_at: DateTime.utc_now()
      },
      log: false
    )
  end

  defp changeset(issue_id, attrs) do
    %Resolution{issue_id: issue_id}
    |> cast(attrs, [
      :repository,
      :fix_sha,
      :fix_reference,
      :change_identity,
      :config_digest,
      :releases,
      :source_ids,
      :workload,
      :min_runs,
      :min_seconds
    ])
    |> validate_required([:issue_id, :repository, :releases, :source_ids, :workload])
    |> validate_length(:repository, max: 256, count: :bytes)
    |> validate_length(:fix_reference, max: 256, count: :bytes)
    |> validate_length(:change_identity, max: 128, count: :bytes)
    |> validate_format(:config_digest, ~r/\A[0-9a-f]{64}\z/)
    |> validate_length(:workload, max: 128, count: :bytes)
    |> validate_format(:fix_sha, ~r/\A[0-9a-f]{40}(?:[0-9a-f]{24})?\z/)
    |> validate_list(:releases)
    |> validate_list(:source_ids)
    |> validate_number(:min_runs, greater_than: 0, less_than_or_equal_to: 10_000)
    |> validate_number(:min_seconds,
      greater_than_or_equal_to: 0,
      less_than_or_equal_to: 31_536_000
    )
    |> unique_constraint(:issue_id, name: :diagnostics_active_resolution)
  end

  defp validate_list(changeset, field) do
    validate_change(changeset, field, fn _, values ->
      if length(values) in 1..16 and Enum.all?(values, &valid_label?/1),
        do: [],
        else: [{field, "requires 1–16 bounded identifiers"}]
    end)
  end

  defp valid_label?(value),
    do: is_binary(value) and byte_size(value) in 1..128 and Redaction.summary(value, 128) == value

  defp modify(id, actor, action, update) do
    Repo.transact(
      fn ->
        with %Resolution{} = resolution <- get(id),
             %Issue{} = issue <- lock_issue(resolution.issue_id),
             %Resolution{active: true} = current <- lock_resolution(id) do
          next = update.(issue, current)
          audit!(issue.id, action, actor, id)
          refresh_report!(issue.id)
          {:ok, next}
        else
          _ -> {:error, :not_found}
        end
      end,
      log: false
    )
  end

  defp activate(issue, resolution, delta) do
    updated = struct(resolution, delta)
    ready = eligible?(issue.category, updated)

    observation_state =
      if resolution.recurrence_event_key, do: "recurred", else: "insufficient_coverage"

    fields =
      cond do
        ready and is_nil(resolution.activation_at) ->
          Map.merge(delta, %{
            activation_at: DateTime.utc_now(),
            observation_state: observation_state
          })

        not ready ->
          Map.merge(delta, %{
            activation_at: nil,
            observation_state: observation_state
          })

        true ->
          delta
      end

    if not ready and issue.status == "resolved",
      do: issue |> change(status: "observing") |> Repo.update!(log: false)

    resolution |> change(fields) |> Repo.update!(log: false)
  end

  defp eligible?(
         category,
         %{implementation_state: state, test_state: "fixed_in_test"} = resolution
       )
       when state in ["implemented", "merged"] do
    case category do
      "software_defect" -> is_binary(resolution.fix_sha)
      "configuration_or_compatibility" -> is_binary(resolution.config_digest)
      category when category in ~w(environment_failure upstream_failure) -> false
      _ -> is_binary(resolution.config_digest) or is_binary(resolution.fix_sha)
    end
  end

  defp eligible?(_, _), do: false

  defp coverage_fact?(
         %Event{
           id: key,
           event_type: "run_finished",
           historical: false,
           release: release,
           body: %{} = body
         },
         %Run{
           run_id: run_id,
           workload: workload,
           state_event_key: key,
           source_gap: false,
           sampled: false,
           truncated: false,
           clock_skew: false
         }
       )
       when is_binary(run_id) and is_binary(release) and is_binary(workload) do
    quality = body["quality"] || %{}

    body["result"]["outcome"] in @terminal_outcomes and
      not (quality["sampled"] == true or quality["truncated"] == true or
             quality["source_gap"] != nil)
  end

  defp coverage_fact?(_, _), do: false

  defp incomplete_run?(%Run{} = run, opts),
    do:
      run.source_gap or run.sampled or run.truncated or run.clock_skew or
        Keyword.get(opts, :source_gap, false)

  defp incomplete_run?(_, _), do: false

  defp invalidate_coverage(run) do
    candidates =
      Repo.all(
        from resolution in Resolution,
          join: observation in Observation,
          on: observation.resolution_id == resolution.id,
          where:
            resolution.active and observation.source_id == ^run.source_id and
              observation.run_id == ^run.run_id,
          order_by: resolution.issue_id,
          limit: 100,
          select: resolution
      )

    Enum.each(candidates, fn candidate ->
      issue = lock_issue(candidate.issue_id)
      resolution = lock_resolution(candidate.id)

      invalidated =
        Repo.exists?(
          from action in ManagementAction,
            where:
              action.issue_id == ^issue.id and action.action == @coverage_invalidated and
                action.entity_id == ^run.id
        )

      if resolution.active and not invalidated do
        # This action's entity is the native Run. Keep the original terminal observation intact.
        audit!(issue.id, @coverage_invalidated, "diagnostics-projector", run.id)

        if resolution.observation_state != "recurred" do
          healthy =
            eligible?(issue.category, resolution) and not is_nil(resolution.activation_at) and
              healthy_observation?(coverage(resolution.id), resolution)

          resolution
          |> change(
            observation_state:
              if(healthy, do: "healthy_observation", else: "insufficient_coverage")
          )
          |> Repo.update!(log: false)

          if not healthy and issue.status == "resolved",
            do: issue |> change(status: "observing") |> Repo.update!(log: false)
        end

        refresh_report!(issue.id)
      end
    end)
  end

  defp observe_coverage(event, run) do
    candidates =
      Repo.all(
        from r in Resolution,
          where:
            r.active and not is_nil(r.activation_at) and r.workload == ^run.workload and
              fragment("? = ANY(?)", type(^event.release, :string), r.releases) and
              fragment("? = ANY(?)", type(^event.source_id, :string), r.source_ids),
          order_by: r.issue_id,
          limit: 100
      )

    Enum.each(candidates, fn candidate ->
      issue = lock_issue(candidate.issue_id)
      resolution = lock_resolution(candidate.id)

      if eligible?(issue.category, resolution) and applicable?(resolution, event, run) and
           DateTime.compare(run.first_seen_at, resolution.activation_at) != :lt and
           resolution.observation_state != "recurred" do
        outcome = get_in(event.body, ["result", "outcome"])
        track_run(resolution, issue, event, run.run_id, outcome)
      end
    end)
  end

  defp track_run(resolution, issue, event, run_id, outcome) do
    {inserted, _} =
      Repo.insert_all(
        Observation,
        [
          %{
            resolution_id: resolution.id,
            source_id: event.source_id,
            run_id: run_id,
            event_key: event.id,
            observed_at: event.occurred_at,
            outcome: outcome
          }
        ],
        on_conflict: :nothing,
        log: false
      )

    if inserted == 1 do
      coverage = coverage(resolution.id)

      healthy = healthy_observation?(coverage, resolution)

      resolution
      |> change(
        deployed_at: resolution.deployed_at || event.occurred_at,
        deployment_state: "observed_on_source",
        observation_state: if(healthy, do: "healthy_observation", else: "insufficient_coverage")
      )
      |> Repo.update!(log: false)

      if issue.status in ["open", "fixing", "triaged", "observing", "resolved"] do
        issue
        |> change(status: if(healthy, do: "resolved", else: "observing"))
        |> Repo.update!(log: false)
      end

      refresh_report!(issue.id)
    end
  end

  defp healthy_observation?(coverage, resolution) do
    coverage.healthy >= resolution.min_runs and coverage.runs == coverage.healthy and
      DateTime.diff(coverage.last, coverage.first, :second) >= resolution.min_seconds
  end

  defp observe_recurrence(event, run, issue_id) do
    with %Issue{} = issue <- lock_issue(issue_id),
         %Resolution{} = current <- for_issue(issue_id),
         %Resolution{} = resolution <- lock_resolution(current.id),
         true <- eligible?(issue.category, resolution),
         true <- applicable?(resolution, event, run),
         true <- resolution.observation_state != "recurred" do
      resolution
      |> change(
        observation_state: "recurred",
        deployment_state: "observed_on_source",
        deployed_at: resolution.deployed_at || event.occurred_at,
        recurrence_event_key: event.id
      )
      |> Repo.update!(log: false)

      issue |> change(status: "reopened") |> Repo.update!(log: false)
      queue_recurrence(issue_id, event)
      refresh_report!(issue_id)
    end
  end

  defp applicable?(
         %Resolution{active: true, activation_at: %DateTime{} = activated} = resolution,
         event,
         run
       ) do
    workload = get_in(event.body, ["result", "workload"]) || Map.get(run || %{}, :workload)

    event.release in resolution.releases and event.source_id in resolution.source_ids and
      get_in(event.body, ["version", "repository"]) == resolution.repository and
      workload == resolution.workload and
      (is_nil(resolution.fix_sha) or event.git_sha == resolution.fix_sha) and
      (is_nil(resolution.config_digest) or
         get_in(event.body, ["version", "config_digest"]) == resolution.config_digest) and
      DateTime.compare(event.occurred_at, activated) != :lt and
      not covered_by_prior_revision?(resolution, run)
  end

  defp applicable?(_, _, _), do: false

  defp covered_by_prior_revision?(resolution, %Run{} = run) do
    Repo.exists?(
      from observation in Observation,
        join: prior in Resolution,
        on: prior.id == observation.resolution_id,
        where:
          prior.issue_id == ^resolution.issue_id and prior.id != ^resolution.id and
            observation.source_id == ^run.source_id and observation.run_id == ^run.run_id
    )
  end

  defp covered_by_prior_revision?(_, _), do: false

  defp queue_recurrence(issue_id, event) do
    Issues.enqueue_change(issue_id, event.id, "reopened", DateTime.utc_now())
  end

  defp refresh_report!(issue_id) do
    case Reports.refresh_current(issue_id, "verification_changed") do
      {:ok, _} -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp lock_issue(id),
    do: Repo.one(from issue in Issue, where: issue.id == ^id, lock: "FOR UPDATE")

  defp lock_resolution(id),
    do: Repo.one(from r in Resolution, where: r.id == ^id, lock: "FOR UPDATE")
end
