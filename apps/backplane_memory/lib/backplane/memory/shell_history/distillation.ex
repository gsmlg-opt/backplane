defmodule Backplane.Memory.ShellHistory.Distillation do
  @moduledoc """
  Trusted operator API for explicitly selected, public History summaries.

  Selection, model authorization and human publication are separate operations.
  Every operation revalidates the History grant and source revisions. Only the
  model proposal runs outside the group-locked authorization transaction. Neither
  jobs, the model, Events nor Records receive original commands or History refs.
  """

  import Ecto.Query

  alias Backplane.Memory.ShellHistory

  alias Backplane.Memory.ShellHistory.Distillation.{
    Candidate,
    Config,
    Evidence,
    Lifecycle,
    Policy,
    Publisher,
    Source,
    Worker
  }

  alias Backplane.Memory.ShellHistory.Distillation.Task, as: DistillationTask

  @terminal ~w(invalidated expired empty)
  @safe_errors ~w(model_unavailable invalid_model_response invalid_candidate insufficient_evidence unsafe_public_text)a

  @doc "Authorize only the supplied public summary versions; no model is called or queued."
  def authorize_summaries(host_id, account, attrs) do
    with :ok <- enabled(),
         {:ok, selection} <- Policy.task(attrs, DateTime.utc_now()) do
      ShellHistory.with_access(host_id, account, :distill, fn access ->
        refs = selection.summaries |> Enum.flat_map(& &1.sources) |> Enum.uniq()
        texts = Policy.task_texts(selection, selection.summaries)

        with :ok <- verify_public(access, refs, texts) do
          persist_selection(access, selection)
        end
      end)
    end
  end

  @doc "Separately approve a model, bounded call budget and expiry for this exact task digest."
  def authorize_model(host_id, account, task_id, attrs) do
    with :ok <- enabled() do
      with_task(host_id, account, task_id, fn access, task ->
        with :ok <- live(task),
             {:ok, grant} <- Policy.model_authorization(attrs, task, DateTime.utc_now()),
             {:ok, _evidence, _refs} <- verify_task(access, task) do
          authorize_model_locked(task, grant)
        end
      end)
    end
  end

  @doc "Read the bounded operator review, without restricted History IDs or commands."
  def review(host_id, account, task_id) do
    with_task(host_id, account, task_id, fn _access, task ->
      evidence = evidence(task.id)

      candidates =
        repo().all(from(c in Candidate, where: c.task_id == ^task.id, order_by: c.id), log: false)

      {:ok,
       task_view(task)
       |> Map.put("evidence", Enum.map(evidence, &evidence_view/1))
       |> Map.put("candidates", Enum.map(candidates, &candidate_view/1))}
    end)
  end

  @doc "Publish exactly a reviewed candidate, or reuse an identical record, after human confirmation."
  def confirm(host_id, account, candidate_id, approval) do
    with :ok <- enabled(),
         {:ok, digest, withdraw} <- Policy.confirmation(approval),
         {:ok, task_id} <- candidate_task_id(candidate_id) do
      result =
        with_task(host_id, account, task_id, fn access, task ->
          with :ok <- live(task),
               :ok <- model_live(task),
               {:ok, _evidence, refs} <- verify_task(access, task),
               %Candidate{} = candidate <- candidate(task.id, candidate_id),
               true <- candidate.digest == digest,
               :ok <- verify_public(access, refs, Policy.candidate_texts(candidate.payload)) do
            confirm_locked(candidate, task, withdraw)
          else
            {:error, _} = error -> error
            _ -> {:error, :invalid_candidate}
          end
        end)

      maybe_enqueue_embedding(result)
    end
  end

  @doc "Reject a reviewed candidate. This operation never changes Memory."
  def reject(host_id, account, candidate_id, digest) do
    with {:ok, task_id} <- candidate_task_id(candidate_id) do
      with_task(host_id, account, task_id, fn _access, task ->
        case candidate(task.id, candidate_id) do
          %Candidate{digest: ^digest, status: status} = row
          when status in ["pending_confirmation", "conflict", "rejected"] ->
            {:ok,
             row
             |> update!(%{status: "rejected", reason: "operator_rejected"})
             |> candidate_view()}

          _ ->
            {:error, :invalid_candidate}
        end
      end)
    end
  end

  @doc "Withdraw this task's authorization, pending candidates and dependent support."
  def revoke(host_id, account, task_id) do
    with_task(host_id, account, task_id, fn _access, task ->
      with :ok <- Lifecycle.revoke_task(task),
           do: {:ok, task_view(repo().get!(DistillationTask, task.id, log: false))}
    end)
  end

  @doc false
  defdelegate invalidate(group_id, host_id, event_ids), to: Lifecycle

  @doc false
  def run(task_id, authorization_version) do
    case task_locator(task_id) do
      nil -> :ok
      locator -> run_located(locator, authorization_version)
    end
  end

  defp run_located(locator, version) do
    result =
      with_task(locator.origin_host_id, locator.origin_account, locator.id, fn access, task ->
        claim(access, task, version)
      end)

    case result do
      {:ok, :skip} ->
        :ok

      {:ok, %{task: task, request: request}} ->
        finish(task, invoke_model(request))

      {:error, :busy} ->
        {:error, :busy}

      {:error, _} ->
        stop_unavailable(locator.id, version, nil)
        :ok
    end
  end

  defp persist_selection(access, selection) do
    lookup = %{
      group_id: access.group_id,
      origin_host_id: access.host_id,
      origin_account: access.account,
      generation: access.generation,
      request_key: selection.request_key
    }

    case repo().get_by(DistillationTask, lookup, log: false) do
      %DistillationTask{digest: digest} = old when digest == selection.digest ->
        if old.status in @terminal, do: {:error, :task_unavailable}, else: {:ok, task_view(old)}

      %DistillationTask{} ->
        {:error, :request_conflict}

      nil ->
        attrs = selection |> Map.drop([:summaries]) |> Map.merge(lookup)
        task = repo().insert!(struct!(DistillationTask, attrs), log: false)

        selection.summaries
        |> Enum.with_index()
        |> Enum.each(fn {item, ordinal} ->
          evidence_attrs =
            item |> Map.drop([:sources]) |> Map.merge(%{task_id: task.id, ordinal: ordinal})

          event = repo().insert!(struct!(Evidence, evidence_attrs), log: false)

          Enum.each(item.sources, fn ref ->
            attrs = Map.merge(ref, %{task_id: task.id, evidence_id: event.id})
            repo().insert!(struct!(Source, attrs), log: false)
          end)
        end)

        {:ok, task_view(task)}
    end
  end

  defp authorize_model_locked(task, grant) do
    cond do
      # The exact retry of the latest approval acknowledges the existing grant.
      # Older requests cannot issue another budget after an intervening renewal.
      task.model_authorization_digest == grant.digest ->
        {:ok, task_view(task)}

      grant.expected_version != task.model_authorization_version ->
        {:error, :stale_authorization_version}

      not reauthorizable?(task) ->
        {:error, :already_processed}

      true ->
        task =
          update!(task, %{
            status: "authorized",
            model: grant.model,
            model_expires_at: grant.expires_at,
            model_authorization_digest: grant.digest,
            model_authorization_version: task.model_authorization_version + 1,
            max_calls: grant.max_calls,
            calls_used: 0,
            run_token: nil,
            lease_expires_at: nil,
            last_error: nil
          })

        case Worker.enqueue(task) do
          {:ok, _} -> {:ok, task_view(task)}
          {:error, _} -> {:error, :enqueue_failed}
        end
    end
  end

  defp reauthorizable?(%{status: status}) when status in ["awaiting_model", "deferred"],
    do: true

  defp reauthorizable?(%{status: "running", lease_expires_at: %DateTime{} = expires_at}),
    do: DateTime.compare(expires_at, DateTime.utc_now()) != :gt

  defp reauthorizable?(_), do: false

  defp claim(access, task, version) do
    now = DateTime.utc_now()

    cond do
      task.model_authorization_version != version or
          task.status in (@terminal ++ ["awaiting_model", "ready"]) ->
        {:ok, :skip}

      not Config.enabled?() ->
        defer(task, "disabled")

      live(task) != :ok or model_live(task) != :ok ->
        defer(task, "authorization_expired")

      (task.status == "running" and task.lease_expires_at) &&
          DateTime.compare(task.lease_expires_at, now) == :gt ->
        {:error, :busy}

      task.calls_used >= task.max_calls ->
        defer(task, "budget_exhausted")

      true ->
        with {:ok, evidence, _refs} <- verify_task(access, task) do
          task =
            update!(task, %{
              status: "running",
              calls_used: task.calls_used + 1,
              run_token: Ecto.UUID.generate(),
              lease_expires_at: DateTime.add(now, Config.timeout_ms() + 5_000, :millisecond),
              last_error: nil
            })

          request = %{
            model: task.model,
            max_candidates: Config.max_candidates(),
            scope: %{"subjects" => task.subjects, "property" => task.property},
            evidence: Enum.map(evidence, &evidence_view/1)
          }

          {:ok, %{task: task, request: request}}
        end
    end
  end

  defp invoke_model(request) do
    adapter = Config.adapter()

    task =
      Elixir.Task.Supervisor.async_nolink(Backplane.Memory.Distill.TaskSupervisor, fn ->
        try do
          case adapter.propose(request) do
            {:ok, %{} = response} ->
              if :erlang.external_size(response) <= Config.max_response_bytes(),
                do: {:ok, response},
                else: {:error, :invalid_model_response}

            {:error, reason} when reason in @safe_errors ->
              {:error, reason}

            _ ->
              {:error, :model_unavailable}
          end
        rescue
          _ -> {:error, :model_unavailable}
        catch
          _, _ -> {:error, :model_unavailable}
        end
      end)

    case Elixir.Task.yield(task, Config.timeout_ms()) || Elixir.Task.shutdown(task, :brutal_kill) do
      {:ok, response} -> response
      _ -> {:error, :model_unavailable}
    end
  catch
    :exit, _ -> {:error, :model_unavailable}
  end

  defp finish(claimed, response) do
    result =
      with_task(claimed.origin_host_id, claimed.origin_account, claimed.id, fn access, task ->
        with true <- task.run_token == claimed.run_token and task.status == "running",
             :ok <- enabled(),
             :ok <- live(task),
             :ok <- model_live(task),
             {:ok, evidence, refs} <- verify_task(access, task) do
          finish_response(access, task, evidence, refs, response)
        else
          {:error, _} = error -> error
          _ -> {:ok, :skip}
        end
      end)

    case result do
      {:ok, :retry} ->
        {:error, :model_unavailable}

      {:ok, _} ->
        :ok

      {:error, :busy} ->
        {:error, :busy}

      {:error, _} ->
        stop_unavailable(claimed.id, claimed.model_authorization_version, claimed.run_token)
        :ok
    end
  end

  defp finish_response(access, task, evidence, refs, {:ok, response}) do
    with {:ok, proposals} <- Policy.candidates(response, task, evidence),
         :ok <-
           verify_public(
             access,
             refs,
             Enum.flat_map(proposals, &Policy.candidate_texts(&1.payload))
           ) do
      Enum.each(proposals, fn proposal ->
        attrs = Map.put(proposal, :task_id, task.id)
        repo().insert!(struct!(Candidate, attrs), log: false)
      end)

      update!(task, %{
        status: if(proposals == [], do: "empty", else: "ready"),
        run_token: nil,
        lease_expires_at: nil,
        last_error: nil
      })

      {:ok, :finished}
    else
      {:error, reason} -> finish_response(access, task, evidence, refs, {:error, reason})
    end
  end

  defp finish_response(_access, task, _evidence, _refs, {:error, reason}) do
    reason = if reason in @safe_errors, do: reason, else: :invalid_model_response
    defer(task, Atom.to_string(reason))

    if reason == :model_unavailable and task.calls_used < task.max_calls,
      do: {:ok, :retry},
      else: {:ok, :finished}
  end

  defp confirm_locked(%Candidate{status: status} = candidate, _task, withdraw)
       when status in ["published", "duplicate"] do
    if candidate.withdraw_if_unsupported == withdraw,
      do: {:ok, candidate_view(candidate)},
      else: {:error, :confirmation_conflict}
  end

  defp confirm_locked(%Candidate{status: "pending_confirmation"} = candidate, task, withdraw) do
    with true <- task.status == "ready",
         {:ok, result} <- Publisher.publish(candidate, task, withdraw) do
      # Only this transition owns the post-commit embedding notification.
      # A replay returns the same public view without scheduling another scan.
      case result.status do
        "published" -> {:new_record, candidate_view(result)}
        _ -> {:ok, candidate_view(result)}
      end
    else
      false -> {:error, :task_unavailable}
      {:error, _} = error -> error
    end
  end

  defp confirm_locked(_, _, _), do: {:error, :invalid_candidate}

  defp with_task(host_id, account, task_id, fun) do
    with {:ok, id} <- Ecto.UUID.cast(task_id) do
      ShellHistory.with_access(host_id, account, :distill, fn access ->
        case repo().get(DistillationTask, id, log: false) do
          %DistillationTask{} = task ->
            if bound?(task, access), do: fun.(access, task), else: {:error, :forbidden}

          _ ->
            {:error, :forbidden}
        end
      end)
    else
      _ -> {:error, :forbidden}
    end
  end

  defp verify_task(access, task) do
    evidence = evidence(task.id)
    refs = sources(task.id)

    with true <- evidence != [] and Enum.all?(evidence, &is_nil(&1.revoked_at)),
         :ok <- verify_public(access, refs, Policy.task_texts(task, evidence)) do
      {:ok, evidence, refs}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_evidence}
    end
  end

  defp verify_public(access, refs, texts) do
    with :ok <- Policy.public_texts(texts),
         :ok <- Policy.reject_identifier_echo(texts, Enum.map(refs, & &1.event_id)),
         :ok <- ShellHistory.verify_evidence(access, refs),
         :ok <- ShellHistory.verify_public_text(access, refs, texts),
         do: :ok
  end

  defp bound?(task, access) do
    task.group_id == access.group_id and task.origin_host_id == access.host_id and
      task.origin_account == access.account and task.generation == access.generation
  end

  defp live(task) do
    if task.status not in @terminal and
         DateTime.compare(task.expires_at, DateTime.utc_now()) == :gt,
       do: :ok,
       else: {:error, :task_unavailable}
  end

  defp model_live(task) do
    if task.model_authorization_version > 0 and task.model == Config.model() and
         match?(%DateTime{}, task.model_expires_at) and
         DateTime.compare(task.model_expires_at, DateTime.utc_now()) == :gt,
       do: :ok,
       else: {:error, :model_authorization_required}
  end

  defp enabled, do: if(Config.enabled?(), do: :ok, else: {:error, :disabled})

  defp defer(task, reason) do
    update!(task, %{status: "deferred", last_error: reason, run_token: nil, lease_expires_at: nil})

    {:ok, :skip}
  end

  defp stop_unavailable(id, version, run_token) do
    query =
      from(t in DistillationTask,
        where:
          t.id == ^id and t.model_authorization_version == ^version and
            t.status in ["authorized", "running", "deferred"]
      )

    query = if run_token, do: where(query, [t], t.run_token == ^run_token), else: query

    repo().update_all(
      query,
      [
        set: [
          status: "deferred",
          last_error: "authorization_unavailable",
          run_token: nil,
          lease_expires_at: nil,
          updated_at: DateTime.utc_now()
        ]
      ],
      log: false
    )

    :ok
  end

  defp task_locator(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> repo().get(DistillationTask, uuid, log: false)
      _ -> nil
    end
  end

  defp candidate_task_id(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Candidate{task_id: task_id} <- repo().get(Candidate, uuid, log: false) do
      {:ok, task_id}
    else
      _ -> {:error, :forbidden}
    end
  end

  defp candidate(task_id, id),
    do: repo().get_by(Candidate, %{task_id: task_id, id: id}, log: false)

  defp evidence(task_id),
    do:
      repo().all(from(e in Evidence, where: e.task_id == ^task_id, order_by: e.ordinal),
        log: false
      )

  defp sources(task_id) do
    repo().all(
      from(s in Source,
        where: s.task_id == ^task_id,
        select: %{host_id: s.host_id, event_id: s.event_id, revision: s.revision}
      ),
      log: false
    )
    |> Enum.uniq()
  end

  defp update!(row, attrs), do: repo().update!(Ecto.Changeset.change(row, attrs), log: false)

  defp task_view(task) do
    %{
      "id" => task.id,
      "digest" => task.digest,
      "status" => task.status,
      "expires_at" => DateTime.to_iso8601(task.expires_at),
      "model" => task.model,
      "model_authorization_version" => task.model_authorization_version,
      "max_calls" => task.max_calls,
      "calls_used" => task.calls_used,
      "last_error" => task.last_error
    }
  end

  defp evidence_view(evidence) do
    %{
      "id" => evidence.id,
      "version" => evidence.version,
      "summary" => evidence.summary,
      "basis" => evidence.basis,
      "validation" => evidence.validation
    }
  end

  defp candidate_view(row) do
    %{
      "id" => row.id,
      "digest" => row.digest,
      "status" => row.status,
      "payload" => row.payload,
      "reason" => row.reason,
      "memory_record_id" => row.memory_record_id,
      "withdraw_if_unsupported" => if(row.confirmed_at, do: row.withdraw_if_unsupported),
      "withdrawal_status" => row.withdrawal_status
    }
  end

  defp maybe_enqueue_embedding({:new_record, result}) do
    try do
      if Backplane.Memory.Embedding.Client.configured?() do
        %{} |> Backplane.Memory.Workers.EmbedRecordsWorker.new() |> Styx.insert()
      end
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end

    {:ok, result}
  end

  defp maybe_enqueue_embedding(result), do: result
  defp repo, do: Application.fetch_env!(:backplane_memory, :repo)
end
