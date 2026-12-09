defmodule Backplane.AgentRuntime.Tools.LocalCommand do
  use GenServer
  require Logger

  @behaviour Backplane.AgentRuntime.Command

  alias Backplane.AgentRuntime.Error
  alias Backplane.AgentRuntime.Tools.LocalCommand.{Platform, Pty}

  @moduledoc """
  Linux and macOS local command backend with verified process-group cleanup.

  Commands start behind a fixed launcher handshake. The launcher blocks until
  its process identity has been verified, so a job is returned only after its
  process group is safe to address. This adapter does not provide an OS sandbox;
  commands that create a new session are outside its descendant-cleanup scope.

  Codex `exec_command` inherits the launching process's exported environment by
  default. Configure `:inherit_environment` as `:all`, a list of variable names,
  or `false` when starting this backend. Values are resolved at each launch and
  never added to retained command requests. Direct `Command.start/3` callers keep
  their explicit environment unless trusted start options enable inheritance.

  macOS requires the packaged native session helper, built explicitly with
  `mix backplane.command.build`; `:session_helper_path` can pin a trusted build.
  Linux construction accepts trusted absolute `:setsid_path`, `:sh_path`, and
  `:kill_path` executables. Defaults resolve PATH once during `start_link/1`;
  launch, cleanup and shutdown reuse those fixed paths. Each path must name an
  executable regular file. Hosts own immutable executable/script snapshots;
  pinning a path does not prevent its contents from changing. `:launcher_script`
  remains available for a trusted private launcher snapshot. Custom
  `:cleanup_reconciler` and `:shutdown_signaler` callbacks retain their contracts.

  Cleanup confirms absence through a fresh Linux `/proc` scan, including
  descendants whose leader has exited. A matching live leader avoids that scan
  only when proving presence. ENOENT and ESRCH mean that one proc entry vanished;
  the remaining group is still scanned. Other probe errors remain uncertain.
  macOS uses kernel process identity and process-group signal probes; only ESRCH
  proves absence, including after the leader exits. Helper exit is also required.
  The default 750 ms cleanup budget is unchanged; timeout errors include the last cleanup phase
  and elapsed timing for diagnosis.
  """

  @completion_retention_ms 5_000
  @default_startup_timeout_ms 1_000
  @default_cleanup_timeout_ms 750
  @default_shutdown_timeout_ms 750
  @max_cleanup_timeout_ms 4_000
  @max_shutdown_timeout_ms 2_000
  @handshake_prefix "BACKPLANE_LOCAL_COMMAND"
  @cleanup_poll_ms 10
  @term_grace_ms 150
  @kill_grace_ms 300
  @output_entry_overhead 8
  @default_receipt_capacity 256
  @default_session_capacity 256

  def start_link(opts \\ []) do
    with {:ok, config} <- runtime_options(opts) do
      {name, opts} = Keyword.pop(opts, :name, __MODULE__)

      case name do
        nil -> GenServer.start_link(__MODULE__, {opts, config})
        name -> GenServer.start_link(__MODULE__, {opts, config}, name: name)
      end
    end
  end

  @impl Backplane.AgentRuntime.Command
  def capabilities(command) do
    GenServer.call(server(command), :capabilities)
  catch
    :exit, _ -> %{}
  end

  @impl Backplane.AgentRuntime.Command
  def start(command, request, opts) do
    inherit? = Keyword.get(opts, :inherit_environment, false) == true

    GenServer.call(
      server(command),
      {:start, request, inherit?},
      call_timeout(request.deadline_limit)
    )
  end

  @impl Backplane.AgentRuntime.Command
  def read(command, _invocation, job, opts) do
    GenServer.call(server(command), {:read, job, Keyword.get(opts, :cursor, 0)})
  end

  @impl Backplane.AgentRuntime.Command
  def write(command, _invocation, job, chars) do
    GenServer.call(server(command), {:write, job, chars})
  end

  @impl Backplane.AgentRuntime.Command
  def close_stdin(command, invocation, job) do
    GenServer.call(server(command), {:close_stdin, invocation, job})
  end

  @impl Backplane.AgentRuntime.Command
  def cancel(command, invocation) do
    GenServer.call(server(command), {:cancel_owner, invocation.owner_run_id})
  end

  @impl Backplane.AgentRuntime.Command
  def cancel_confirmed(command, invocation, timeout) do
    case Map.get(invocation, :session_id) do
      session_id when is_integer(session_id) ->
        server = server(command)

        with :ok <- GenServer.call(server, {:cancel_session, invocation}) do
          await_session_cleanup(server, invocation, System.monotonic_time(:millisecond) + timeout)
        end

      _ ->
        {:error,
         Error.new(:unknown_outcome, "local command cleanup requires an invocation session")}
    end
  end

  @impl Backplane.AgentRuntime.Command
  def reserve(command, invocation),
    do: GenServer.call(server(command), {:reserve_session, invocation})

  @impl Backplane.AgentRuntime.Command
  def acknowledge_release(command, invocation),
    do: GenServer.call(server(command), {:acknowledge_release, invocation})

  @impl Backplane.AgentRuntime.Command
  def validate_refusal(command, invocation, error),
    do: GenServer.call(server(command), {:validate_refusal, invocation, error})

  @impl GenServer
  def init({opts, config}) do
    Process.flag(:trap_exit, true)

    with {:ok, cleanup_supervisor} <- Task.Supervisor.start_link() do
      {:ok,
       %{
         pty: config.pty,
         pipe_stdin: config.pipe_stdin,
         inherit_environment: config.inherit_environment,
         pty_enabled: config.pty_enabled,
         active: %{},
         completed: %{},
         pending: %{},
         workspaces: MapSet.new(),
         owned_groups: %{},
         cleanup_evidence: %{},
         session_obligations: %{},
         released_sessions: %{},
         released_order: :queue.new(),
         expired_session_floor: 0,
         receipt_capacity: config.receipt_capacity,
         session_capacity: config.session_capacity,
         refusal_key: :crypto.strong_rand_bytes(32),
         cancelled_launchers: %{},
         cancelled_sessions: %{},
         cleanup_supervisor: cleanup_supervisor,
         cleanup_timeout: config.cleanup_timeout,
         shutdown_timeout: config.shutdown_timeout,
         completion_retention: config.completion_retention,
         bootstrap_paths: config.bootstrap_paths,
         cleanup_reconciler: config.cleanup_reconciler,
         shutdown_signaler: config.shutdown_signaler,
         launcher_script:
           Keyword.get(
             opts,
             :launcher_script,
             Application.app_dir(:backplane_agent_runtime, "priv/local_command_launcher.sh")
           ),
         startup_timeout: Keyword.get(opts, :startup_timeout, @default_startup_timeout_ms)
       }}
    else
      {:error, %Error{} = error} -> {:stop, {:shutdown, error}}
    end
  end

  @impl GenServer
  def handle_call(:capabilities, _from, state) do
    capabilities = if state.pipe_stdin, do: %{stdin_close: %{pipe: true, pty: false}}, else: %{}

    {:reply,
     Map.merge(if(state.pty_enabled, do: Pty.capabilities(state.pty), else: %{}), capabilities),
     state}
  end

  def handle_call({:start, request, inherit?}, from, state) do
    case admit_session(state, request) do
      {:ok, state} ->
        inheritance = if inherit?, do: state.inherit_environment, else: false
        start_reserved(request, from, state, inheritance)

      {:error, error} ->
        {:reply, {:error, refusal_error(state, request, error)},
         fence_refusal(state, request, error)}
    end
  end

  def handle_call({:reserve_session, invocation}, _from, state) do
    case admit_session(state, invocation) do
      {:ok, next} ->
        {:reply, :ok, next}

      {:error, error} ->
        {:reply, {:error, refusal_error(state, invocation, error)},
         fence_refusal(state, invocation, error)}
    end
  end

  def handle_call({:validate_refusal, invocation, %Error{} = error}, _from, state) do
    valid? =
      case error do
        %Error{cause: {:local_command_refusal, proof}, details: %{launch_status: :never_started}} ->
          proof == refusal_proof(state, invocation, %{error | cause: nil})

        _ ->
          false
      end

    result =
      if valid?,
        do: :ok,
        else: {:error, Error.new(:unknown_outcome, "command refusal is unverified")}

    {:reply, result, state}
  end

  def handle_call({:acknowledge_release, invocation}, _from, state) do
    with {:ok, receipt} <- session_identity(state, invocation),
         true <- receipt.status == :confirmed do
      {:reply, :ok, retire_receipt(state, invocation.session_id, receipt)}
    else
      false ->
        {:reply, {:error, Error.new(:unknown_outcome, "session release is not confirmed")}, state}

      error ->
        {:reply, error, state}
    end
  end

  @impl GenServer
  def handle_call({:read, job, cursor}, _from, state) do
    case Map.get(state.active, job.port) || Map.get(state.completed, job.port) do
      nil ->
        {:reply, {:error, Error.new(:not_found, "job not found")}, state}

      current ->
        {events, next_cursor} =
          if current.output_policy == :truncate do
            {bytes, next} =
              Backplane.AgentRuntime.Command.OutputBuffer.read(current.output_buffer, cursor)

            {[bytes], next}
          else
            {Enum.slice(current.output, cursor, length(current.output)), length(current.output)}
          end

        {:reply,
         {:ok,
          %{
            output:
              if(current.transport in [:pty, :pipe_broker],
                do: IO.iodata_to_binary(events),
                else: events
              ),
            cursor: next_cursor,
            omitted_output_bytes:
              if(current.output_policy == :truncate,
                do: max(next_cursor - cursor - IO.iodata_length(events), 0),
                else: 0
              ),
            status: current.status,
            finished_at: Map.get(current, :finished_at),
            exit_status: current.exit_status,
            termination_status: current.termination_status,
            cleanup_status: current.cleanup_status,
            cleanup_error: current.cleanup_error,
            output_limit_exceeded?: current.status == :output_limit_exceeded
          }}, state}
    end
  end

  def handle_call({:write, job, chars}, _from, state) do
    case Map.get(state.active, job.port) do
      nil ->
        {:reply, {:error, Error.new(:not_found, "job not found")}, state}

      %{stdin_status: status} when status != :open ->
        {:reply, {:error, Error.new(:validation, "command stdin is closed")}, state}

      current ->
        try do
          written =
            if Map.get(current, :transport, :pipe) in [:pty, :pipe_broker],
              do: Pty.write(job.port, chars),
              else: Port.command(job.port, chars)

          if written,
            do: {:reply, :ok, state},
            else:
              {:reply, {:error, Error.new(:overloaded, "command stdin queue is full")},
               request_cleanup(job.port, :execution_failure, state)}
        rescue
          ArgumentError ->
            {:reply, {:error, Error.new(:execution_failure, "command stdin write failed")}, state}
        end
    end
  end

  def handle_call({:close_stdin, invocation, job}, from, state) do
    case Map.get(state.active, job.port) do
      %{owner_run_id: owner, owner_incarnation: incarnation} = current
      when owner == invocation.owner_run_id and incarnation == job.owner_incarnation ->
        cond do
          Map.get(invocation, :incarnation, 1) != incarnation or
              job.session_id != current.session_id ->
            {:reply, {:error, Error.new(:forbidden, "command input-close identity is stale")},
             state}

          current.transport != :pipe_broker ->
            {:reply,
             {:error,
              Error.new(
                :unsupported_capability,
                "stdin close requires pipe_stdin helper transport; PTY is unsupported"
              )}, state}

          current.stdin_status == :closed ->
            {:reply, :ok, state}

          current.stdin_status == :closing ->
            {:reply, {:error, Error.new(:resource_conflict, "stdin close is pending")}, state}

          true ->
            try do
              if Pty.close_stdin(job.port) do
                Process.send_after(self(), {:stdin_close_timeout, job.port}, 1000)
                next = %{current | stdin_status: :closing, stdin_waiter: from}
                {:noreply, %{state | active: Map.put(state.active, job.port, next)}}
              else
                {:reply, {:error, Error.new(:overloaded, "command stdin queue is full")}, state}
              end
            rescue
              ArgumentError ->
                {:reply, {:error, Error.new(:execution_failure, "command input-close failed")},
                 state}
            end
        end

      _ ->
        {:reply, {:error, Error.new(:not_found, "command input-close identity is unavailable")},
         state}
    end
  end

  @impl GenServer
  def handle_call({:cancel_owner, owner_run_id}, _from, state) do
    state =
      Enum.reduce(state.session_obligations, state, fn
        {session_id, %{owner_run_id: ^owner_run_id, status: :reserved}}, current ->
          session_status(current, %{session_id: session_id}, :confirmed)

        _, current ->
          current
      end)

    pending_for_owner =
      Enum.filter(state.pending, fn {_port, launch} ->
        launch.request.owner_run_id == owner_run_id
      end)

    state =
      Enum.reduce(pending_for_owner, state, fn {port, _launch}, current ->
        fail_pending(
          port,
          Error.new(:cancelled, "local command launch was cancelled"),
          current
        )
      end)

    state =
      state.active
      |> Enum.filter(fn {_port, job} -> job.owner_run_id == owner_run_id end)
      |> Enum.reduce(state, fn {port, _job}, current ->
        request_cleanup(port, :cancelled, current)
      end)

    state =
      state.cleanup_evidence
      |> Enum.filter(fn {_session_id, evidence} -> evidence.owner_run_id == owner_run_id end)
      |> Enum.reduce(state, fn {session_id, _evidence}, current ->
        retry_session_cleanup(session_id, current)
      end)

    {:reply, :ok, state}
  end

  def handle_call({:cancel_session, %{session_id: session_id} = invocation}, _from, state)
      when is_integer(session_id) do
    case ensure_cancellation_identity(state, invocation) do
      {:ok, state} ->
        state =
          case Enum.find(state.pending, fn {_port, launch} ->
                 launch.request.session_id == session_id
               end) do
            {port, _launch} ->
              fail_pending(
                port,
                Error.new(:cancelled, "local command launch was cancelled"),
                state
              )

            nil ->
              case Enum.find(state.active, fn {_port, job} -> job.session_id == session_id end) do
                {port, _job} ->
                  request_cleanup(port, :cancelled, state)

                nil ->
                  case Map.get(state.session_obligations, session_id) do
                    %{status: status} when status in [:reserved, :never_started] ->
                      session_status(state, invocation, :confirmed)

                    _ ->
                      retry_session_cleanup(session_id, state)
                  end
              end
          end

        {:reply, :ok, state}

      {:error, error} ->
        {:reply, {:error, error}, state}
    end
  end

  def handle_call({:session_cleanup_status, %{} = invocation}, from, state) do
    case session_identity(state, invocation) do
      {:ok, _} -> handle_call({:session_cleanup_status, invocation.session_id}, from, state)
      error -> {:reply, error, state}
    end
  end

  def handle_call({:session_cleanup_status, session_id}, _from, state)
      when is_integer(session_id) do
    status =
      cond do
        Enum.any?(state.pending, fn {_port, launch} -> launch.request.session_id == session_id end) ->
          :pending

        Enum.any?(state.active, fn {_port, job} -> job.session_id == session_id end) ->
          :pending

        Enum.any?(state.cleanup_evidence, fn {_key, evidence} ->
          evidence.session_id == session_id and evidence.cleanup_status == :pending
        end) ->
          :pending

        Enum.any?(state.completed, fn {_port, job} ->
          job.session_id == session_id and job.cleanup_status == :uncertain
        end) ->
          :uncertain

        Enum.any?(state.cleanup_evidence, fn {_key, evidence} ->
          evidence.session_id == session_id and evidence.cleanup_status == :uncertain
        end) ->
          :uncertain

        Map.has_key?(state.cancelled_sessions, session_id) ->
          pid = Map.fetch!(state.cancelled_sessions, session_id)

          if Platform.present_or_uncertain?(pid, state.bootstrap_paths),
            do: :pending,
            else: :confirmed

        Map.get(state.session_obligations, session_id, %{})[:status] == :confirmed or
            Map.has_key?(state.released_sessions, session_id) ->
          :confirmed

        true ->
          :unknown
      end

    state =
      if status == :confirmed do
        %{state | cancelled_sessions: Map.delete(state.cancelled_sessions, session_id)}
        |> session_status(%{session_id: session_id}, :confirmed)
      else
        state
      end

    {:reply, status, state}
  end

  def handle_call({:owner_cleanup_status, owner_run_id}, _from, state) do
    {launchers, cancelled_launchers} =
      state.cancelled_launchers
      |> Map.get(owner_run_id, MapSet.new())
      |> Enum.split_with(&Platform.present_or_uncertain?(&1, state.bootstrap_paths))
      |> then(fn {alive, _gone} ->
        {alive,
         if(alive == [],
           do: Map.delete(state.cancelled_launchers, owner_run_id),
           else: Map.put(state.cancelled_launchers, owner_run_id, MapSet.new(alive))
         )}
      end)

    state = %{state | cancelled_launchers: cancelled_launchers}

    pending? =
      Enum.any?(state.pending, fn {_port, pending} ->
        pending.request.owner_run_id == owner_run_id
      end)

    active = Enum.filter(state.active, fn {_port, job} -> job.owner_run_id == owner_run_id end)

    owned =
      Enum.filter(state.owned_groups, fn {_port, group} -> group.owner_run_id == owner_run_id end)

    failed? =
      Enum.any?(state.completed, fn {_port, job} ->
        job.owner_run_id == owner_run_id and job.cleanup_status == :uncertain
      end)

    evidence_failed? =
      Enum.any?(state.cleanup_evidence, fn {_session_id, evidence} ->
        evidence.owner_run_id == owner_run_id and evidence.cleanup_status == :uncertain
      end)

    status =
      cond do
        failed? or evidence_failed? or
            Enum.any?(active, fn {_port, job} -> job.cleanup_status == :uncertain end) ->
          :uncertain

        active != [] or pending? or owned != [] or launchers != [] ->
          :pending

        true ->
          :confirmed
      end

    {:reply, status, state}
  end

  @impl GenServer
  def handle_info({port, {:data, frame}}, state)
      when is_binary(frame) and is_map_key(state.pending, port) do
    pending = Map.fetch!(state.pending, port)

    case Pty.ready(
           frame,
           pending.nonce,
           pending.launcher_pid,
           pending.request,
           state.pty.observer
         ) do
      {:ok, identity} ->
        launch =
          with :ok <- alive_owner(pending.request),
               {:ok, remaining} <- remaining_deadline(pending),
               do: {:ok, remaining}

        {pending, remaining} =
          case {Map.get(pending, :failure), launch} do
            {nil, {:ok, remaining}} -> {pending, remaining}
            {nil, {:error, error}} -> {Map.put(pending, :failure, error), 1}
            {_error, _} -> {pending, 1}
          end

        if Map.get(pending, :failure) || Pty.acknowledge(port, pending.nonce) do
          activate_pending(port, pending, identity.child, remaining, state, identity)
        else
          {:noreply,
           fail_pending(
             port,
             Error.new(:unknown_outcome, "PTY launch acknowledgement failed"),
             state
           )}
        end

      _ ->
        {:noreply,
         fail_pending(
           port,
           Error.new(:unknown_outcome, "PTY readiness could not be verified"),
           state
         )}
    end
  end

  def handle_info({port, {:data, frame}}, state)
      when is_binary(frame) and is_map_key(state.active, port) do
    {:noreply, pty_frame(port, frame, state)}
  end

  def handle_info({:pty_cleanup_timeout, port, token}, state) do
    case Map.get(state.active, port) do
      %{transport: transport, cleanup_token: ^token} = job
      when transport in [:pty, :pipe_broker] ->
        Pty.close(port)

        {:noreply,
         settle_job(port, {:error, pty_error(job, "PTY cleanup proof timed out")}, state)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:pty_startup_cleanup_timeout, port}, state) do
    case Map.get(state.pending, port) do
      %{transport: transport} = pending when transport in [:pty, :pipe_broker] ->
        Pty.close(port)

        error =
          Error.new(:unknown_outcome, "PTY startup cleanup proof is unavailable",
            details: %{broker_pid: pending.launcher_pid, launch_id: pending.nonce}
          )

        GenServer.reply(pending.from, {:error, error})
        if pending.owner_monitor_ref, do: Process.demonitor(pending.owner_monitor_ref, [:flush])

        evidence = %{
          transport: pending.transport,
          session_id: pending.session_id,
          owner_run_id: pending.request.owner_run_id,
          owner_incarnation: Map.get(pending.request, :incarnation, 1),
          process_group_id: nil,
          pty_identity: nil,
          workspace: pending.request.workspace,
          cleanup_status: :uncertain,
          cleanup_error: error,
          cleanup_token: nil,
          cleanup_task_pid: nil,
          cleanup_task_ref: nil,
          cleanup_timer: nil,
          cleanup_progress: nil
        }

        state = %{
          state
          | pending: Map.delete(state.pending, port),
            cleanup_evidence: Map.put(state.cleanup_evidence, pending.session_id, evidence)
        }

        {:noreply, state}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({port, {:data, {:eol, line}}}, state) when is_map_key(state.pending, port) do
    pending = Map.fetch!(state.pending, port)

    with {:ok, pid} <- parse_handshake(line, pending.nonce),
         :ok <- validate_process_identity(pid, pending.launcher_pid, state.bootstrap_paths),
         :ok <- alive_owner(pending.request),
         {:ok, remaining} <- remaining_deadline(pending),
         true <- Port.command(port, acknowledgement(pending.nonce, pid)) do
      activate_pending(port, pending, pid, remaining, state, nil)
    else
      {:error, %Error{} = error} ->
        {:noreply, fail_pending(port, error, state)}

      _reason ->
        {:noreply,
         fail_pending(
           port,
           Error.new(:execution_failure, "local command launcher handshake failed"),
           state
         )}
    end
  end

  def handle_info({port, {:data, _data}}, state) when is_map_key(state.pending, port) do
    {:noreply,
     fail_pending(
       port,
       Error.new(:execution_failure, "local command launcher handshake failed"),
       state
     )}
  end

  def handle_info({port, {:data, {mode, data}}}, state)
      when mode in [:eol, :noeol] and is_map_key(state.active, port) do
    job = Map.fetch!(state.active, port)
    line = IO.iodata_to_binary(data)
    size = byte_size(line) + @output_entry_overhead

    if job.output_policy == :truncate do
      bytes = if mode == :eol, do: line <> "\n", else: line
      buffer = Backplane.AgentRuntime.Command.OutputBuffer.append(job.output_buffer, bytes)
      {:noreply, %{state | active: Map.put(state.active, port, %{job | output_buffer: buffer})}}
    else
      if job.bytes + size > job.output_limit do
        {:noreply, request_cleanup(port, :output_limit_exceeded, state)}
      else
        job = %{job | output: job.output ++ [line], bytes: job.bytes + size}
        {:noreply, %{state | active: Map.put(state.active, port, job)}}
      end
    end
  end

  def handle_info({port, {:exit_status, status}}, state) when is_map_key(state.active, port) do
    job = Map.fetch!(state.active, port)

    if Map.get(job, :transport, :pipes) in [:pty, :pipe_broker] do
      job = %{job | broker_exit: status, port_closed?: true}
      state = %{state | active: Map.put(state.active, port, job)}

      state =
        if job.cleanup_token, do: state, else: request_cleanup(port, :execution_failure, state)

      {:noreply, finish_pty(port, state)}
    else
      cancel_timer(job.settle_timer)
      state = %{state | active: Map.put(state.active, port, %{job | exit_status: status})}
      terminal_status = if status == 0, do: :completed, else: :failed
      {:noreply, request_cleanup(port, terminal_status, state)}
    end
  end

  def handle_info({port, :closed}, state) when is_map_key(state.active, port) do
    {:noreply, mark_port_closed(port, state)}
  end

  def handle_info({port, :closed}, state) when is_map_key(state.pending, port) do
    {:noreply,
     fail_pending(
       port,
       Error.new(:execution_failure, "local command launcher closed before handshake"),
       state
     )}
  end

  def handle_info({:startup_timeout, port}, state) when is_map_key(state.pending, port) do
    {:noreply,
     fail_pending(port, Error.new(:timeout, "local command launcher handshake timed out"), state)}
  end

  def handle_info({:startup_timeout, _port}, state), do: {:noreply, state}

  def handle_info({:stdin_close_timeout, port}, state) do
    case Map.get(state.active, port) do
      %{stdin_waiter: waiter} = job when not is_nil(waiter) ->
        GenServer.reply(
          waiter,
          {:error, Error.new(:unknown_outcome, "stdin close acknowledgement unavailable")}
        )

        {:noreply, %{state | active: Map.put(state.active, port, %{job | stdin_waiter: nil})}}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:timeout, port}, state) when is_map_key(state.active, port) do
    {:noreply, request_cleanup(port, :deadline_exceeded, state)}
  end

  def handle_info({:timeout, _port}, state), do: {:noreply, state}

  def handle_info({:EXIT, port, reason}, state) when is_map_key(state.pending, port) do
    {:noreply,
     fail_pending(
       port,
       Error.new(:execution_failure, "local command launcher exited before handshake",
         details: %{reason: inspect(reason)}
       ),
       state
     )}
  end

  def handle_info({:EXIT, port, _reason}, state) when is_map_key(state.active, port) do
    {:noreply, mark_port_closed(port, state)}
  end

  def handle_info({:settle_exit, port}, state) when is_map_key(state.active, port) do
    job = Map.fetch!(state.active, port)

    if job.transport in [:pty, :pipe_broker] do
      {:noreply,
       settle_job(port, {:error, pty_error(job, "PTY broker exit proof is missing")}, state)}
    else
      if is_nil(job.exit_status) and is_nil(job.cleanup_token) do
        {:noreply, request_cleanup(port, :execution_failure, state)}
      else
        {:noreply, state}
      end
    end
  end

  def handle_info({:settle_exit, _port}, state), do: {:noreply, state}

  def handle_info({:termination_requested, port, token}, state)
      when is_map_key(state.active, port) do
    job = Map.fetch!(state.active, port)

    if job.cleanup_token == token do
      updated = %{job | termination_status: :requested}
      {:noreply, %{state | active: Map.put(state.active, port, updated)}}
    else
      {:noreply, state}
    end
  end

  def handle_info({:termination_requested, _port, _token}, state), do: {:noreply, state}

  def handle_info({ref, result}, state) when is_reference(ref) do
    case active_cleanup_by_ref(state, ref) do
      {port, _job} ->
        Process.demonitor(ref, [:flush])
        {:noreply, settle_job(port, normalize_cleanup_result(result), state)}

      nil ->
        case evidence_cleanup_by_ref(state, ref) do
          {session_id, _evidence} ->
            Process.demonitor(ref, [:flush])
            {:noreply, settle_evidence(session_id, normalize_cleanup_result(result), state)}

          nil ->
            {:noreply, state}
        end
    end
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    case owner_by_ref(state, ref) do
      {:pending, port} ->
        {:noreply, fail_pending(port, Error.new(:cancelled, "command owner stopped"), state)}

      {:active, port} ->
        {:noreply, request_cleanup(port, :cancelled, state)}

      nil ->
        case active_cleanup_by_ref(state, ref) do
          {port, %{cleanup_task_pid: ^pid}} ->
            error =
              Error.new(
                :resource_conflict,
                "local command cleanup worker exited before settlement",
                details: %{reason: inspect(reason)}
              )

            {:noreply, settle_job(port, {:error, error}, state)}

          nil ->
            case evidence_cleanup_by_ref(state, ref) do
              {session_id, %{cleanup_task_pid: ^pid}} ->
                error =
                  Error.new(
                    :resource_conflict,
                    "local command cleanup worker exited before settlement",
                    details: %{reason: inspect(reason)}
                  )

                {:noreply, settle_evidence(session_id, {:error, error}, state)}

              _other ->
                {:noreply, state}
            end

          _other ->
            {:noreply, state}
        end
    end
  end

  def handle_info({:cleanup_phase, port, token, phase}, state) do
    path =
      case port do
        {:session, session_id} -> [:cleanup_evidence, session_id]
        _ -> [:active, port]
      end

    case get_in(state, path) do
      %{cleanup_token: ^token, cleanup_progress: progress} = entry when is_map(progress) ->
        progress = %{
          progress
          | phase: phase,
            phase_started_at: System.monotonic_time(:millisecond)
        }

        {:noreply, put_in(state, path, %{entry | cleanup_progress: progress})}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:cleanup_timeout, port, token, ref}, state)
      when is_map_key(state.active, port) do
    job = Map.fetch!(state.active, port)

    if job.cleanup_token == token and job.cleanup_task_ref == ref do
      if is_pid(job.cleanup_task_pid) and Process.alive?(job.cleanup_task_pid),
        do: Process.exit(job.cleanup_task_pid, :kill)

      error =
        Error.new(:resource_conflict, "local command cleanup reconciliation timed out",
          details: cleanup_timeout_details(job, state.cleanup_timeout)
        )

      {:noreply, settle_job(port, {:error, error}, state)}
    else
      {:noreply, state}
    end
  end

  def handle_info({:cleanup_timeout, {:session, session_id}, token, ref}, state) do
    case Map.get(state.cleanup_evidence, session_id) do
      %{cleanup_token: ^token, cleanup_task_ref: ^ref} = evidence ->
        if is_pid(evidence.cleanup_task_pid) and Process.alive?(evidence.cleanup_task_pid),
          do: Process.exit(evidence.cleanup_task_pid, :kill)

        error =
          Error.new(:resource_conflict, "local command cleanup reconciliation timed out",
            details: cleanup_timeout_details(evidence, state.cleanup_timeout)
          )

        {:noreply, settle_evidence(session_id, {:error, error}, state)}

      _other ->
        {:noreply, state}
    end
  end

  def handle_info({:cleanup_timeout, _port, _token, _ref}, state), do: {:noreply, state}

  def handle_info({:cleanup_result, port, token, result}, state)
      when is_map_key(state.active, port) do
    job = Map.fetch!(state.active, port)

    if job.cleanup_token == token do
      if is_pid(job.cleanup_task_pid) and Process.alive?(job.cleanup_task_pid),
        do: Process.exit(job.cleanup_task_pid, :kill)

      {:noreply, settle_job(port, normalize_cleanup_result(result), state)}
    else
      {:noreply, state}
    end
  end

  def handle_info({:cleanup_result, {:session, session_id}, token, result}, state) do
    case Map.get(state.cleanup_evidence, session_id) do
      %{cleanup_token: ^token} = evidence ->
        if is_pid(evidence.cleanup_task_pid) and Process.alive?(evidence.cleanup_task_pid),
          do: Process.exit(evidence.cleanup_task_pid, :kill)

        {:noreply, settle_evidence(session_id, normalize_cleanup_result(result), state)}

      _other ->
        {:noreply, state}
    end
  end

  def handle_info({:cleanup_result, _port, _token, _result}, state), do: {:noreply, state}

  def handle_info({:cleanup_completed, port, token}, state) do
    completed =
      case Map.get(state.completed, port) do
        %{completion_token: ^token, session_id: id, cleanup_status: :confirmed}
        when is_integer(id) ->
          if Map.has_key?(state.session_obligations, id) do
            Process.send_after(
              self(),
              {:cleanup_completed, port, token},
              max(100, state.completion_retention)
            )

            state.completed
          else
            Map.delete(state.completed, port)
          end

        %{completion_token: ^token} ->
          Map.delete(state.completed, port)

        _other ->
          state.completed
      end

    {:noreply, %{state | completed: completed}}
  end

  def handle_info({_port, {:data, _data}}, state), do: {:noreply, state}
  def handle_info({_port, {:exit_status, _status}}, state), do: {:noreply, state}
  def handle_info({_port, :closed}, state), do: {:noreply, state}
  def handle_info({:EXIT, _port, _reason}, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    state = shutdown_ptys(state)
    Enum.each(state.pending, fn {port, _pending} -> close_port(port) end)

    stop_cleanup_tasks(state.cleanup_supervisor)

    group_ids =
      state.owned_groups
      |> Map.values()
      |> Enum.reject(&(Map.get(&1, :transport) in [:pty, :pipe_broker]))
      |> Enum.map(& &1.process_group_id)
      |> Enum.uniq()

    Enum.each(group_ids, &shutdown_signal(&1, state.shutdown_signaler, state.bootstrap_paths))

    pending_pids =
      state.pending
      |> Enum.reject(fn {_port, pending} -> pending.transport in [:pty, :pipe_broker] end)
      |> Enum.map(fn {_port, pending} -> pending.launcher_pid end)

    pending_pids =
      if Map.has_key?(state.bootstrap_paths, :session_helper) do
        pending_pids ++
          (state.owned_groups
           |> Map.values()
           |> Enum.map(&Map.get(&1, :launcher_pid))
           |> Enum.filter(&is_integer/1))
      else
        pending_pids
      end

    reconcile_shutdown(group_ids, pending_pids, state.shutdown_timeout, state.bootstrap_paths)
    stop_cleanup_supervisor(state.cleanup_supervisor, state.shutdown_timeout)

    :ok
  end

  defp pty_frame(port, "E", state) do
    job = Map.fetch!(state.active, port)
    if job.stdin_waiter, do: GenServer.reply(job.stdin_waiter, :ok)

    %{
      state
      | active: Map.put(state.active, port, %{job | stdin_status: :closed, stdin_waiter: nil})
    }
  end

  defp pty_frame(port, <<"O", bytes::binary>>, state) do
    job = Map.fetch!(state.active, port)

    {text, held} = Pty.project(job.utf8_pending <> bytes, false)
    # Reserve replacement space for every incomplete suffix byte. Its later
    # projection can expand to U+FFFD without exceeding the retention budget.
    retained = byte_size(text) + 3 * byte_size(held) - 3 * byte_size(job.utf8_pending)
    size = retained + @output_entry_overhead

    if job.output_policy == :truncate do
      buffer = Backplane.AgentRuntime.Command.OutputBuffer.append(job.output_buffer, text)
      job = %{job | output_buffer: buffer, utf8_pending: held}
      %{state | active: Map.put(state.active, port, job)}
    else
      if job.bytes + size > job.output_limit do
        request_cleanup(port, :output_limit_exceeded, state)
      else
        output = if text == "", do: job.output, else: job.output ++ [text]
        job = %{job | output: output, utf8_pending: held, bytes: job.bytes + size}
        %{state | active: Map.put(state.active, port, job)}
      end
    end
  end

  defp pty_frame(port, <<"X", status::binary>>, state) do
    case Integer.parse(status) do
      {exit_status, ""} ->
        job = Map.fetch!(state.active, port)
        state = %{state | active: Map.put(state.active, port, %{job | exit_status: exit_status})}
        request_cleanup(port, if(exit_status == 0, do: :completed, else: :failed), state)

      _ ->
        request_cleanup(port, :execution_failure, state)
    end
  end

  defp pty_frame(port, "L", state), do: request_cleanup(port, :output_limit_exceeded, state)

  defp pty_frame(port, <<"F", _::binary>> = frame, state) do
    job = Map.fetch!(state.active, port)

    case Pty.proof(frame, job.pty_identity) do
      {:ok, proof} ->
        job = %{
          job
          | pty_proof: proof,
            exit_status: proof.exit_status
        }

        state = %{state | active: Map.put(state.active, port, job)}

        state =
          if job.cleanup_token,
            do: state,
            else:
              request_cleanup(
                port,
                if(proof.exit_status == 0, do: :completed, else: :failed),
                state
              )

        if state.pty.exit_ack?, do: Pty.acknowledge_exit(port)
        finish_pty(port, state)

      _ ->
        job = %{
          job
          | cleanup_error:
              job.cleanup_error || pty_error(job, "PTY final proof is malformed or stale")
        }

        state = %{state | active: Map.put(state.active, port, job)}
        request_cleanup(port, :execution_failure, state)
    end
  end

  defp pty_frame(port, _frame, state), do: request_cleanup(port, :execution_failure, state)

  defp finish_pty(port, state) do
    job = Map.fetch!(state.active, port)

    if is_integer(job.broker_exit) do
      result =
        if ((job.broker_exit == 0 and job.pty_proof) && job.pty_proof.confirmed?) and
             is_nil(job.cleanup_error),
           do: :ok,
           else: {:error, job.cleanup_error || pty_error(job, "PTY cleanup proof is incomplete")}

      settle_job(port, result, state)
    else
      state
    end
  end

  defp pty_error(job, message) do
    Error.new(:unknown_outcome, message,
      details: %{
        launch: job.pty_identity,
        proof: job.pty_proof,
        broker_exit: job.broker_exit,
        scope: :terminal_session
      }
    )
  end

  defp shutdown_ptys(state) do
    Enum.each(state.pending, fn {port, pending} ->
      if pending.transport in [:pty, :pipe_broker], do: Pty.cancel(port)
    end)

    state =
      Enum.reduce(state.active, state, fn {port, job}, current ->
        if job.transport in [:pty, :pipe_broker],
          do: request_cleanup(port, :cancelled, current),
          else: current
      end)

    shutdown_ptys_until(state, System.monotonic_time(:millisecond) + state.shutdown_timeout)
  end

  defp shutdown_ptys_until(state, deadline) do
    pending? =
      Enum.any?(state.active, fn {_, job} -> job.transport in [:pty, :pipe_broker] end) or
        Enum.any?(state.pending, fn {_, job} -> job.transport in [:pty, :pipe_broker] end)

    if pending? and System.monotonic_time(:millisecond) < deadline do
      receive do
        {port, {:data, _}} = message
        when is_map_key(state.active, port) or is_map_key(state.pending, port) ->
          {:noreply, next} = handle_info(message, state)
          shutdown_ptys_until(next, deadline)

        {port, {:exit_status, _}} = message
        when is_map_key(state.active, port) or is_map_key(state.pending, port) ->
          {:noreply, next} = handle_info(message, state)
          shutdown_ptys_until(next, deadline)
      after
        max(0, deadline - System.monotonic_time(:millisecond)) -> state
      end
    else
      state
    end
  end

  defp activate_pending(port, pending, pid, remaining, state, identity) do
    Process.cancel_timer(pending.timer)

    timer =
      if remaining == :infinity,
        do: nil,
        else: Process.send_after(self(), {:timeout, port}, remaining)

    job = %{
      tty: pending.transport == :pty,
      transport: pending.transport,
      launcher_pid: pending.launcher_pid,
      pty_identity: identity,
      pty_proof: nil,
      broker_exit: nil,
      utf8_pending: "",
      stdin_status: :open,
      stdin_waiter: nil,
      startup_from: if(Map.get(pending, :failure), do: pending.from),
      startup_error: Map.get(pending, :failure),
      startup_request: if(Map.get(pending, :failure), do: pending.request),
      port: port,
      session_id: pending.session_id,
      owner_incarnation: Map.get(pending.request, :incarnation, 1),
      owner_monitor_ref: pending.owner_monitor_ref,
      process_group_id: pid,
      owner_run_id: pending.request.owner_run_id,
      workspace: pending.request.workspace,
      deadline:
        if(remaining == :infinity,
          do: :infinity,
          else: System.monotonic_time(:millisecond) + remaining
        ),
      output_policy: Map.get(pending.request, :output_policy, :terminate),
      output_buffer:
        Backplane.AgentRuntime.Command.OutputBuffer.new(pending.request.output_limit),
      output_limit: pending.request.output_limit,
      cursor: 0,
      output: [],
      bytes: 0,
      status: :running,
      finished_at: nil,
      exit_status: nil,
      timer: timer,
      settle_timer: nil,
      terminal_status: nil,
      cleanup_token: nil,
      cleanup_task_pid: nil,
      cleanup_task_ref: nil,
      cleanup_timer: nil,
      cleanup_progress: nil,
      completion_token: nil,
      cleanup_status: :not_started,
      cleanup_error: nil,
      termination_status: :not_requested,
      port_closed?: false
    }

    unless Map.get(pending, :failure) do
      GenServer.reply(
        pending.from,
        {:ok,
         Map.drop(job, [
           :process_group_id,
           :launcher_pid,
           :transport,
           :pty_identity,
           :pty_proof,
           :broker_exit,
           :utf8_pending,
           :stdin_waiter,
           :startup_from,
           :startup_error,
           :startup_request,
           :timer,
           :settle_timer,
           :cleanup_token,
           :cleanup_task_pid,
           :cleanup_task_ref,
           :cleanup_timer,
           :cleanup_progress
         ])}
      )
    end

    next =
      %{
        state
        | pending: Map.delete(state.pending, port),
          active: Map.put(state.active, port, job),
          owned_groups:
            Map.put(state.owned_groups, port, %{
              transport: pending.transport,
              launcher_pid: pending.launcher_pid,
              process_group_id: pid,
              workspace: pending.request.workspace,
              owner_run_id: pending.request.owner_run_id,
              session_id: pending.session_id,
              owner_incarnation: Map.get(pending.request, :incarnation, 1)
            })
      }

    next = if Map.get(pending, :failure), do: request_cleanup(port, :cancelled, next), else: next
    {:noreply, next}
  end

  defp start_reserved(%{tty: true} = request, _from, %{pty_enabled: false} = state, _inheritance) do
    error =
      refusal_error(
        state,
        request,
        Error.new(:unsupported_capability, "PTY execution is unavailable"),
        reservation: :created
      )

    {:reply, {:error, error}, session_status(state, request, :never_started)}
  end

  defp start_reserved(request, from, state, inheritance) do
    if is_pid(Map.get(request, :owner_pid)) and not Process.alive?(request.owner_pid) do
      {:reply,
       {:error,
        refusal_error(state, request, Error.new(:cancelled, "command owner is no longer alive"),
          reservation: :created
        )}, session_status(state, request, :never_started)}
    else
      if active_workspace?(state, request.workspace) do
        {:reply,
         {:error,
          refusal_error(
            state,
            request,
            Error.new(:resource_conflict, "workspace already has an active command",
              details: %{workspace: request.workspace}
            ),
            reservation: :created
          )}, session_status(state, request, :never_started)}
      else
        if map_size(state.active) + map_size(state.pending) + map_size(state.completed) +
             map_size(state.cleanup_evidence) >= state.session_capacity do
          {:reply,
           {:error,
            refusal_error(
              state,
              request,
              Error.new(:overloaded, "local command retained resource capacity reached"),
              reservation: :created
            )}, session_status(state, request, :never_started)}
        else
          request =
            if Map.get(request, :tty, false) or state.pipe_stdin,
              do:
                Map.update(
                  request,
                  :terminal,
                  %{
                    rows: state.pty.rows,
                    columns: state.pty.columns
                  },
                  fn terminal ->
                    terminal || %{rows: state.pty.rows, columns: state.pty.columns}
                  end
                ),
              else: request

          state = session_status(state, request, :launching)
          nonce = nonce()
          environment = launch_environment(request.environment, inheritance)

          spawn_opts = [
            :use_stdio,
            :stderr_to_stdout,
            :hide,
            :exit_status,
            {:line, 1024},
            {:args,
             [
               state.bootstrap_paths.launch_args,
               state.bootstrap_paths.sh,
               state.launcher_script,
               nonce,
               request.executable
             ]
             |> List.flatten()
             |> Kernel.++(List.wrap(request.arguments))},
            {:env, environment},
            {:cd, request.workspace}
          ]

          transport =
            cond do
              Map.get(request, :tty, false) -> :pty
              state.pipe_stdin -> :pipe_broker
              true -> :pipe
            end

          opened =
            if transport in [:pty, :pipe_broker],
              do: Pty.open(state.pty, request, nonce, environment, state.cleanup_timeout),
              else:
                {:ok, Port.open({:spawn_executable, state.bootstrap_paths.setsid}, spawn_opts)}

          case opened do
            {:ok, port} ->
              {:os_pid, launcher_pid} = :erlang.port_info(port, :os_pid)

              startup_limit = min(state.startup_timeout, request.deadline_limit)
              timer = Process.send_after(self(), {:startup_timeout, port}, startup_limit)

              pending = %{
                transport: transport,
                from: from,
                request: request,
                nonce: nonce,
                session_id: Map.get(request, :session_id),
                launcher_pid: launcher_pid,
                started_at: System.monotonic_time(:millisecond),
                timer: timer,
                owner_monitor_ref:
                  if(is_pid(Map.get(request, :owner_pid)), do: Process.monitor(request.owner_pid))
              }

              {:noreply,
               %{
                 state
                 | pending: Map.put(state.pending, port, pending),
                   workspaces: MapSet.put(state.workspaces, request.workspace)
               }}

            {:error, error} ->
              {:reply, {:error, refusal_error(state, request, error, reservation: :created)},
               session_status(state, request, :never_started)}
          end
        end
      end
    end
  end

  defp fail_pending(port, error, state) do
    case Map.get(state.pending, port) do
      %{transport: transport} = pending when transport in [:pty, :pipe_broker] ->
        if Map.has_key?(pending, :failure) do
          state
        else
          Process.cancel_timer(pending.timer)
          Pty.cancel(port)

          timer =
            Process.send_after(
              self(),
              {:pty_startup_cleanup_timeout, port},
              state.cleanup_timeout
            )

          pending = pending |> Map.put(:failure, error) |> Map.put(:timer, timer)
          %{state | pending: Map.put(state.pending, port, pending)}
        end

      _ ->
        fail_pipe_pending(port, error, state)
    end
  end

  defp fail_pipe_pending(port, error, state) do
    case Map.pop(state.pending, port) do
      {nil, _pending} ->
        state

      {pending, pending_by_port} ->
        Process.cancel_timer(pending.timer)
        if pending.owner_monitor_ref, do: Process.demonitor(pending.owner_monitor_ref, [:flush])
        close_port(port)
        GenServer.reply(pending.from, {:error, error})

        %{
          state
          | pending: pending_by_port,
            cancelled_launchers:
              Map.update(
                state.cancelled_launchers,
                pending.request.owner_run_id,
                MapSet.new([pending.launcher_pid]),
                &MapSet.put(&1, pending.launcher_pid)
              ),
            cancelled_sessions:
              if(is_integer(pending.session_id),
                do: Map.put(state.cancelled_sessions, pending.session_id, pending.launcher_pid),
                else: state.cancelled_sessions
              ),
            workspaces: MapSet.delete(state.workspaces, pending.request.workspace)
        }
    end
  end

  defp await_session_cleanup(server, invocation, deadline) do
    case GenServer.call(server, {:session_cleanup_status, invocation}) do
      :confirmed ->
        :ok

      :uncertain ->
        {:error, Error.new(:unknown_outcome, "local command cleanup is uncertain")}

      :pending ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error, Error.new(:unknown_outcome, "local command cleanup confirmation timed out")}
        else
          Process.sleep(10)
          await_session_cleanup(server, invocation, deadline)
        end

      :unknown ->
        {:error, Error.new(:unknown_outcome, "local command cleanup identity is unknown")}

      {:error, %Error{}} = error ->
        error
    end
  end

  defp request_cleanup(port, requested_status, state) do
    case Map.get(state.active, port) do
      %{transport: transport} = job when transport in [:pty, :pipe_broker] ->
        terminal = choose_terminal_status(job.terminal_status, requested_status)

        if job.cleanup_token do
          %{
            state
            | active:
                Map.put(state.active, port, %{
                  job
                  | terminal_status: terminal,
                    status: cleanup_pending_status(terminal)
                })
          }
        else
          cancel_timer(job.timer)
          token = make_ref()
          Pty.cancel(port)

          timer =
            Process.send_after(self(), {:pty_cleanup_timeout, port, token}, state.cleanup_timeout)

          job = %{
            job
            | cleanup_token: token,
              cleanup_timer: timer,
              cleanup_progress: cleanup_progress(),
              cleanup_status: :pending,
              termination_status: :requested,
              terminal_status: terminal,
              status: cleanup_pending_status(terminal)
          }

          %{state | active: Map.put(state.active, port, job)}
        end

      _ ->
        request_pipe_cleanup(port, requested_status, state)
    end
  end

  defp request_pipe_cleanup(port, requested_status, state) do
    job = Map.fetch!(state.active, port)
    terminal_status = choose_terminal_status(job.terminal_status, requested_status)
    status = cleanup_pending_status(terminal_status)

    if job.cleanup_token do
      updated = %{job | terminal_status: terminal_status, status: status}
      %{state | active: Map.put(state.active, port, updated)}
    else
      cancel_timer(job.timer)
      token = make_ref()
      owner = self()

      %Task{pid: task_pid, ref: task_ref} =
        Task.Supervisor.async_nolink(state.cleanup_supervisor, fn ->
          reconcile_job(state, owner, port, token, job)
        end)

      cleanup_timer =
        Process.send_after(
          self(),
          {:cleanup_timeout, port, token, task_ref},
          state.cleanup_timeout
        )

      updated = %{
        job
        | cleanup_token: token,
          cleanup_task_pid: task_pid,
          cleanup_task_ref: task_ref,
          cleanup_timer: cleanup_timer,
          cleanup_progress: cleanup_progress(),
          cleanup_status: :pending,
          terminal_status: terminal_status,
          status: status
      }

      %{state | active: Map.put(state.active, port, updated)}
    end
  end

  defp reconcile_job(state, owner, port, token, job) do
    with :ok <- state.cleanup_reconciler.(owner, port, token, job.process_group_id) do
      Platform.confirm_launcher_exit(Map.get(job, :launcher_pid), state.bootstrap_paths)
    end
  end

  defp retry_session_cleanup(session_id, state) do
    case Map.get(state.cleanup_evidence, session_id) do
      %{transport: transport} when transport in [:pty, :pipe_broker] ->
        state

      %{cleanup_status: :uncertain, cleanup_task_ref: nil} = evidence ->
        token = make_ref()
        owner = self()

        %Task{pid: task_pid, ref: task_ref} =
          Task.Supervisor.async_nolink(state.cleanup_supervisor, fn ->
            reconcile_job(state, owner, {:session, session_id}, token, evidence)
          end)

        cleanup_timer =
          Process.send_after(
            self(),
            {:cleanup_timeout, {:session, session_id}, token, task_ref},
            state.cleanup_timeout
          )

        updated = %{
          evidence
          | cleanup_status: :pending,
            cleanup_token: token,
            cleanup_task_pid: task_pid,
            cleanup_task_ref: task_ref,
            cleanup_timer: cleanup_timer,
            cleanup_progress: cleanup_progress()
        }

        %{state | cleanup_evidence: Map.put(state.cleanup_evidence, session_id, updated)}

      _other ->
        state
    end
  end

  defp settle_job(port, cleanup_result, state) do
    case Map.pop(state.active, port) do
      {nil, _active} ->
        state

      {job, active} ->
        if job.stdin_waiter do
          GenServer.reply(
            job.stdin_waiter,
            {:error,
             Error.new(:unknown_outcome, "command settled before stdin close acknowledgement")}
          )
        end

        job =
          finalize_pty_output(%{
            job
            | stdin_waiter: nil,
              finished_at: System.system_time(:millisecond)
          })

        if job.owner_monitor_ref, do: Process.demonitor(job.owner_monitor_ref, [:flush])
        cancel_timer(job.timer)
        cancel_timer(job.settle_timer)
        cancel_timer(job.cleanup_timer)
        demonitor_cleanup(job.cleanup_task_ref)
        completion_token = make_ref()

        {job, release_workspace?} =
          case cleanup_result do
            :ok ->
              {%{
                 job
                 | status: job.terminal_status,
                   cleanup_status: :confirmed,
                   cleanup_error: nil,
                   completion_token: completion_token
               }, true}

            {:error, %Error{} = error} ->
              {%{
                 job
                 | status: :cleanup_failed,
                   cleanup_status: :uncertain,
                   cleanup_error: error,
                   completion_token: completion_token
               }, false}
          end

        if job.transport in [:pty, :pipe_broker] and job.startup_from do
          error =
            if (cleanup_result == :ok and job.pty_proof) &&
                 job.pty_proof.dispatch == "never_started",
               do:
                 refusal_error(state, job.startup_request, job.startup_error,
                   reservation: :created
                 ),
               else: pty_error(job, "PTY startup outcome is uncertain")

          GenServer.reply(job.startup_from, {:error, error})
        end

        Process.send_after(
          self(),
          {:cleanup_completed, port, completion_token},
          state.completion_retention
        )

        state = %{
          state
          | active: active,
            completed: Map.put(state.completed, port, job),
            cleanup_evidence:
              cond do
                not is_integer(job.session_id) -> state.cleanup_evidence
                release_workspace? -> Map.delete(state.cleanup_evidence, job.session_id)
                true -> Map.put(state.cleanup_evidence, job.session_id, cleanup_evidence(job))
              end,
            owned_groups:
              if(release_workspace?,
                do: Map.delete(state.owned_groups, port),
                else: state.owned_groups
              ),
            workspaces:
              if(release_workspace?,
                do: MapSet.delete(state.workspaces, job.workspace),
                else: state.workspaces
              )
        }

        if release_workspace?, do: session_status(state, job, :confirmed), else: state
    end
  end

  defp finalize_pty_output(%{transport: transport} = job)
       when transport in [:pty, :pipe_broker] do
    {text, ""} = Pty.project(job.utf8_pending, true)
    output = if text == "", do: job.output, else: job.output ++ [text]
    # Replacement bytes were reserved when the incomplete suffix was retained.
    if job.output_policy == :truncate do
      %{
        job
        | output_buffer:
            Backplane.AgentRuntime.Command.OutputBuffer.append(job.output_buffer, text),
          utf8_pending: ""
      }
    else
      %{job | output: output, utf8_pending: ""}
    end
  end

  defp finalize_pty_output(job), do: job

  defp settle_evidence(session_id, cleanup_result, state) do
    case Map.pop(state.cleanup_evidence, session_id) do
      {nil, _evidence} ->
        state

      {evidence, remaining} ->
        cancel_timer(evidence.cleanup_timer)
        demonitor_cleanup(evidence.cleanup_task_ref)

        case cleanup_result do
          :ok ->
            completed =
              Map.new(state.completed, fn {port, job} ->
                if job.session_id == session_id and job.owner_run_id == evidence.owner_run_id and
                     job.owner_incarnation == evidence.owner_incarnation do
                  {port, %{job | cleanup_status: :confirmed}}
                else
                  {port, job}
                end
              end)

            %{
              state
              | cleanup_evidence: remaining,
                completed: completed,
                owned_groups: drop_owned_group(state.owned_groups, session_id),
                workspaces: MapSet.delete(state.workspaces, evidence.workspace)
            }
            |> session_status(evidence, :confirmed)

          {:error, %Error{} = error} ->
            retained = %{
              evidence
              | cleanup_status: :uncertain,
                cleanup_error: error,
                cleanup_token: nil,
                cleanup_task_pid: nil,
                cleanup_task_ref: nil,
                cleanup_timer: nil
            }

            %{state | cleanup_evidence: Map.put(remaining, session_id, retained)}
        end
    end
  end

  defp cleanup_evidence(job) do
    %{
      transport: job.transport,
      launcher_pid: job.launcher_pid,
      pty_identity: job.pty_identity,
      session_id: job.session_id,
      owner_run_id: job.owner_run_id,
      owner_incarnation: job.owner_incarnation,
      process_group_id: job.process_group_id,
      workspace: job.workspace,
      cleanup_status: :uncertain,
      cleanup_error: job.cleanup_error,
      cleanup_token: nil,
      cleanup_task_pid: nil,
      cleanup_task_ref: nil,
      cleanup_timer: nil,
      cleanup_progress: nil
    }
  end

  defp drop_owned_group(owned_groups, session_id) do
    owned_groups
    |> Enum.reject(fn {_port, group} -> Map.get(group, :session_id) == session_id end)
    |> Map.new()
  end

  defp alive_owner(%{owner_pid: pid}) when is_pid(pid) do
    if Process.alive?(pid),
      do: :ok,
      else: {:error, Error.new(:cancelled, "command owner stopped during launch")}
  end

  defp alive_owner(_), do: :ok

  defp owner_by_ref(state, ref) do
    cond do
      pending =
          Enum.find(state.pending, fn {_port, launch} -> launch.owner_monitor_ref == ref end) ->
        {:pending, elem(pending, 0)}

      active = Enum.find(state.active, fn {_port, job} -> job.owner_monitor_ref == ref end) ->
        {:active, elem(active, 0)}

      true ->
        nil
    end
  end

  defp choose_terminal_status(:cancelled, _requested), do: :cancelled
  defp choose_terminal_status(_current, :cancelled), do: :cancelled

  defp choose_terminal_status(current, requested)
       when current in [:completed, :failed, :execution_failure] and
              requested in [:deadline_exceeded, :output_limit_exceeded],
       do: requested

  defp choose_terminal_status(nil, requested), do: requested
  defp choose_terminal_status(current, _requested), do: current

  defp cleanup_pending_status(:cancelled), do: :cancelling

  defp cleanup_pending_status(status) when status in [:deadline_exceeded, :output_limit_exceeded],
    do: status

  defp cleanup_pending_status(_status), do: :settling

  defp mark_port_closed(port, state) do
    job = Map.fetch!(state.active, port)

    if job.port_closed? do
      state
    else
      # A PTY port close notification can arrive before its broker exit status.
      delay = if job.transport in [:pty, :pipe_broker], do: state.cleanup_timeout, else: 25
      settle_timer = Process.send_after(self(), {:settle_exit, port}, delay)
      updated = %{job | port_closed?: true, settle_timer: settle_timer}
      %{state | active: Map.put(state.active, port, updated)}
    end
  end

  defp call_timeout(:infinity), do: :infinity
  defp call_timeout(limit), do: limit + 1_000

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(timer), do: Process.cancel_timer(timer)

  defp demonitor_cleanup(nil), do: :ok

  defp demonitor_cleanup(ref) do
    Process.demonitor(ref, [:flush])
    :ok
  end

  defp active_cleanup_by_ref(state, ref) do
    Enum.find(state.active, fn {_port, job} -> job.cleanup_task_ref == ref end)
  end

  defp evidence_cleanup_by_ref(state, ref) do
    Enum.find(state.cleanup_evidence, fn {_session_id, evidence} ->
      evidence.cleanup_task_ref == ref
    end)
  end

  defp normalize_cleanup_result(:ok), do: :ok
  defp normalize_cleanup_result({:error, %Error{} = error}), do: {:error, error}

  defp normalize_cleanup_result(other) do
    {:error,
     Error.new(:resource_conflict, "local command cleanup returned an invalid result",
       details: %{result: inspect(other)}
     )}
  end

  defp parse_handshake(line, nonce) do
    case String.split(IO.iodata_to_binary(line), " ", parts: 3) do
      [@handshake_prefix, ^nonce, pid_text] ->
        case Integer.parse(String.trim(pid_text)) do
          {pid, ""} when pid > 0 -> {:ok, pid}
          _other -> :error
        end

      _other ->
        :error
    end
  end

  defp validate_process_identity(pid, launcher_pid, paths) do
    with {:ok, %{parent: ^launcher_pid, group: ^pid, session: ^pid}} <-
           Platform.identity(pid, paths) do
      :ok
    else
      _other -> :error
    end
  end

  defp acknowledgement(nonce, pid) do
    "#{@handshake_prefix} ACK #{nonce} #{pid}\n"
  end

  defp remaining_deadline(%{request: %{deadline_limit: :infinity}}), do: {:ok, :infinity}

  defp remaining_deadline(pending) do
    elapsed = System.monotonic_time(:millisecond) - pending.started_at
    remaining = pending.request.deadline_limit - elapsed

    if remaining > 0 do
      {:ok, remaining}
    else
      {:error, Error.new(:timeout, "local command deadline elapsed during startup")}
    end
  end

  defp nonce do
    make_ref()
    |> :erlang.term_to_binary()
    |> Base.url_encode64(padding: false)
  end

  defp launch_environment(requested, inheritance) do
    requested_keys = Map.keys(requested)

    removed =
      case inheritance do
        :all -> []
        false -> removed_environment(requested_keys)
        names -> removed_environment(names ++ requested_keys)
      end

    allowed =
      Enum.map(requested, fn {key, value} ->
        {String.to_charlist(key), String.to_charlist(value)}
      end)

    removed ++ allowed
  end

  defp removed_environment(allowed_names) do
    allowed = MapSet.new(allowed_names)

    System.get_env()
    |> Map.keys()
    |> Enum.reject(&MapSet.member?(allowed, &1))
    |> Enum.map(&{String.to_charlist(&1), false})
  end

  defp reconcile_process_group(owner, port, token, process_group_id, paths) do
    send(owner, {:cleanup_phase, port, token, :initial_probe})

    case Platform.group_exists?(process_group_id, paths) do
      {:ok, false} ->
        :ok

      {:ok, true} ->
        send(owner, {:termination_requested, port, token})
        send(owner, {:cleanup_phase, port, token, :term_signal})
        terminate = Platform.signal(process_group_id, "-TERM", paths)
        send(owner, {:cleanup_phase, port, token, :term_probe})

        case wait_for_group_absence(process_group_id, @term_grace_ms, paths) do
          :ok ->
            :ok

          {:error, :still_running} ->
            send(owner, {:cleanup_phase, port, token, :kill_signal})
            kill = Platform.signal(process_group_id, "-KILL", paths)
            send(owner, {:cleanup_phase, port, token, :kill_probe})

            case wait_for_group_absence(process_group_id, @kill_grace_ms, paths) do
              :ok -> :ok
              {:error, reason} -> cleanup_error(process_group_id, terminate, kill, reason)
            end

          {:error, reason} ->
            cleanup_error(process_group_id, terminate, nil, reason)
        end

      {:error, reason} ->
        cleanup_error(process_group_id, nil, nil, reason)
    end
  end

  defp wait_for_group_absence(process_group_id, limit_ms, paths) do
    deadline = System.monotonic_time(:millisecond) + limit_ms
    wait_for_group_absence_until(process_group_id, deadline, paths)
  end

  defp wait_for_group_absence_until(process_group_id, deadline, paths) do
    case Platform.group_exists?(process_group_id, paths) do
      {:ok, false} ->
        :ok

      {:ok, true} ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error, :still_running}
        else
          Process.sleep(@cleanup_poll_ms)
          wait_for_group_absence_until(process_group_id, deadline, paths)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp cleanup_progress do
    now = System.monotonic_time(:millisecond)
    %{phase: :scheduled, started_at: now, phase_started_at: now}
  end

  defp cleanup_timeout_details(entry, timeout) do
    now = System.monotonic_time(:millisecond)
    progress = entry.cleanup_progress

    %{
      process_group_id: entry.process_group_id,
      cleanup_timeout_ms: timeout,
      phase: progress.phase,
      elapsed_ms: max(0, now - progress.started_at),
      phase_elapsed_ms: max(0, now - progress.phase_started_at)
    }
  end

  defp cleanup_error(process_group_id, terminate, kill, probe_error) do
    details = %{
      process_group_id: process_group_id,
      terminate: inspect(terminate),
      kill: inspect(kill),
      probe_error: inspect(probe_error)
    }

    {:error,
     Error.new(
       :resource_conflict,
       "local command process group cleanup could not be confirmed",
       details: details
     )}
  end

  defp bounded_timeout(opts, key, default, maximum) do
    case Keyword.get(opts, key, default) do
      timeout when is_integer(timeout) and timeout > 0 and timeout <= maximum ->
        {:ok, timeout}

      _other ->
        {:error,
         Error.new(:validation, "#{key} must be a finite positive timeout",
           details: %{maximum: maximum}
         )}
    end
  end

  # Live obligations are never evicted. Only explicitly consumed confirmation
  # receipts enter the recent cache; the scalar floor fences expired identities
  # without keeping an expired-ID tombstone collection. Existing reservations
  # are looked up first, so out-of-order acknowledgement cannot revoke them.
  defp admit_session(state, %{session_id: id} = invocation) when is_integer(id) and id > 0 do
    case session_identity(state, invocation) do
      {:ok, %{status: :reserved}} ->
        {:ok, state}

      {:ok, _} ->
        {:error, Error.new(:cancelled, "command session no longer accepts launch")}

      {:error, %Error{details: %{receipt: :expired}}} ->
        {:error, Error.new(:cancelled, "command session identity has expired")}

      {:error, %Error{class: :not_found}} ->
        if map_size(state.session_obligations) < state.session_capacity do
          receipt = %{
            owner_run_id: invocation.owner_run_id,
            incarnation: Map.get(invocation, :incarnation, 1),
            status: :reserved
          }

          {:ok, %{state | session_obligations: Map.put(state.session_obligations, id, receipt)}}
        else
          {:error,
           Error.new(:overloaded, "local command unresolved session capacity reached",
             details: %{launch_status: :never_started, reservation: :not_created}
           )}
        end

      {:error, error} ->
        {:error, error}
    end
  end

  defp admit_session(state, %{session_id: nil}), do: {:ok, state}

  defp admit_session(state, invocation) when not is_map_key(invocation, :session_id),
    do: {:ok, state}

  defp admit_session(_state, _invocation),
    do: {:error, Error.new(:validation, "command session must be positive")}

  defp session_identity(state, %{session_id: id, owner_run_id: owner} = invocation) do
    case Map.get(state.session_obligations, id) || Map.get(state.released_sessions, id) do
      %{owner_run_id: actual, incarnation: incarnation} = receipt ->
        cond do
          owner != actual ->
            {:error, Error.new(:forbidden, "command session owner does not match")}

          Map.get(invocation, :incarnation, 1) != incarnation ->
            {:error, Error.new(:resource_conflict, "stale command session incarnation")}

          true ->
            {:ok, receipt}
        end

      nil ->
        if is_integer(id) and id <= state.expired_session_floor,
          do:
            {:error,
             Error.new(:unknown_outcome, "command release receipt is unavailable or expired",
               details: %{receipt: :expired}
             )},
          else: {:error, Error.new(:not_found, "command session identity is unknown")}
    end
  end

  defp session_identity(_state, _invocation),
    do: {:error, Error.new(:validation, "command session identity is required")}

  defp fence_refusal(state, %{session_id: id}, %Error{
         details: %{launch_status: :never_started, reservation: :not_created}
       }),
       do: %{state | expired_session_floor: max(state.expired_session_floor, id)}

  defp fence_refusal(state, _invocation, _error), do: state

  # Authenticate bounded, stateless refusal evidence with a per-server key. The
  # proof binds the exact session/owner/incarnation and error, survives receipt
  # acknowledgement, and cannot be inferred from missing jobs or copied metadata.
  defp refusal_error(state, invocation, error, opts \\ []) do
    if Map.get(error.details, :launch_status) == :never_started or opts != [] do
      error = %{error | details: Map.merge(error.details, Map.new(opts))}
      error = %{error | details: Map.put(error.details, :launch_status, :never_started)}
      %{error | cause: {:local_command_refusal, refusal_proof(state, invocation, error)}}
    else
      error
    end
  end

  defp refusal_proof(state, invocation, error) do
    identity = {
      Map.get(invocation, :session_id),
      Map.get(invocation, :owner_run_id),
      Map.get(invocation, :incarnation, 1)
    }

    command =
      Map.take(invocation, [:executable, :arguments, :workspace, :environment, :tty, :terminal])

    :crypto.mac(
      :hmac,
      :sha256,
      state.refusal_key,
      :erlang.term_to_binary({identity, command, error})
    )
  end

  defp ensure_cancellation_identity(state, invocation) do
    case session_identity(state, invocation) do
      {:ok, _} ->
        {:ok, state}

      {:error, %Error{class: :not_found}} ->
        case admit_session(state, invocation) do
          {:ok, next} -> {:ok, session_status(next, invocation, :fenced_unknown)}
          error -> error
        end

      {:error, error} ->
        {:error, error}
    end
  end

  defp session_status(state, %{session_id: id}, status) when is_integer(id) do
    case Map.get(state.session_obligations, id) do
      nil ->
        state

      receipt ->
        %{
          state
          | session_obligations:
              Map.put(state.session_obligations, id, %{receipt | status: status})
        }
    end
  end

  defp session_status(state, _invocation, _status), do: state

  defp retire_receipt(state, id, receipt) do
    if Map.has_key?(state.released_sessions, id) do
      state
    else
      receipts = Map.put(state.released_sessions, id, receipt)
      order = :queue.in(id, state.released_order)

      {receipts, order, floor} =
        if map_size(receipts) > state.receipt_capacity do
          {{:value, expired}, order} = :queue.out(order)
          {Map.delete(receipts, expired), order, max(state.expired_session_floor, expired)}
        else
          {receipts, order, state.expired_session_floor}
        end

      %{
        state
        | session_obligations: Map.delete(state.session_obligations, id),
          released_sessions: receipts,
          released_order: order,
          expired_session_floor: floor
      }
    end
  end

  defp runtime_options(opts) do
    with {:ok, cleanup_timeout} <-
           bounded_timeout(
             opts,
             :cleanup_timeout,
             @default_cleanup_timeout_ms,
             @max_cleanup_timeout_ms
           ),
         {:ok, shutdown_timeout} <-
           bounded_timeout(
             opts,
             :shutdown_timeout,
             @default_shutdown_timeout_ms,
             @max_shutdown_timeout_ms
           ),
         {:ok, completion_retention} <- completion_retention(opts),
         {:ok, inheritance} <- environment_inheritance(opts),
         {:ok, paths} <- bootstrap_paths(opts),
         {:ok, pty} <- Pty.options(opts),
         {:ok, cleanup_reconciler} <- cleanup_reconciler(opts, paths),
         {:ok, shutdown_signaler} <- shutdown_signaler(opts, paths),
         {:ok, receipt_capacity} <- capacity(opts, :receipt_capacity, @default_receipt_capacity),
         {:ok, session_capacity} <- capacity(opts, :session_capacity, @default_session_capacity) do
      {:ok,
       %{
         cleanup_timeout: cleanup_timeout,
         shutdown_timeout: shutdown_timeout,
         completion_retention: completion_retention,
         inherit_environment: inheritance,
         bootstrap_paths: paths,
         pty: pty,
         pipe_stdin: Keyword.get(opts, :pipe_stdin, false),
         pty_enabled: Keyword.get(opts, :pty, false),
         cleanup_reconciler: cleanup_reconciler,
         shutdown_signaler: shutdown_signaler,
         receipt_capacity: receipt_capacity,
         session_capacity: session_capacity
       }}
    end
  end

  defp environment_inheritance(opts) do
    inheritance = Keyword.get(opts, :inherit_environment, :all)

    valid? =
      inheritance in [:all, false] or
        (is_list(inheritance) and
           Enum.all?(inheritance, fn name ->
             is_binary(name) and name != "" and not String.contains?(name, ["=", <<0>>])
           end))

    if valid?,
      do: {:ok, inheritance},
      else:
        {:error,
         Error.new(:validation, "inherit_environment must be :all, false, or variable names")}
  end

  defp capacity(opts, key, default) do
    case Keyword.get(opts, key, default) do
      n when is_integer(n) and n > 0 -> {:ok, n}
      _ -> {:error, Error.new(:validation, "#{key} must be finite and positive")}
    end
  end

  defp completion_retention(opts) do
    case Keyword.get(opts, :completion_retention, @completion_retention_ms) do
      timeout when is_integer(timeout) and timeout >= 0 -> {:ok, timeout}
      _other -> {:error, Error.new(:validation, "completion_retention must be finite")}
    end
  end

  defp cleanup_reconciler(opts, paths) do
    default = &reconcile_process_group(&1, &2, &3, &4, paths)

    case Keyword.get(opts, :cleanup_reconciler, default) do
      reconciler when is_function(reconciler, 4) -> {:ok, reconciler}
      _other -> {:error, Error.new(:validation, "cleanup_reconciler must be a function")}
    end
  end

  defp shutdown_signaler(opts, paths) do
    default = &Platform.signal(&1, &2, paths)

    case Keyword.get(opts, :shutdown_signaler, default) do
      signaler when is_function(signaler, 2) -> {:ok, signaler}
      _other -> {:error, Error.new(:validation, "shutdown_signaler must be a function")}
    end
  end

  defp stop_cleanup_tasks(cleanup_supervisor) do
    if Process.alive?(cleanup_supervisor) do
      cleanup_supervisor
      |> Task.Supervisor.children()
      |> Enum.each(&Process.exit(&1, :kill))
    end
  end

  defp shutdown_signal(process_group_id, signaler, paths) do
    case Platform.group_exists?(process_group_id, paths) do
      {:ok, false} ->
        :ok

      {:ok, true} ->
        signal_existing_group(process_group_id, signaler, paths)

      {:error, reason} ->
        Logger.error("local command shutdown group probe failed",
          process_group_id: process_group_id,
          reason: inspect(reason)
        )
    end
  end

  defp signal_existing_group(process_group_id, signaler, paths) do
    case safe_shutdown_signal(signaler, process_group_id, "-KILL") do
      {_output, 0} ->
        :ok

      result ->
        case Platform.group_exists?(process_group_id, paths) do
          {:ok, false} ->
            :ok

          probe_result ->
            Logger.error("local command shutdown signal failed",
              process_group_id: process_group_id,
              result: inspect(result),
              probe: inspect(probe_result)
            )
        end
    end
  end

  defp safe_shutdown_signal(signaler, process_group_id, signal) do
    signaler.(process_group_id, signal)
  rescue
    error -> {:error, Exception.message(error)}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp reconcile_shutdown(group_ids, pending_pids, limit_ms, paths) do
    deadline = System.monotonic_time(:millisecond) + limit_ms
    reconcile_shutdown_until(group_ids, pending_pids, deadline, paths)
  end

  defp reconcile_shutdown_until(group_ids, pending_pids, deadline, paths) do
    remaining_groups = Enum.filter(group_ids, &group_present_or_uncertain?(&1, paths))
    remaining_pending = Enum.filter(pending_pids, &Platform.present_or_uncertain?(&1, paths))

    cond do
      remaining_groups == [] and remaining_pending == [] ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        Logger.error("local command shutdown cleanup could not be confirmed",
          process_groups: remaining_groups,
          pending_launchers: remaining_pending
        )

        {:error, :cleanup_unconfirmed}

      true ->
        Process.sleep(@cleanup_poll_ms)
        reconcile_shutdown_until(remaining_groups, remaining_pending, deadline, paths)
    end
  end

  defp group_present_or_uncertain?(process_group_id, paths) do
    case Platform.group_exists?(process_group_id, paths) do
      {:ok, false} -> false
      _present_or_error -> true
    end
  end

  defp stop_cleanup_supervisor(cleanup_supervisor, timeout) do
    if Process.alive?(cleanup_supervisor) do
      Supervisor.stop(cleanup_supervisor, :shutdown, timeout)
    end
  catch
    :exit, reason ->
      Logger.error("local command cleanup supervisor did not stop", reason: inspect(reason))
      :ok
  end

  defp close_port(port) do
    if Port.info(port) != nil do
      Port.close(port)
    end

    :ok
  catch
    :error, :badarg -> :ok
  end

  defp active_workspace?(state, workspace) do
    MapSet.member?(state.workspaces, workspace)
  end

  defp server(command), do: Map.get(command, :server) || __MODULE__

  defp bootstrap_paths(opts) do
    case :os.type() do
      {:unix, :linux} ->
        with true <- File.dir?("/proc/self"),
             {:ok, setsid} <- bootstrap_path(opts, :setsid_path, "setsid"),
             {:ok, sh} <- bootstrap_path(opts, :sh_path, "sh"),
             {:ok, kill} <- bootstrap_path(opts, :kill_path, "kill") do
          {:ok, %{setsid: setsid, sh: sh, kill: kill, launch_args: ["--fork", "--wait"]}}
        else
          false ->
            {:error, Error.new(:unsupported_capability, "Linux LocalCommand requires /proc")}

          error ->
            error
        end

      {:unix, :darwin} ->
        helper =
          Application.app_dir(
            :backplane_agent_runtime,
            "priv/bin/backplane-local-command-session"
          )

        opts = Keyword.put_new(opts, :session_helper_path, helper)

        with {:ok, helper} <- bootstrap_path(opts, :session_helper_path, ""),
             :ok <- Platform.capability(helper),
             {:ok, sh} <- bootstrap_path(opts, :sh_path, "sh") do
          {:ok, %{setsid: helper, sh: sh, session_helper: helper, launch_args: ["--run"]}}
        else
          _ ->
            {:error,
             Error.new(
               :unsupported_capability,
               "macOS LocalCommand requires its native helper; run mix backplane.command.build"
             )}
        end

      _ ->
        {:error, Error.new(:unsupported_capability, "LocalCommand requires Linux or macOS")}
    end
  end

  defp bootstrap_path(opts, key, name) do
    path =
      if Keyword.has_key?(opts, key),
        do: Keyword.fetch!(opts, key),
        else: System.find_executable(name)

    with true <- is_binary(path) and String.valid?(path) and not String.contains?(path, <<0>>),
         true <- Path.type(path) == :absolute,
         {:ok, %{type: :regular, mode: mode}} <- File.stat(path),
         true <- Bitwise.band(mode, 0o111) != 0 do
      {:ok, path}
    else
      _ ->
        {:error,
         Error.new(:validation, "#{key} must identify an absolute executable regular file",
           details: %{option: key}
         )}
    end
  end
end
