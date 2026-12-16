defmodule PhoenixImage.Admission do
  @moduledoc false
  use GenServer, shutdown: :infinity

  @job_error_reasons [
    :unavailable,
    :not_found,
    :fetch_timeout,
    :fetch_failed,
    :invalid_image,
    :encoder_unavailable,
    :processing_failed
  ]

  defstruct [:max_concurrent_jobs, :max_queued_jobs, :queue_timeout, jobs: %{}, waiting: []]

  def start_link(settings) do
    GenServer.start_link(__MODULE__, settings, name: __MODULE__)
  end

  def run(job) do
    case request(job) do
      {:raised, kind, reason, stacktrace} -> :erlang.raise(kind, reason, stacktrace)
      result -> result
    end
  end

  defp request(job) do
    entered_at = now()

    # Task.Supervisor sees the controller as the caller. Preserve the optimizer
    # caller chain for process ownership lookups such as Req.Test's private stubs.
    callers = [self() | Process.get(:"$callers", [])]

    run_job = fn ->
      Process.put(:"$callers", callers)
      job.()
    end

    # The server decides whether the request expired or owns a permit. A call
    # timeout would let the caller abandon a still-admissible request.
    GenServer.call(__MODULE__, {:run, run_job, entered_at}, :infinity)
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  @impl true
  def init(settings) do
    Process.flag(:trap_exit, true)
    {:ok, struct!(__MODULE__, settings)}
  end

  @impl true
  def handle_call({:run, job, entered_at}, {owner, _tag} = from, state) do
    state = advance(state)
    deadline = entered_at + state.queue_timeout

    cond do
      deadline <= now() ->
        emit_rejection(:queue_timeout)
        {:reply, {:error, :queue_timeout}, state}

      not Process.alive?(owner) ->
        {:noreply, state}

      map_size(state.jobs) < state.max_concurrent_jobs ->
        {:noreply, start_job(Process.monitor(owner), from, job, entered_at, state)}

      length(state.waiting) >= state.max_queued_jobs ->
        emit_rejection(:busy)
        {:reply, {:error, :busy}, state}

      true ->
        permit = Process.monitor(owner)
        waiter = {permit, from, job, deadline, start_timer(permit, deadline)}
        {:noreply, %{state | waiting: state.waiting ++ [waiter]}}
    end
  end

  defp start_job(permit, {owner, _tag} = from, job, entered_at, state) do
    controller = self()
    wait_ms = now() - entered_at

    {:ok, worker} =
      Task.Supervisor.start_child(
        PhoenixImage.Jobs,
        fn ->
          receive do
            ^permit ->
              if Process.alive?(owner) do
                started_at = now()
                result = execute(job)
                send(controller, {:finished, permit, result, now() - started_at})
              end
          end
        end,
        shutdown: :brutal_kill
      )

    worker_ref = :erlang.monitor(:process, worker, [{:tag, {:worker_down, permit}}])
    emit(:admit, %{wait_ms: wait_ms, estimated_bytes: 0})
    send(worker, permit)
    %{state | jobs: Map.put(state.jobs, permit, {from, worker, worker_ref})}
  end

  @impl true
  def handle_info({:finished, permit, result, duration_ms}, state) do
    {:noreply, finish(permit, result, duration_ms, state)}
  end

  def handle_info(
        {{:worker_down, permit}, ref, :process, worker, reason},
        state
      ) do
    case state.jobs do
      %{^permit => {_from, ^worker, ^ref}} ->
        {:noreply, finish(permit, worker_error(reason), nil, state)}

      %{} ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, permit, :process, owner, _reason}, state) do
    case state.jobs do
      %{^permit => {{^owner, _tag}, worker, _worker_ref}} ->
        # Wait for the worker's result or DOWN before reusing the slot.
        Process.exit(worker, :kill)
        {:noreply, state}

      %{} ->
        waiting =
          Enum.reject(state.waiting, fn
            {^permit, {^owner, _tag}, _job, _deadline, timer} ->
              Process.cancel_timer(timer)
              true

            _waiter ->
              false
          end)

        {:noreply, %{state | waiting: waiting}}
    end
  end

  def handle_info({:timeout, timer, permit}, state) do
    waiting =
      Enum.flat_map(state.waiting, fn
        {^permit, from, job, deadline, ^timer} = waiter ->
          if keep_waiting?(waiter) do
            [{permit, from, job, deadline, start_timer(permit, deadline)}]
          else
            []
          end

        waiter ->
          [waiter]
      end)

    {:noreply, %{state | waiting: waiting}}
  end

  @impl true
  def terminate(_reason, state) do
    # If the task supervisor is the failed child, it cannot perform its usual
    # shutdown. Drain tracked workers before this child can be restarted.
    for {_permit, {_from, worker, _worker_ref}} <- state.jobs do
      ref = Process.monitor(worker)
      Process.exit(worker, :kill)

      receive do
        {:DOWN, ^ref, :process, ^worker, _reason} -> :ok
      end
    end
  end

  # Finch's status-first HTTP/1 request uses a linked process. A checkout
  # timeout in that process reaches admission as an exit, not a Req error.
  defp worker_error(
         {%RuntimeError{}, [{NimblePool, :exit!, 3, _}, {Finch.HTTP1.Pool, :request, 6, _} | _]}
       ),
       do: {:error, :fetch_timeout}

  defp worker_error(_reason), do: {:error, :unavailable}

  defp finish(permit, result, duration_ms, state) do
    case Map.pop(state.jobs, permit) do
      {nil, _jobs} ->
        state

      {{from, _worker, worker_ref}, remaining} ->
        Process.demonitor(permit, [:flush])
        Process.demonitor(worker_ref, [:flush])
        emit_result(result, duration_ms)
        GenServer.reply(from, result)
        advance(%{state | jobs: remaining})
    end
  end

  defp advance(state) do
    # A timeout or DOWN may still be in the mailbox. Reclaim such entries before
    # checking queue capacity, including entries behind the head of the queue.
    waiting = Enum.filter(state.waiting, &keep_waiting?/1)
    admit_waiters(%{state | waiting: waiting})
  end

  defp admit_waiters(%{waiting: [waiter | rest]} = state)
       when map_size(state.jobs) < state.max_concurrent_jobs do
    {permit, from, job, deadline, timer} = waiter
    state = %{state | waiting: rest}

    if keep_waiting?(waiter) do
      Process.cancel_timer(timer)
      admit_waiters(start_job(permit, from, job, deadline - state.queue_timeout, state))
    else
      admit_waiters(state)
    end
  end

  defp admit_waiters(state), do: state

  defp keep_waiting?({permit, {owner, _tag} = from, _job, deadline, timer}) do
    cond do
      deadline <= now() ->
        Process.cancel_timer(timer)
        Process.demonitor(permit, [:flush])
        emit_rejection(:queue_timeout)
        GenServer.reply(from, {:error, :queue_timeout})
        false

      not Process.alive?(owner) ->
        Process.cancel_timer(timer)
        Process.demonitor(permit, [:flush])
        false

      true ->
        true
    end
  end

  defp start_timer(permit, deadline) do
    # Re-arm very long waits in chunks within the VM timer range.
    delay = deadline - now()
    :erlang.start_timer(min(max(delay, 0), 2_147_483_647), self(), permit)
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp emit_result({:ok, _, _, _}, duration_ms), do: emit(:complete, %{duration_ms: duration_ms})

  defp emit_result({:error, reason}, _) when reason in @job_error_reasons,
    do: emit_rejection(reason)

  defp emit_result({:error, _}, _), do: emit_rejection(:processing_failed)
  defp emit_result({:raised, _, _, _}, _), do: emit_rejection(:processing_failed)
  defp emit_result(_, _), do: :ok

  defp emit_rejection(reason), do: emit(:reject, %{count: 1}, %{reason: reason})

  defp emit(event, measurements, metadata \\ %{}) do
    :telemetry.execute(
      [:phoenix_image, event],
      measurements,
      Map.merge(metadata, %{mode: :static, stage: :pipeline})
    )
  end

  defp execute(job) do
    job.()
  catch
    kind, reason -> {:raised, kind, reason, __STACKTRACE__}
  end
end
