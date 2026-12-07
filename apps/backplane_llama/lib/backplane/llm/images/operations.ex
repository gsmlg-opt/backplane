defmodule Backplane.LLM.Images.Operations do
  @moduledoc false
  import Ecto.Query, except: [update: 2]
  alias Backplane.Repo
  alias Backplane.LLM.Images.{Asset, Assets, Backend, Operation, Policy, Request, Store}
  alias Backplane.Settings.Encryption

  @active ~w(submitting running cancel_requested)
  @private [log: false, telemetry_event: nil]

  def submit(action, args, auth, owner) do
    with {:ok, args} <- Request.normalize(action, args) do
      fingerprint = Request.fingerprint(action, args)

      Repo.transact(fn ->
        admission_lock()

        case Repo.get_by(
               Operation,
               [owner: owner, idempotency_key: args["idempotency_key"]],
               @private
             ) do
          %Operation{fingerprint: ^fingerprint} = op ->
            with :ok <- Policy.model(auth, op.route), do: {:ok, op}

          nil ->
            insert(action, args, auth, owner, fingerprint)

          _ ->
            {:error, :idempotency_conflict}
        end
      end)
    end
  end

  defp insert(action, args, auth, owner, fingerprint) do
    ids = Request.ids(args)

    with true <- Policy.accepting?(),
         :ok <- capacity(),
         {:ok, route} <- Backend.resolve(action, args),
         :ok <- Policy.model(auth, route),
         :ok <- Assets.validate_inputs(ids, owner, auth) do
      payload = args |> Formata.JSON.encode!() |> Encryption.encrypt()

      Repo.insert(
        %Operation{
          owner: owner,
          idempotency_key: args["idempotency_key"],
          fingerprint: fingerprint,
          authorization: Policy.snapshot(auth),
          payload: payload,
          route: route,
          action: to_string(action),
          relations: Request.relations(args),
          input_ids: ids,
          output_id: Ecto.UUID.generate(),
          expires_at:
            DateTime.add(DateTime.utc_now(), Policy.retention_days("operation_days"), :day)
        },
        @private
      )
    else
      false -> {:error, :image_service_unconfigured}
      error -> error
    end
  end

  defp capacity do
    count = Repo.aggregate(from(o in Operation, where: o.status == "queued"), :count)
    if count < Policy.limit("queue_limit", 1000), do: :ok, else: {:error, :queue_full}
  end

  def lookup(args, owner) do
    case Map.drop(args, ["include_preview"]) do
      %{"operation_id" => id} = q when map_size(q) == 1 ->
        if Request.uuid?(id), do: find(owner, id: id), else: {:error, :invalid_arguments}

      %{"idempotency_key" => key} = q when map_size(q) == 1 ->
        if Request.text?(key, 256),
          do: find(owner, idempotency_key: key),
          else: {:error, :invalid_arguments}

      _ ->
        {:error, :invalid_arguments}
    end
  end

  defp find(owner, filters) do
    case Repo.get_by(Operation, [owner: owner] ++ filters, @private) do
      nil -> {:error, :operation_not_found}
      op -> {:ok, op}
    end
  end

  def cancel(%{"operation_id" => id} = args, auth, owner) when map_size(args) == 1 do
    if Request.uuid?(id) do
      Repo.transact(fn ->
        case Repo.one(
               from(o in Operation, where: o.id == ^id and o.owner == ^owner, lock: "FOR UPDATE"),
               @private
             ) do
          nil -> {:error, :operation_not_found}
          op -> with :ok <- Policy.model(auth, op.route), do: cancel_locked(op)
        end
      end)
    else
      {:error, :invalid_arguments}
    end
  end

  def cancel(_, _, _), do: {:error, :invalid_arguments}

  defp cancel_locked(%{status: s, submission_state: "not_attempted"} = op)
       when s in ["queued", "submitting"],
       do:
         update(op,
           status: "cancelled",
           cancel_requested_at: DateTime.utc_now(),
           payload: nil,
           lease_until: nil
         )

  defp cancel_locked(%{status: s} = op) when s in ["submitting", "running"],
    do: update(op, status: "cancel_requested", cancel_requested_at: DateTime.utc_now())

  defp cancel_locked(op), do: {:ok, op}

  def claim do
    Repo.transact(fn ->
      admission_lock()
      active = from o in Operation, where: o.status in @active

      if Policy.limit("owner_concurrency", 32) > 0 and
           Repo.aggregate(active, :count) < Policy.limit("concurrency", 32) do
        per_owner = Policy.limit("owner_concurrency", 32)

        saturated =
          from o in active, group_by: o.owner, having: count(o.id) >= ^per_owner, select: o.owner

        op =
          Repo.one(
            from(o in Operation,
              where: o.status == "queued" and o.owner not in subquery(saturated),
              order_by: [asc: o.inserted_at, asc: o.id],
              limit: 1,
              lock: "FOR UPDATE SKIP LOCKED"
            ),
            @private
          )

        claim_locked(op)
      else
        {:ok, nil}
      end
    end)
  end

  defp claim_locked(nil), do: {:ok, nil}

  defp claim_locked(op) do
    # Includes preflight, provider I/O and bounded local artifact processing.
    lease =
      DateTime.add(DateTime.utc_now(), op.route["request_timeout_ms"] + 120_000, :millisecond)

    update(op, status: "submitting", lease_until: lease)
  end

  def mark_sending(op, auth) do
    locked(op.id, fn current ->
      with true <- current.status == "submitting" and Policy.accepting?(),
           {:ok, _} <- Policy.authorize(auth, op.action),
           :ok <- Policy.model(auth, current.route),
           :ok <- Assets.validate_inputs(current.input_ids, current.owner, auth) do
        update(current, status: "running", submission_state: "may_have_been_sent")
      else
        false -> {:error, :forbidden}
        {:error, _} = error -> error
      end
    end)
  end

  def finalize(id, descriptor) do
    locked(id, fn op ->
      if op.status in @active or op.status == "unknown_outcome" do
        Assets.insert_output(op, descriptor)
        metadata = descriptor["metadata"] || %{}

        result =
          update(op,
            status: "succeeded",
            submission_state: "response_received",
            payload: nil,
            lease_until: nil,
            error_code: nil,
            usage: metadata["usage"],
            request_id: metadata["request_id"]
          )

        case {op.status, result} do
          {"unknown_outcome", {:ok, _}} -> {:ok, :recovered}
          _ -> result
        end
      else
        {:ok, :unchanged}
      end
    end)
  end

  def fail(id, code, evidence, request_id \\ nil, usage \\ nil) do
    locked(id, fn op ->
      cond do
        op.status not in @active ->
          {:ok, :unchanged}

        op.submission_state != "not_attempted" and evidence == :not_attempted ->
          {:ok, :unchanged}

        op.status == "cancel_requested" and evidence == :not_attempted ->
          update(op, status: "cancelled", payload: nil, lease_until: nil)

        true ->
          unknown =
            evidence != :not_attempted and
              code in [
                :execution_timeout,
                :unknown_outcome,
                :upstream_error,
                :storage_failure,
                :invalid_image,
                :payload_too_large
              ]

          update(op,
            status: if(unknown, do: "unknown_outcome", else: "failed"),
            payload: nil,
            submission_state: to_string(evidence),
            error_code: to_string(code),
            request_id: request_id,
            usage: usage || op.usage,
            lease_until:
              if(code == :storage_failure and unknown,
                do: DateTime.add(DateTime.utc_now(), 60, :second)
              )
          )
      end
    end)
  end

  def stale(now) do
    Repo.all(
      from(o in Operation,
        where: (o.status in @active or o.status == "unknown_outcome") and o.lease_until <= ^now,
        order_by: o.lease_until,
        limit: 32,
        select: o.id
      )
    )
  end

  def defer_local_recovery(id) do
    Repo.update_all(
      from(o in Operation,
        where: o.id == ^id and o.status == "unknown_outcome" and not is_nil(o.lease_until)
      ),
      set: [lease_until: DateTime.add(DateTime.utc_now(), 300, :second)]
    )
  end

  def clear_expired(now) do
    Repo.transact(fn ->
      expired =
        from o in Operation,
          where: o.expires_at <= ^now and o.status not in ^(["queued"] ++ @active),
          order_by: o.expires_at,
          limit: 64,
          lock: "FOR UPDATE SKIP LOCKED"

      for op <- Repo.all(expired, @private) do
        # A failed decode or database finalization can leave a captured file with no asset row.
        if Repo.exists?(from a in Asset, where: a.id == ^op.output_id) or
             Store.delete(op.output_id) == :ok do
          Repo.delete!(op, @private)
        end
      end

      {:ok, :ok}
    end)
  end

  def get(id), do: Repo.get(Operation, id, @private)
  defp update(op, attrs), do: op |> Ecto.Changeset.change(attrs) |> Repo.update(@private)

  defp locked(id, fun),
    do:
      Repo.transact(fn ->
        fun.(Repo.one!(from(o in Operation, where: o.id == ^id, lock: "FOR UPDATE"), @private))
      end)

  defp admission_lock, do: Repo.query!("SELECT pg_advisory_xact_lock(927531, 1)")
end
