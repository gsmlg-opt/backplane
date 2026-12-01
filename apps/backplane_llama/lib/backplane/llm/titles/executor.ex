defmodule Backplane.LLM.Titles.Executor do
  @moduledoc false

  use GenServer

  alias Backplane.AiProtocol.{Codec, Request}
  alias Backplane.HTTPClient
  alias Backplane.Repo
  alias Backplane.Settings.Credential
  alias Backplane.LLM.{AccessEvent, CredentialPlug, RateLimiter}
  alias Backplane.LLM.Titles.{Config, Observation, Policy}

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def run(access, conn, config, request, metadata) do
    deadline = access.started_at_mono + config.timeout_ms

    GenServer.call(
      __MODULE__,
      {:run, access, conn, config, request, metadata, deadline, Process.get(:"$callers", [])},
      :infinity
    )
  end

  @impl true
  def init(_opts) do
    Process.flag(:trap_exit, true)
    {:ok, %{}}
  end

  @impl true
  def handle_call({:resolved, ref, target}, _from, state) do
    case Map.fetch(state, ref) do
      {:ok, job} ->
        access =
          AccessEvent.put_resolution(
            job.access,
            target.provider,
            target.raw_model,
            target.provider_api,
            provider_model_id: target[:provider_model_id],
            provider_model_surface_id: target[:provider_model_surface_id]
          )

        {:reply, :ok, Map.put(state, ref, %{job | access: access})}

      :error ->
        {:reply, {:error, cancelled()}, state}
    end
  end

  def handle_call({:dispatch, ref}, _from, state) do
    case Map.fetch(state, ref) do
      {:ok, job} ->
        with :ok <- within_deadline(job.deadline),
             :ok <- rate_limit(job.access.provider) do
          access = %{AccessEvent.mark_upstream_start(job.access) | attempt_count: 1}
          {:reply, :ok, Map.put(state, ref, %{job | access: access})}
        else
          error -> {:reply, error, state}
        end

      :error ->
        {:reply, {:error, cancelled()}, state}
    end
  end

  def handle_call(
        {:run, access, conn, config, request, metadata, deadline, callers},
        {caller, _} = from,
        state
      ) do
    case admit(state, config, deadline) do
      :ok ->
        ref = make_ref()
        controller = HTTP.AbortController.new()
        manager = self()

        task =
          Task.Supervisor.async_nolink(Backplane.LLM.Titles.TaskSupervisor, fn ->
            Process.put(:"$callers", [caller | callers])
            execute(manager, ref, config, request, controller, deadline)
          end)

        job = %{
          access: access,
          conn: conn,
          config: config,
          request: Map.drop(request, [:input]),
          metadata: metadata,
          from: from,
          caller_monitor: Process.monitor(caller),
          task: task,
          controller: controller,
          timer: Process.send_after(self(), {:deadline, ref}, remaining(deadline)),
          deadline: deadline
        }

        {:noreply, Map.put(state, ref, job)}

      {:error, error} ->
        result = {:error, error}
        Observation.finalize(access, conn, result, Observation.usage(nil, %{}, metadata))
        {:reply, result, state}
    end
  end

  @impl true
  def handle_info({task_ref, result}, state) when is_reference(task_ref) do
    case find_job(state, &(&1.task.ref == task_ref)) do
      {ref, job} ->
        Process.demonitor(task_ref, [:flush])
        {result, usage, bytes} = decode(result, job)
        {:noreply, finish(state, ref, job, check_deadline(result, job), usage, bytes)}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({:deadline, ref}, state) do
    case Map.fetch(state, ref) do
      {:ok, job} ->
        {usage, bytes} = cancel_observation(job)
        result = {:error, Policy.error(504, "deadline_exceeded", "Title generation timed out")}
        {:noreply, finish(state, ref, job, result, usage, bytes)}

      :error ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    case find_job(state, &(&1.caller_monitor == monitor or &1.task.ref == monitor)) do
      {ref, job} ->
        {usage, bytes} = cancel_observation(job)

        error =
          if monitor == job.caller_monitor,
            do: Policy.error(499, "cancelled", "Title generation was cancelled"),
            else: Policy.error(502, "upstream_failed", "Title generation failed")

        {:noreply, finish(state, ref, job, {:error, error}, usage, bytes)}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    Enum.each(state, fn {_ref, job} ->
      {usage, bytes} = cancel_observation(job)
      result = {:error, cancelled()}
      Observation.finalize(job.access, job.conn, result, usage, bytes)
      stop_controller(job.controller)
    end)
  end

  defp execute(manager, ref, config, request, controller, deadline) do
    with {:ok, target} <- target(config),
         :ok <- GenServer.call(manager, {:resolved, ref, target}),
         {:ok, headers} <- auth_headers(target),
         {:ok, body} <- encode(config, request, target),
         :ok <- GenServer.call(manager, {:dispatch, ref}) do
      http(target, config.protocol, headers, body, controller, deadline)
    end
  end

  defp target(config) do
    resolver = Application.get_env(:backplane_llama, :titles_target_resolver, &Config.target/1)

    case resolver.(config) do
      {:ok, target} ->
        {:ok, target}

      {:error, reason} ->
        {:error, Policy.error(503, to_string(reason), "The title model is unavailable")}
    end
  end

  defp within_deadline(deadline) do
    if remaining(deadline) > 0,
      do: :ok,
      else: {:error, Policy.error(504, "deadline_exceeded", "Title generation timed out")}
  end

  defp cancelled, do: Policy.error(499, "cancelled", "Title generation was cancelled")

  defp admit(state, config, deadline) do
    cond do
      remaining(deadline) == 0 ->
        {:error, Policy.error(504, "deadline_exceeded", "Title generation timed out")}

      map_size(state) >= config.max_concurrency ->
        {:error, Policy.error(429, "concurrency_limit", "The title service is busy", 1)}

      true ->
        :ok
    end
  end

  defp rate_limit(provider) do
    case RateLimiter.check(provider.id, provider.rpm_limit) do
      :ok ->
        :ok

      {:error, retry_after} ->
        {:error,
         Policy.error(429, "provider_rate_limit", "The title provider is busy", retry_after)}
    end
  end

  defp auth_headers(target) do
    credential = Repo.get_by(Credential, name: target.provider.credential)

    with %Credential{kind: kind} <- credential,
         true <- kind in ["llm", "service"],
         {:ok, headers} <-
           CredentialPlug.build_api_key_auth_headers(
             target.provider,
             credential,
             target.provider_api.api_surface,
             target.provider_api
           ) do
      {:ok, Enum.reject(headers, fn {_name, value} -> is_nil(value) end)}
    else
      _ ->
        {:error,
         Policy.error(503, "credential_unavailable", "The title credential is unavailable")}
    end
  end

  defp encode(config, request, target) do
    with {:ok, canonical} <-
           Request.new(%{
             model: target.raw_model,
             input: [
               %{
                 role: :system,
                 content: [%{type: :text, text: Policy.prompt(config.prompt, request)}]
               },
               %{role: :user, content: [%{type: :text, text: request.input}]}
             ],
             settings:
               Map.merge(
                 settings(config),
                 reasoning_settings(config.protocol, target[:model_metadata] || %{})
               )
           }),
         {:ok, body} <- Codec.encode_request(codec(config.protocol), canonical, stream: false) do
      {:ok, body}
    else
      {:error, _} ->
        {:error, Policy.error(503, "invalid_policy", "The title policy cannot be encoded")}
    end
  end

  defp settings(%{protocol: :openai_responses} = config),
    do: %{
      "max_output_tokens" => config.max_output_tokens,
      "store" => false,
      "background" => false
    }

  defp settings(%{protocol: :openai_chat_completions} = config),
    do: %{"max_completion_tokens" => config.max_output_tokens, "store" => false}

  defp settings(config), do: %{"max_tokens" => config.max_output_tokens}

  defp reasoning_settings(protocol, metadata)
       when protocol in [:openai_chat_completions, :openai_responses] do
    levels =
      if is_list(metadata["supported_reasoning_levels"]),
        do: metadata["supported_reasoning_levels"],
        else: []

    efforts =
      Enum.map(levels, fn
        %{"effort" => effort} -> effort
        effort when is_binary(effort) -> effort
        _ -> nil
      end)

    case Enum.find(~w(none minimal low), &(&1 in efforts)) do
      nil -> %{}
      effort when protocol == :openai_responses -> %{"reasoning" => %{"effort" => effort}}
      effort -> %{"reasoning_effort" => effort}
    end
  end

  defp reasoning_settings(:anthropic_messages, %{"supports_reasoning" => true}),
    do: %{"thinking" => %{"type" => "disabled"}}

  defp reasoning_settings(_, _), do: %{}

  defp http(target, protocol, headers, body, controller, deadline) do
    opts = Application.get_env(:backplane_llama, :titles_http_options, [])

    with {:ok, proxy} <- Backplane.OutboundProxies.resolve(target.provider) do
      opts = if proxy, do: Keyword.put(opts, :proxy, proxy), else: opts

      HTTPClient.request(
        Keyword.merge(opts,
          method: :post,
          url: url(target.provider_api, protocol),
          headers: headers,
          json: body,
          retry: false,
          http2_unprocessed_retry: false,
          redirect: false,
          decode_body: false,
          max_body_bytes: 64 * 1024,
          receive_timeout: remaining(deadline),
          signal: controller
        )
      )
    else
      {:error, reason} -> {:error, %HTTPClient.Error{reason: reason}}
    end
  end

  defp decode({:ok, response}, job) do
    bytes = if is_binary(response.body), do: byte_size(response.body)

    case Codec.decode_response(
           codec(job.config.protocol),
           response.status,
           response.headers,
           response.body
         ) do
      {:ok, decoded} ->
        usage = Observation.usage(decoded, response.headers, job.metadata)
        result = candidate(decoded, job)
        {check_deadline(result, job), usage, bytes}

      {:error, _} ->
        error =
          if response.status == 429,
            do: Policy.error(429, "provider_rate_limit", "The title provider is busy", 1),
            else:
              Policy.error(
                502,
                "upstream_failed",
                "The title provider returned an invalid response"
              )

        {{:error, error}, Observation.failed_usage(job.config.protocol, response, job.metadata),
         bytes}
    end
  end

  defp decode({:error, %{reason: reason}}, job) do
    error =
      case reason do
        :timeout ->
          Policy.error(504, "deadline_exceeded", "Title generation timed out")

        :aborted ->
          Policy.error(499, "cancelled", "Title generation was cancelled")

        :response_too_large ->
          Policy.error(502, "response_too_large", "The title provider response is too large")

        _ ->
          Policy.error(502, "upstream_failed", "The title provider request failed")
      end

    {{:error, error}, Observation.usage(nil, %{}, job.metadata), nil}
  end

  defp decode({:error, error}, job),
    do: {{:error, error}, Observation.usage(nil, %{}, job.metadata), nil}

  defp candidate(response, job) do
    if response.stop_reason in [:stop, :max_output_tokens] and
         response.output != [] and Enum.all?(response.output, &(&1.type == :text)) do
      text = Enum.map_join(response.output, "", & &1.text)

      with {:ok, title} <- Policy.normalize_title(text, job.request.max_length) do
        candidate = %{
          title: title,
          generation_id: job.request.generation_id,
          request_id: job.access.context.request_id,
          policy_version: job.config.policy_version
        }

        if byte_size(Formata.JSON.encode!(candidate)) <= 8 * 1024,
          do: {:ok, candidate},
          else:
            {:error, Policy.error(502, "invalid_title", "The title exceeds the response limit")}
      end
    else
      {:error, Policy.error(502, "invalid_title", "The provider returned a non-text title")}
    end
  end

  defp check_deadline(result, job) do
    if remaining(job.deadline) == 0,
      do: {:error, Policy.error(504, "deadline_exceeded", "Title generation timed out")},
      else: result
  end

  defp finish(state, ref, job, result, usage, bytes) do
    Process.cancel_timer(job.timer)
    Process.demonitor(job.caller_monitor, [:flush])
    stop_controller(job.controller)
    Observation.finalize(job.access, job.conn, result, usage, bytes)
    GenServer.reply(job.from, result)
    Map.delete(state, ref)
  end

  defp cancel(job) do
    HTTP.AbortController.abort(job.controller)
    Task.shutdown(job.task, :brutal_kill)
  end

  defp cancel_observation(job) do
    case cancel(job) do
      {:ok, response} ->
        {_result, usage, bytes} = decode(response, job)
        {usage, bytes}

      _ ->
        {Observation.usage(nil, %{}, job.metadata), nil}
    end
  end

  defp stop_controller(controller) do
    if Process.alive?(controller), do: Agent.stop(controller)
  end

  defp find_job(state, predicate), do: Enum.find(state, fn {_ref, job} -> predicate.(job) end)
  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)
  defp codec(:openai_chat_completions), do: :openai
  defp codec(:openai_responses), do: :openai_responses
  defp codec(:anthropic_messages), do: :anthropic

  defp url(api, protocol) do
    base = String.trim_trailing(api.base_url, "/")
    has_path? = URI.parse(base).path not in [nil, "", "/"]

    suffix =
      case protocol do
        :openai_chat_completions ->
          if has_path?, do: "/chat/completions", else: "/v1/chat/completions"

        :openai_responses ->
          if has_path?, do: "/responses", else: "/v1/responses"

        :anthropic_messages ->
          "/v1/messages"
      end

    base <> suffix
  end
end
