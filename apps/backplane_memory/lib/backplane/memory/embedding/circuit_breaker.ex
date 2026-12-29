defmodule Backplane.Memory.Embedding.CircuitBreaker do
  @moduledoc """
  Node-local breaker shared by search and backfill. The supervisor owns the
  state, never the short-lived worker making a request. A changed model or
  output policy gets a fresh circuit. Only one recovery probe runs at a time.
  """
  use GenServer

  alias Backplane.Memory.Embedding.Profile

  @max_failures 5
  @half_open_after_ms 30_000
  @close_after_successes 2

  defstruct [:key, :opened_at, :probe, mode: :closed, failures: 0, successes: 0]

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  def state(profile \\ Profile.current()), do: GenServer.call(__MODULE__, {:state, key(profile)})
  def reset, do: GenServer.call(__MODULE__, :reset)

  def allow_request?(profile \\ Profile.current()) do
    GenServer.call(__MODULE__, {:allow, key(profile)})
  end

  def record_success(profile \\ Profile.current()),
    do: GenServer.call(__MODULE__, {:result, key(profile), :ok})

  def record_failure(profile \\ Profile.current()),
    do: GenServer.call(__MODULE__, {:result, key(profile), :error})

  @doc "Run one model call, excluding local input and stale-selection errors from provider failures."
  def embed(profile, texts, mode) do
    if allow_request?(profile) do
      profile |> perform(texts, mode) |> tap(&record_result(profile, &1))
    else
      {:error, :circuit_open}
    end
  end

  defp perform(profile, texts, mode) do
    Profile.embed(profile, texts, mode)
  catch
    kind, reason ->
      record_failure(profile)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp record_result(profile, {:ok, _}), do: record_success(profile)

  defp record_result(profile, {:error, error})
       when error in [:embedding_model_changed, :invalid_embedding_input],
       do: GenServer.call(__MODULE__, {:result, key(profile), :skip})

  defp record_result(profile, {:error, _}), do: record_failure(profile)

  defp key(nil), do: :unconfigured
  defp key(profile), do: {profile.key, profile.override}

  @impl true
  def init(_), do: {:ok, %__MODULE__{}}

  @impl true
  def handle_call(:reset, _from, state) do
    release_probe(state)
    {:reply, :ok, %__MODULE__{}}
  end

  def handle_call({:state, key}, _from, state) do
    state = advance(state)
    {:reply, if(state.key == key, do: state.mode, else: :closed), state}
  end

  def handle_call({:allow, key}, {pid, _}, state) do
    state = if state.key == key, do: advance(state), else: fresh(state, key)

    case state do
      %{mode: :closed} ->
        {:reply, true, state}

      %{mode: :half_open, probe: nil} ->
        {:reply, true, %{state | probe: {pid, Process.monitor(pid)}}}

      _ ->
        {:reply, false, state}
    end
  end

  def handle_call({:result, key, result}, {pid, _}, state) do
    # A late result from another model or a request admitted before opening
    # cannot close the current circuit or consume a recovery probe.
    state = if is_nil(state.key), do: %{state | key: key}, else: state

    state =
      case state do
        %{key: ^key, mode: :closed} ->
          outcome(state, result)

        %{key: ^key, mode: :half_open, probe: {^pid, _}} ->
          state |> release_probe() |> outcome(result)

        _ ->
          state
      end

    {:reply, :ok, state}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, _reason}, %{probe: {pid, ref}} = state),
    do: {:noreply, %{state | probe: nil}}

  defp fresh(state, key) do
    release_probe(state)
    %__MODULE__{key: key}
  end

  defp release_probe(%{probe: nil} = state), do: state

  defp release_probe(%{probe: {_, ref}} = state) do
    Process.demonitor(ref, [:flush])
    %{state | probe: nil}
  end

  defp advance(%{mode: :open, opened_at: since} = state) do
    if System.monotonic_time(:millisecond) - since >= @half_open_after_ms,
      do: %{state | mode: :half_open},
      else: state
  end

  defp advance(state), do: state

  defp outcome(state, :skip), do: state

  defp outcome(%{mode: :half_open, successes: n} = state, :ok)
       when n + 1 < @close_after_successes,
       do: %{state | successes: n + 1}

  defp outcome(state, :ok), do: fresh(state, state.key)

  defp outcome(%{mode: :closed, failures: n} = state, :error) when n + 1 < @max_failures,
    do: %{state | failures: n + 1}

  defp outcome(state, :error),
    do: %{state | mode: :open, opened_at: System.monotonic_time(:millisecond), successes: 0}
end
