defmodule Backplane.LLM.Titles.Executor do
  @moduledoc false

  use GenServer

  alias Backplane.AiProtocol.{Codec, Request}
  alias Backplane.HTTPClient
  alias Backplane.Repo
  alias Backplane.Settings.Credential
  alias Backplane.LLM.{AccessEvent, CredentialPlug, RateLimiter}
  alias Backplane.LLM.Titles.{Config, Observation, Policy}

  @poll_interval 50

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def run(access, conn, config, request, metadata) do
    deadline = access.started_at_mono + config.timeout_ms
    ref = make_ref()
    callers = [self() | Process.get(:"$callers", [])]

    context = %{
      protocol: config.protocol,
      max_length: request.max_length,
      metadata: metadata,
      request_id: access.context.request_id
    }

    work = fn manager, controller ->
      try do
        Process.put(:"$callers", callers)

        manager
        |> execute(ref, config, request, controller, deadline)
        |> decode(context)
      catch
        _, _ -> {invalid_response(), Observation.usage(nil, %{}, metadata), nil}
      end
    end

    message =
      {:run, ref, access, Observation.safe_conn(conn), config.max_concurrency, metadata, deadline,
       work}

    pending = :gen_server.send_request(__MODULE__, message)
    await(conn, pending, ref, deadline)
  end

  # Only the request owner may poll the socket. Polls can consume pipelined
  # input, so even an idle probe's returned adapter must reach the next operation.
  defp await(%{adapter: {Gaoxy.PlugAdapter, _}} = conn, pending, ref, deadline) do
    case :gen_server.wait_response(pending, min(@poll_interval, remaining(deadline))) do
      :timeout -> poll(conn, pending, ref, deadline)
      response -> terminal(response, conn)
    end
  end

  defp await(conn, pending, ref, deadline), do: await_terminal(conn, pending, ref, deadline)

  defp poll(conn, pending, ref, deadline) do
    if remaining(deadline) == 0 do
      await_terminal(conn, pending, ref, deadline)
    else
      case Gaoxy.HTTP.poll_connection(conn, 0) do
        {:pending, next} ->
          await(next, pending, ref, deadline)

        {:more, next} ->
          poll(next, pending, ref, deadline)

        {:error, _reason, next} ->
          GenServer.cast(__MODULE__, {:cancel, ref})

          conn =
            case Gaoxy.HTTP.abort(next) do
              {:ok, aborted} -> aborted
              {:error, _} -> next
            end

          await_terminal(Plug.Conn.halt(conn), pending, ref, deadline)
      end
    end
  end

  defp await_terminal(conn, pending, ref, deadline) do
    case :gen_server.receive_response(pending, {:abs, deadline}) do
      :timeout ->
        # Abandon the reply alias and order expiry before any later caller DOWN.
        GenServer.cast(__MODULE__, {:deadline, ref})
        {{:error, timeout_error()}, conn}

      response ->
        terminal(response, conn)
    end
  end

  defp terminal({:reply, result}, conn), do: {result, conn}
  defp terminal({:error, _}, conn), do: {invalid_response(), conn}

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
        {:run, ref, access, conn, limit, metadata, deadline, work},
        {caller, _} = from,
        state
      ) do
    case admit(state, limit, deadline) do
      :ok ->
        controller = HTTP.AbortController.new()
        manager = self()

        task =
          Task.Supervisor.async_nolink(Backplane.LLM.Titles.TaskSupervisor, fn ->
            work.(manager, controller)
          end)

        job = %{
          access: access,
          conn: conn,
          metadata: metadata,
          from: from,
          caller_monitor: Process.monitor(caller),
          task: task,
          controller: controller,
          timer: Process.send_after(self(), {:deadline, ref}, deadline, abs: true),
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
  def handle_cast({:cancel, ref}, state), do: {:noreply, cancel_job(state, ref, cancelled())}

  def handle_cast({:deadline, ref}, state),
    do: {:noreply, cancel_job(state, ref, timeout_error())}

  @impl true
  def handle_info({task_ref, {result, usage, bytes}}, state) when is_reference(task_ref) do
    case find_job(state, &(&1.task.ref == task_ref)) do
      {ref, job} ->
        Process.demonitor(task_ref, [:flush])
        {:noreply, finish(state, ref, job, check_deadline(result, job), usage, bytes)}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({:deadline, ref}, state) do
    {:noreply, cancel_job(state, ref, timeout_error())}
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    case find_job(state, &(&1.caller_monitor == monitor or &1.task.ref == monitor)) do
      {ref, job} ->
        error =
          if monitor == job.caller_monitor,
            do: cancelled(),
            else: Policy.error(502, "upstream_failed", "Title generation failed")

        {:noreply, cancel_job(state, ref, error)}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    Enum.each(Map.keys(state), &cancel_job(state, &1, cancelled()))
  end

  @impl true
  def format_status(status) do
    Map.merge(status, %{state: :redacted, message: :redacted, reason: :redacted, log: []})
  end

  defp execute(manager, ref, config, request, controller, deadline) do
    with {:ok, target} <- target(config),
         :ok <- GenServer.call(manager, {:resolved, ref, target}, :infinity),
         {:ok, headers} <- auth_headers(target),
         {:ok, body} <- encode(config, request, target),
         :ok <- GenServer.call(manager, {:dispatch, ref}, :infinity) do
      http(target, config.protocol, headers, body, controller, deadline)
    end
  end

  defp target(config) do
    resolver = Application.get_env(:backplane_llama, :titles_target_resolver, &Config.target/1)

    case resolver.(config) do
      {:ok, target} ->
        {:ok, target}

      {:error, reason} when reason in [:unsupported_transport, :unsupported_credential] ->
        {:error, Policy.error(503, to_string(reason), "The title model is unavailable")}

      {:error, _} ->
        {:error, Policy.error(503, "target_unavailable", "The title model is unavailable")}
    end
  end

  defp within_deadline(deadline) do
    if remaining(deadline) > 0,
      do: :ok,
      else: {:error, timeout_error()}
  end

  defp cancelled, do: Policy.error(499, "cancelled", "Title generation was cancelled")
  defp timeout_error, do: Policy.error(504, "deadline_exceeded", "Title generation timed out")

  defp invalid_response,
    do:
      {:error,
       Policy.error(502, "upstream_failed", "The title provider returned an invalid response")}

  defp admit(state, limit, deadline) do
    cond do
      remaining(deadline) == 0 ->
        {:error, timeout_error()}

      map_size(state) >= limit ->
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

  defp decode({:ok, response}, context) do
    bytes = if is_binary(response.body), do: byte_size(response.body)

    try do
      case Codec.decode_response(
             codec(context.protocol),
             response.status,
             response.headers,
             response.body
           ) do
        {:ok, decoded} ->
          usage = Observation.usage(decoded, response.headers, context.metadata)
          {candidate(decoded, context), usage, bytes}

        {:error, _} ->
          result =
            if response.status == 429,
              do:
                {:error,
                 Policy.error(429, "provider_rate_limit", "The title provider is busy", 1)},
              else: invalid_response()

          {result, Observation.failed_usage(context.protocol, response, context.metadata), bytes}
      end
    catch
      _, _ ->
        {invalid_response(),
         Observation.failed_usage(context.protocol, response, context.metadata), bytes}
    end
  end

  defp decode({:error, %{reason: reason}}, context) do
    error =
      case reason do
        :timeout ->
          timeout_error()

        :aborted ->
          cancelled()

        :response_too_large ->
          Policy.error(502, "response_too_large", "The title provider response is too large")

        _ ->
          Policy.error(502, "upstream_failed", "The title provider request failed")
      end

    {{:error, error}, Observation.usage(nil, %{}, context.metadata), nil}
  end

  defp decode({:error, %{status: _, code: _, message: _} = error}, context),
    do: {{:error, error}, Observation.usage(nil, %{}, context.metadata), nil}

  defp candidate(response, context) do
    if response.stop_reason in [:stop, :max_output_tokens] and
         response.output != [] and Enum.all?(response.output, &(&1.type == :text)) do
      text = Enum.map_join(response.output, "", & &1.text)

      with {:ok, title} <- Policy.normalize_title(text, context.max_length) do
        candidate = %{
          title: title,
          request_id: context.request_id,
          generation_id: context.metadata.generation_id,
          policy_version: context.metadata.policy_version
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
      do: {:error, timeout_error()},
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

  defp cancel_job(state, ref, error) do
    case state do
      %{^ref => job} ->
        abort_controller(job.controller)

        {usage, bytes} =
          case Task.shutdown(job.task, :brutal_kill) do
            {:ok, {_result, usage, bytes}} -> {usage, bytes}
            _ -> {Observation.usage(nil, %{}, job.metadata), nil}
          end

        finish(state, ref, job, {:error, error}, usage, bytes)

      _ ->
        state
    end
  end

  defp abort_controller(controller) do
    HTTP.AbortController.abort(controller)
  catch
    :exit, {:noproc, _} -> :ok
  end

  defp stop_controller(controller) do
    Agent.stop(controller)
  catch
    :exit, {:noproc, _} -> :ok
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
