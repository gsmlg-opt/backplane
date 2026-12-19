defmodule Backplane.Memory.ShellHistory.Distillation.Policy do
  @moduledoc false

  alias Backplane.Memory.Records
  alias Backplane.Memory.ShellHistory.Distillation.Config

  @bases ~w(user_confirmation verified_result repeated_verification configuration)
  @summary_keys ~w(public summary version basis validation sources)
  @task_keys ~w(request_key expires_at subjects property summaries)
  @candidate_keys ~w(kind title content evidence_ids)
  @unsafe ~r/`|\$\(|\$\{|&&|\|\||-----BEGIN[ A-Z]*PRIVATE KEY|(?:api[_-]?key|password|passwd|authorization|access[_-]?token|secret)\s*[:=]|\b(?:sk-[A-Za-z0-9]{12,}|gh[pousr]_[A-Za-z0-9]{12,})|(?:^|\n)\s*(?:[$#%>]\s|(?:command|quote|stdout|stderr)\s*:)|\/(?:Users|home|root)\//iu

  def task(attrs, now) when is_map(attrs) do
    with true <- keys?(attrs, @task_keys),
         true <- text?(attrs["request_key"], 1, 128),
         {:ok, expires_at} <- time(attrs["expires_at"]),
         true <- future?(expires_at, now, Config.max_age_seconds()),
         {:ok, subjects, subject_keys} <- subjects(attrs["subjects"]),
         true <- property?(attrs["property"]),
         items when is_list(items) <- attrs["summaries"],
         true <- length(items) in 1..Config.max_summaries(),
         {:ok, summaries} <- collect(items, &summary/1),
         :ok <- public_texts(subject_texts(subjects) ++ [attrs["property"]]) do
      task = %{
        request_key: attrs["request_key"],
        expires_at: expires_at,
        subjects: subjects,
        subject_keys: subject_keys,
        property: attrs["property"],
        summaries: summaries
      }

      {:ok, Map.put(task, :digest, digest(Map.delete(task, :request_key)))}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_request}
    end
  end

  def task(_, _), do: {:error, :invalid_request}

  def model_authorization(attrs, task, now) when is_map(attrs) do
    with true <- keys?(attrs, ~w(task_digest expected_version model expires_at max_calls)),
         true <- attrs["task_digest"] == task.digest,
         expected when is_integer(expected) and expected >= 0 <-
           Map.get(attrs, "expected_version", 0),
         model when is_binary(model) <- attrs["model"],
         true <- model == Config.model(),
         {:ok, expires_at} <- time(attrs["expires_at"]),
         true <- future?(expires_at, now, Config.max_age_seconds()),
         true <- DateTime.compare(expires_at, task.expires_at) != :gt,
         calls when is_integer(calls) <- attrs["max_calls"],
         true <- calls in 1..Config.max_calls() do
      grant = %{
        task_digest: task.digest,
        expected_version: expected,
        model: model,
        expires_at: expires_at,
        max_calls: calls
      }

      {:ok, Map.put(grant, :digest, digest(grant))}
    else
      _ -> {:error, :invalid_model_authorization}
    end
  end

  def model_authorization(_, _, _), do: {:error, :invalid_model_authorization}

  def confirmation(
        %{
          "digest" => digest,
          "publish_publicly" => true,
          "withdraw_if_unsupported" => withdraw
        } = attrs
      )
      when is_binary(digest) and is_boolean(withdraw) do
    if keys?(attrs, ~w(digest publish_publicly withdraw_if_unsupported)),
      do: {:ok, digest, withdraw},
      else: {:error, :confirmation_required}
  end

  def confirmation(_), do: {:error, :confirmation_required}

  def candidates(%{"candidates" => rows} = response, task, evidence) when is_list(rows) do
    with true <- keys?(response, ["candidates"]),
         true <- length(rows) <= Config.max_candidates(),
         {:ok, candidates} <- collect(rows, &candidate(&1, task, evidence)) do
      candidates =
        candidates
        |> Enum.group_by(& &1.fingerprint)
        |> Enum.sort_by(&elem(&1, 0))
        |> Enum.map(fn {_fingerprint, [first | _] = same} ->
          ids = same |> Enum.flat_map(& &1.evidence_ids) |> Enum.uniq() |> Enum.sort()
          digest = digest({task.digest, first.payload, ids})
          %{first | evidence_ids: ids, digest: digest}
        end)

      {:ok, candidates}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_candidate}
    end
  end

  def candidates(_, _, _), do: {:error, :invalid_candidate}

  def public_texts(texts) when is_list(texts) do
    if Enum.all?(texts, &(is_binary(&1) and String.valid?(&1) and not Regex.match?(@unsafe, &1))),
      do: :ok,
      else: {:error, :unsafe_public_text}
  end

  def reject_identifier_echo(texts, identifiers) do
    if Enum.any?(texts, fn text -> Enum.any?(identifiers, &String.contains?(text, &1)) end),
      do: {:error, :unsafe_public_text},
      else: :ok
  end

  def task_texts(task, summaries) do
    subject_texts(task.subjects) ++
      [task.property] ++ Enum.flat_map(summaries, &[&1.summary, &1.validation])
  end

  def candidate_texts(payload) do
    subject_texts(payload["subjects"]) ++
      Enum.reject([payload["title"], payload["content"], payload["property"]], &is_nil/1)
  end

  def fingerprint(payload) do
    {_subjects, keys} = Records.normalize_subjects(payload["subjects"])
    digest({payload["kind"], keys, payload["property"], normalize(payload["content"])})
  end

  def record_fingerprint(record) do
    fingerprint(%{
      "kind" => record.kind,
      "subjects" => record.subjects,
      "property" => record.property,
      "content" => record.content
    })
  end

  def digest(term),
    do:
      :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic]))
      |> Base.encode16(case: :lower)

  # Ecto's :utc_datetime_usec requires six fractional digits. Normalize before
  # computing the digest so equivalent time representations share one grant.
  def time(%DateTime{} = value) do
    value |> DateTime.to_unix(:microsecond) |> DateTime.from_unix(:microsecond)
  end

  def time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, instant, _offset} -> time(instant)
      _ -> {:error, :invalid_expiry}
    end
  end

  def time(_), do: {:error, :invalid_expiry}

  defp summary(attrs) when is_map(attrs) do
    with true <- keys?(attrs, @summary_keys),
         true <- attrs["public"] == true,
         true <- text?(attrs["summary"], 20, Config.max_summary_bytes()),
         true <- text?(attrs["validation"], 12, Config.max_summary_bytes()),
         true <- attrs["basis"] in @bases,
         version when is_integer(version) and version > 0 <- attrs["version"],
         sources when is_list(sources) <- attrs["sources"],
         true <- length(sources) in 1..10,
         {:ok, refs} <- collect(sources, &source/1),
         :ok <- public_texts([attrs["summary"], attrs["validation"]]),
         :ok <-
           reject_identifier_echo(
             [attrs["summary"], attrs["validation"]],
             Enum.map(refs, & &1.event_id)
           ) do
      {:ok,
       %{
         summary: String.trim(attrs["summary"]),
         validation: String.trim(attrs["validation"]),
         basis: attrs["basis"],
         version: version,
         sources: refs |> Enum.uniq() |> Enum.sort_by(&{&1.host_id, &1.event_id, &1.revision})
       }}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_summary}
    end
  end

  defp summary(_), do: {:error, :invalid_summary}

  defp source(ref) when is_map(ref) do
    host_id = Map.get(ref, :host_id, ref["host_id"])
    event_id = Map.get(ref, :event_id, ref["event_id"])
    revision = Map.get(ref, :revision, ref["revision"])

    with true <- keys?(ref, [:host_id, :event_id, :revision, "host_id", "event_id", "revision"]),
         true <- text?(host_id, 1, 128),
         {:ok, event_id} <- Ecto.UUID.cast(event_id),
         true <- is_integer(revision) and revision > 0 do
      {:ok, %{host_id: host_id, event_id: event_id, revision: revision}}
    else
      _ -> {:error, :invalid_evidence}
    end
  end

  defp source(_), do: {:error, :invalid_evidence}

  defp candidate(row, task, evidence) when is_map(row) do
    known = Map.new(evidence, &{&1.id, &1})

    with true <- keys?(row, @candidate_keys),
         true <- row["kind"] in ["procedure", "fact"],
         true <- text?(row["content"], 30, Config.max_candidate_bytes()),
         true <- is_nil(row["title"]) or text?(row["title"], 1, 160),
         [_ | _] = ids <- row["evidence_ids"],
         true <- length(ids) <= length(evidence),
         true <- Enum.all?(ids, &(is_binary(&1) and Map.has_key?(known, &1))),
         :ok <- durable_basis(row["kind"], Enum.map(ids, &known[&1])) do
      payload = %{
        "kind" => row["kind"],
        "title" => row["title"],
        "content" => String.trim(row["content"]),
        "subjects" => task.subjects,
        "property" => task.property
      }

      with :ok <- public_texts(candidate_texts(payload)),
           :ok <- reject_identifier_echo(candidate_texts(payload), Map.keys(known)) do
        {:ok,
         %{
           payload: payload,
           evidence_ids: ids |> Enum.uniq() |> Enum.sort(),
           fingerprint: fingerprint(payload),
           digest: nil
         }}
      end
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_candidate}
    end
  end

  defp candidate(_, _, _), do: {:error, :invalid_candidate}

  defp durable_basis("fact", evidence) do
    if Enum.any?(evidence, &(&1.basis in ["configuration", "user_confirmation"])),
      do: :ok,
      else: {:error, :insufficient_evidence}
  end

  defp durable_basis("procedure", _evidence), do: :ok

  defp subjects(rows) when is_list(rows) and length(rows) in 1..8 do
    if Enum.all?(rows, fn row ->
         is_map(row) and keys?(row, ["type", "key"]) and
           row["type"] in ["repo", "project", "service"] and text?(row["key"], 1, 160)
       end) do
      {subjects, keys} = Records.normalize_subjects(rows)
      {:ok, subjects, keys}
    else
      {:error, :invalid_scope}
    end
  end

  defp subjects(_), do: {:error, :invalid_scope}
  defp subject_texts(subjects), do: Enum.map(subjects, & &1["key"])
  defp property?(p), do: is_binary(p) and Regex.match?(~r/\A[a-z][a-z0-9_.-]{0,63}\z/, p)
  defp keys?(map, allowed), do: Enum.all?(Map.keys(map), &(&1 in allowed))

  defp text?(value, minimum, maximum),
    do:
      is_binary(value) and String.valid?(value) and
        byte_size(String.trim(value)) in minimum..maximum

  defp normalize(text),
    do: text |> String.normalize(:nfc) |> String.trim() |> String.replace(~r/\s+/u, " ")

  defp future?(at, now, maximum),
    do:
      DateTime.compare(at, now) == :gt and
        DateTime.compare(at, DateTime.add(now, maximum, :second)) != :gt

  defp collect(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end
  end
end
