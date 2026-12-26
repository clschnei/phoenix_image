defmodule PhoenixImage.Coalescer do
  @moduledoc """
  Coalesces concurrent identical image optimizations per BEAM node.

  When multiple callers request the same authorized `PhoenixImage.CacheKey`
  at the same time, the first caller becomes the leader and runs the
  optimization through the node's admission controller. Additional callers
  wait for the leader's result instead of acquiring extra admission permits
  or issuing duplicate upstream fetches.

  Waiting is bounded by the configured queue capacity (`:max_waiters`) and
  deadline (`:wait_timeout`). When a follower exits or times out, only that
  follower is removed; the leader and other waiters continue unaffected. If
  the leader crashes or exits before completing, the next live waiter is
  promoted to run a fresh attempt, or the key is reclaimed if no waiters
  remain. If the leader raises, throws, or exits explicitly, waiting
  followers receive `{:error, :unavailable}`, the key is reclaimed, and the
  exception is re-raised in the leader.

  Coalescing applies in memory even when response caching is disabled. It
  never retains results after a flight completes.
  """

  use GenServer

  @default_max_waiters 20
  @default_wait_timeout 5_000
  @max_timer_ms 2_147_483_647

  defstruct max_waiters: @default_max_waiters,
            wait_timeout: @default_wait_timeout,
            flights: %{},
            monitors: %{}

  @type option ::
          {:name, GenServer.name()}
          | {:max_waiters, non_neg_integer()}
          | {:wait_timeout, pos_integer()}

  @type key :: String.t()

  @doc """
  Starts the coalescer process.

  Options:

  - `:name` - registered server name (default: `#{inspect(__MODULE__)}`)
  - `:max_waiters` - maximum waiting followers per in-flight key
    (default: `#{@default_max_waiters}`)
  - `:wait_timeout` - maximum wait time in milliseconds for a follower
    (default: `#{@default_wait_timeout}`)
  """
  @spec start_link([option()] | map()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    opts = if is_map(opts), do: Map.to_list(opts), else: opts
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, Keyword.delete(opts, :name), name: name)
  end

  @doc """
  Runs `fun` under `key`, sharing its result with concurrent callers for the
  same key.

  The leader executes `fun` directly in its own process so admission
  ownership, `$callers` chains, and exception propagation remain intact.
  """
  @spec run(key(), (-> result), GenServer.server()) ::
          result | {:error, :busy | :queue_timeout | :unavailable}
        when result: any()
  def run(key, fun, server \\ __MODULE__) when is_binary(key) and is_function(fun, 0) do
    entered_at = now()

    case join(server, key, entered_at) do
      {:leader, token} ->
        execute_as_leader(server, key, token, fun)

      {:error, reason} = error ->
        emit_telemetry(:follower, :rejected, reason, %{count: 1, wait_ms: now() - entered_at})
        error

      {:result, result} ->
        emit_telemetry(:follower, :shared, nil, %{count: 1, wait_ms: now() - entered_at})
        result
    end
  end

  defp join(server, key, entered_at) do
    GenServer.call(server, {:join, key, entered_at}, :infinity)
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  defp execute_as_leader(server, key, token, fun) do
    started_at = now()

    outcome =
      try do
        {:ok, fun.()}
      catch
        kind, reason ->
          {:caught, kind, reason, __STACKTRACE__}
      end

    duration_ms = now() - started_at

    case outcome do
      {:ok, result} ->
        complete(server, key, token, result)
        emit_telemetry(:leader, :completed, nil, %{count: 1, duration_ms: duration_ms})
        result

      {:caught, kind, reason, stacktrace} ->
        complete(server, key, token, {:error, :unavailable})
        emit_telemetry(:leader, :error, catch_reason(kind), %{count: 1, duration_ms: duration_ms})
        :erlang.raise(kind, reason, stacktrace)
    end
  end

  defp emit_telemetry(role, outcome, reason, measurements) do
    metadata =
      case reason do
        nil -> %{role: role, outcome: outcome}
        reason -> %{role: role, outcome: outcome, reason: reason}
      end

    :telemetry.execute([:phoenix_image, :coalesce], measurements, metadata)
  end

  defp catch_reason(:exit), do: :exit
  defp catch_reason(:throw), do: :throw
  defp catch_reason(_kind), do: :exception

  defp complete(server, key, token, result) do
    GenServer.call(server, {:complete, key, token, result}, :infinity)
  catch
    :exit, _reason -> :ok
  end

  @impl true
  def init(opts) do
    max_waiters = Keyword.get(opts, :max_waiters, @default_max_waiters)
    wait_timeout = Keyword.get(opts, :wait_timeout, @default_wait_timeout)

    cond do
      not (is_integer(max_waiters) and max_waiters >= 0) ->
        {:stop, "PhoenixImage.Coalescer :max_waiters must be a non-negative integer"}

      not (is_integer(wait_timeout) and wait_timeout >= 1) ->
        {:stop, "PhoenixImage.Coalescer :wait_timeout must be a positive integer"}

      true ->
        {:ok, %__MODULE__{max_waiters: max_waiters, wait_timeout: wait_timeout}}
    end
  end

  @impl true
  def handle_call({:join, key, entered_at}, {caller, _tag} = from, state) do
    deadline = entered_at + state.wait_timeout

    cond do
      not Process.alive?(caller) ->
        {:noreply, state}

      Map.has_key?(state.flights, key) ->
        handle_follower(key, from, deadline, state)

      true ->
        token = make_ref()
        leader_ref = Process.monitor(caller)

        flight = %{
          token: token,
          leader: caller,
          leader_ref: leader_ref,
          waiters: []
        }

        state = %{
          state
          | flights: Map.put(state.flights, key, flight),
            monitors: Map.put(state.monitors, leader_ref, {:leader, key})
        }

        {:reply, {:leader, token}, state}
    end
  end

  def handle_call({:complete, key, token, result}, _from, state) do
    case Map.get(state.flights, key) do
      %{token: ^token} = flight ->
        state = finish_flight(key, flight, result, state)
        {:reply, :ok, state}

      _ ->
        {:reply, :ok, state}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, _monitors} ->
        {:noreply, state}

      {{:leader, key}, monitors} ->
        state = %{state | monitors: monitors}
        {:noreply, handle_leader_down(key, ref, state)}

      {{:waiter, key}, monitors} ->
        state = %{state | monitors: monitors}
        {:noreply, drop_waiter(key, ref, state)}
    end
  end

  def handle_info({:timeout, timer, {key, ref}}, state) do
    case Map.get(state.flights, key) do
      nil ->
        {:noreply, state}

      flight ->
        {:noreply, handle_waiter_timeout(key, flight, ref, timer, state)}
    end
  end

  @impl true
  def terminate(_reason, state) do
    for {_key, flight} <- state.flights, waiter <- flight.waiters do
      Process.cancel_timer(waiter.timer)
      Process.demonitor(waiter.ref, [:flush])
      GenServer.reply(waiter.from, {:error, :unavailable})
    end

    :ok
  end

  defp handle_follower(key, {caller, _tag} = from, deadline, state) do
    {flight, state} = prune_waiters(key, state)

    cond do
      deadline <= now() ->
        {:reply, {:error, :queue_timeout}, state}

      length(flight.waiters) >= state.max_waiters ->
        {:reply, {:error, :busy}, state}

      true ->
        ref = Process.monitor(caller)
        timer = start_timer(key, ref, deadline)
        waiter = %{ref: ref, from: from, deadline: deadline, timer: timer}
        flight = %{flight | waiters: flight.waiters ++ [waiter]}

        state = %{
          state
          | flights: Map.put(state.flights, key, flight),
            monitors: Map.put(state.monitors, ref, {:waiter, key})
        }

        {:noreply, state}
    end
  end

  defp finish_flight(key, flight, result, state) do
    Process.demonitor(flight.leader_ref, [:flush])
    monitors = Map.delete(state.monitors, flight.leader_ref)

    monitors =
      Enum.reduce(flight.waiters, monitors, fn waiter, acc ->
        Process.cancel_timer(waiter.timer)
        Process.demonitor(waiter.ref, [:flush])
        GenServer.reply(waiter.from, {:result, result})
        Map.delete(acc, waiter.ref)
      end)

    %{state | flights: Map.delete(state.flights, key), monitors: monitors}
  end

  defp handle_leader_down(key, ref, state) do
    case Map.get(state.flights, key) do
      %{leader_ref: ^ref} ->
        {flight, state} = prune_waiters(key, state)
        promote_next_waiter(key, flight, state)

      _ ->
        state
    end
  end

  defp promote_next_waiter(key, %{waiters: []}, state) do
    %{state | flights: Map.delete(state.flights, key)}
  end

  defp promote_next_waiter(key, %{waiters: [waiter | rest]}, state) do
    {caller, _tag} = waiter.from

    if waiter.deadline <= now() do
      Process.cancel_timer(waiter.timer)
      Process.demonitor(waiter.ref, [:flush])
      GenServer.reply(waiter.from, {:error, :queue_timeout})

      state = %{state | monitors: Map.delete(state.monitors, waiter.ref)}
      promote_next_waiter(key, %{waiters: rest}, state)
    else
      Process.cancel_timer(waiter.timer)
      token = make_ref()

      flight = %{
        token: token,
        leader: caller,
        leader_ref: waiter.ref,
        waiters: rest
      }

      GenServer.reply(waiter.from, {:leader, token})

      %{
        state
        | flights: Map.put(state.flights, key, flight),
          monitors: Map.put(state.monitors, waiter.ref, {:leader, key})
      }
    end
  end

  defp drop_waiter(key, ref, state) do
    case Map.get(state.flights, key) do
      nil ->
        state

      flight ->
        waiters =
          Enum.reject(flight.waiters, fn
            %{ref: ^ref, timer: timer} ->
              Process.cancel_timer(timer)
              true

            _ ->
              false
          end)

        %{state | flights: Map.put(state.flights, key, %{flight | waiters: waiters})}
    end
  end

  defp handle_waiter_timeout(key, flight, ref, timer, state) do
    {remaining, state} =
      Enum.reduce(flight.waiters, {[], state}, fn
        %{ref: ^ref, timer: ^timer} = waiter, {acc, s} ->
          cond do
            waiter.deadline <= now() ->
              Process.demonitor(ref, [:flush])
              GenServer.reply(waiter.from, {:error, :queue_timeout})
              {acc, %{s | monitors: Map.delete(s.monitors, ref)}}

            not Process.alive?(elem(waiter.from, 0)) ->
              Process.demonitor(ref, [:flush])
              {acc, %{s | monitors: Map.delete(s.monitors, ref)}}

            true ->
              new_timer = start_timer(key, ref, waiter.deadline)
              {[%{waiter | timer: new_timer} | acc], s}
          end

        waiter, {acc, s} ->
          {[waiter | acc], s}
      end)

    flight = %{flight | waiters: Enum.reverse(remaining)}
    %{state | flights: Map.put(state.flights, key, flight)}
  end

  defp prune_waiters(key, state) do
    flight = Map.fetch!(state.flights, key)

    {kept, monitors} =
      Enum.reduce(flight.waiters, {[], state.monitors}, fn waiter, {acc, mons} ->
        {caller, _tag} = waiter.from

        cond do
          waiter.deadline <= now() ->
            Process.cancel_timer(waiter.timer)
            Process.demonitor(waiter.ref, [:flush])
            GenServer.reply(waiter.from, {:error, :queue_timeout})
            {acc, Map.delete(mons, waiter.ref)}

          not Process.alive?(caller) ->
            Process.cancel_timer(waiter.timer)
            Process.demonitor(waiter.ref, [:flush])
            {acc, Map.delete(mons, waiter.ref)}

          true ->
            {[waiter | acc], mons}
        end
      end)

    updated = %{flight | waiters: Enum.reverse(kept)}
    {updated, %{state | flights: Map.put(state.flights, key, updated), monitors: monitors}}
  end

  defp start_timer(key, ref, deadline) do
    delay = deadline - now()
    :erlang.start_timer(min(max(delay, 0), @max_timer_ms), self(), {key, ref})
  end

  defp now, do: System.monotonic_time(:millisecond)
end
