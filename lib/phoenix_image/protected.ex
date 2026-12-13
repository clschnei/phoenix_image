defmodule PhoenixImage.Protected do
  @moduledoc false
  use GenServer, shutdown: :infinity
  alias PhoenixImage.{Policy, Resources}

  def start_link(config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)

  def run(controller, fun) do
    callers = [self() | Process.get(:"$callers", [])]
    GenServer.call(controller, {:run, fun, callers, now()}, :infinity)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @impl true
  def init(config) do
    Process.flag(:trap_exit, true)
    if config.mode == :adaptive, do: send(self(), :tick)

    {:ok,
     %{
       config: config,
       jobs: %{},
       fetch: [],
       processing: [],
       policy: Policy.new(config),
       sample: nil,
       sampler: nil,
       completions: 0
     }}
  end

  @impl true
  def handle_call({:run, fun, callers, entered}, {owner, _} = from, state) do
    id = Process.monitor(owner)

    job = %{
      from: from,
      owner: owner,
      fun: fun,
      callers: callers,
      task: nil,
      bytes: state.config.input_limits.max_bytes,
      estimate: 0,
      result: nil
    }

    {:noreply, enqueue(state, id, job, :fetch, entered)}
  end

  def handle_call({:reserve, id, bytes, estimate, entered}, {pid, _} = reply, state) do
    case state.jobs[id] do
      %{task: %{pid: ^pid}, phase: :running, stage: :fetch, result: nil} = job ->
        cond do
          entered >= job.deadline ->
            {:noreply, reject(state, id, :fetch_timeout)}

          not is_integer(bytes) or bytes < 1 or bytes > job.bytes ->
            {:noreply, reject(state, id, :source_limit)}

          not is_integer(estimate) or estimate < 1 ->
            {:noreply, reject(state, id, :memory_limit)}

          true ->
            Process.cancel_timer(job.timer)
            job = %{job | bytes: bytes, estimate: estimate} |> Map.put(:reply, reply)
            {:noreply, enqueue(state, id, job, :processing, entered)}
        end

      _ ->
        {:reply, {:error, :unavailable}, state}
    end
  end

  # A worker owns its binary across both stages. Only sizes cross the controller.
  defp enqueue(state, id, job, stage, entered) do
    opts = state.config[stage]
    deadline = entered + opts.queue_timeout
    timer = Process.send_after(self(), {:expire, id, stage}, max(0, deadline - now()))

    job =
      Map.merge(job, %{
        phase: :waiting,
        stage: stage,
        entered: entered,
        deadline: deadline,
        timer: timer
      })

    state = put_in(state.jobs[id], job)
    state = Map.update!(state, stage, &(&1 ++ [id]))
    advance(state, {stage, id})
  end

  defp advance(state, incoming \\ nil) do
    state =
      Enum.reduce(state.fetch ++ state.processing, state, fn id, s ->
        job = s.jobs[id]

        cond do
          job.deadline <= now() -> reject(s, id, :queue_timeout)
          not Process.alive?(job.owner) -> reject(s, id, :abandoned)
          job.estimate > s.config.processing.memory_budget -> reject(s, id, :memory_limit)
          true -> s
        end
      end)

    state = state |> dispatch(:processing) |> dispatch(:fetch)

    state =
      case incoming do
        {stage, id} ->
          if length(state[stage]) > state.config[stage].max_queued do
            reject(state, id, :busy)
          else
            state
          end

        nil ->
          state
      end

    emit(
      :state,
      Map.merge(usage(state), %{
        fetch_waiting: length(state.fetch),
        processing_waiting: length(state.processing),
        target: state.policy.target
      }),
      %{}
    )

    state
  end

  defp dispatch(state, stage) do
    with [id | rest] <- state[stage],
         job = state.jobs[id],
         true <- fits?(state, job, usage(state)) do
      state = Map.put(state, stage, rest)

      if job.deadline <= now() do
        reject(state, id, :queue_timeout) |> dispatch(stage)
      else
        Process.cancel_timer(job.timer)

        emit(:admit, %{wait_ms: now() - job.entered, estimated_bytes: job.estimate}, %{
          stage: stage
        })

        job = start(job, id, state.config.input_limits)

        put_in(state.jobs[id], Map.merge(job, %{phase: :running, started: now()}))
        |> dispatch(stage)
      end
    else
      _ -> state
    end
  end

  defp usage(state) do
    Enum.reduce(
      state.jobs,
      %{fetch_active: 0, processing_active: 0, retained_bytes: 0, reserved_bytes: 0},
      fn
        {_, %{task: nil}}, acc ->
          acc

        {_, job}, acc ->
          acc = %{acc | retained_bytes: acc.retained_bytes + job.bytes}

          cond do
            job.stage == :fetch ->
              %{acc | fetch_active: acc.fetch_active + 1}

            job.phase == :waiting ->
              acc

            true ->
              %{
                acc
                | processing_active: acc.processing_active + 1,
                  reserved_bytes: acc.reserved_bytes + job.estimate
              }
          end
      end
    )
  end

  defp fits?(state, %{stage: :fetch} = job, u) do
    opts = state.config.fetch
    u.fetch_active < opts.max_concurrent and u.retained_bytes + job.bytes <= opts.retained_bytes
  end

  defp fits?(state, job, u) do
    u.processing_active < state.policy.target and
      u.reserved_bytes + job.estimate <= state.policy.budget
  end

  defp start(%{stage: :fetch, fun: fun, callers: callers} = job, id, limits) do
    controller = self()
    deadline = now() + limits.fetch_timeout
    timer = Process.send_after(self(), {:expire, id, :download}, deadline, abs: true)

    task =
      Task.Supervisor.async_nolink(
        PhoenixImage.Jobs,
        fn ->
          Process.put(:"$callers", callers)

          if now() >= deadline do
            {:error, :fetch_timeout}
          else
            fun.(limits, fn bytes, estimate ->
              GenServer.call(controller, {:reserve, id, bytes, estimate, now()}, :infinity)
            end)
          end
        end,
        shutdown: :brutal_kill
      )

    %{job | task: task, timer: timer, fun: nil, deadline: deadline}
  end

  defp start(job, _, _) do
    GenServer.reply(job.reply, :ok)
    %{job | timer: nil}
  end

  @impl true
  def handle_info({:expire, id, stage}, state) do
    case state.jobs[id] do
      %{stage: :fetch, phase: :running} when stage == :download ->
        {:noreply, reject(state, id, :fetch_timeout) |> advance()}

      _ ->
        {:noreply, advance(state)}
    end
  end

  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, 1000)

    cond do
      is_nil(state.sampler) ->
        task = Task.Supervisor.async_nolink(PhoenixImage.Jobs, &Resources.sample/0)
        {:noreply, %{state | sampler: task}}

      state.policy.last && now() - state.policy.last.at > 3000 ->
        {:noreply, adjust(state)}

      true ->
        # Do not consume completions or count a sample twice while the read is pending.
        {:noreply, state}
    end
  end

  def handle_info({ref, sample}, %{sampler: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])

    case sample do
      {:ok, values} -> emit(:resources, values, %{})
      {:error, reason} -> emit(:resources, %{}, %{reason: reason})
    end

    {:noreply, adjust(%{state | sampler: nil, sample: sample})}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{sampler: %{ref: ref}} = state),
    do: {:noreply, adjust(%{state | sampler: nil, sample: {:error, :sample_failed}})}

  def handle_info({ref, result}, state) when is_reference(ref) do
    case worker(state, ref) do
      {id, %{result: nil}} -> {:noreply, put_in(state.jobs[id].result, result)}
      _ -> {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _, _}, state) do
    cond do
      Map.has_key?(state.jobs, ref) ->
        {:noreply, reject(state, ref, :abandoned) |> advance()}

      pair = worker(state, ref) ->
        {id, job} = pair

        state =
          if job.stage == :processing and job.phase == :running and
               match?({:ok, _, _, _}, job.result) do
            emit(:complete, %{duration_ms: now() - job.started}, %{stage: :processing})
            %{state | completions: state.completions + 1}
          else
            state
          end

        {:noreply, finish(state, id, job, job.result || {:error, :unavailable}) |> advance()}

      true ->
        {:noreply, state}
    end
  end

  defp adjust(state) do
    policy =
      Policy.step(
        state.policy,
        state.sample,
        now(),
        state.processing != [],
        state.completions,
        state.config.processing
      )

    emit(
      :policy,
      %{target: policy.target, budget: policy.budget, completions: state.completions},
      %{reason: policy.reason}
    )

    advance(%{state | policy: policy, completions: 0})
  end

  defp worker(state, ref),
    do: Enum.find(state.jobs, fn {_, job} -> job.task && job.task.ref == ref end)

  defp reject(state, id, reason) do
    job = state.jobs[id]
    state = Map.update!(state, job.stage, &List.delete(&1, id))

    if job.task do
      # Keep reservations until DOWN, even if native work delays termination.
      Process.exit(job.task.pid, :kill)
      put_in(state.jobs[id], %{job | result: {:error, reason}})
    else
      finish(state, id, job, {:error, reason})
    end
  end

  defp finish(state, id, job, result) do
    if job.timer, do: Process.cancel_timer(job.timer)
    Process.demonitor(id, [:flush])

    if match?({:error, _}, result) do
      reason = elem(result, 1)

      emit(:reject, %{count: 1}, %{
        stage: job.stage,
        reason: if(is_atom(reason), do: reason, else: :processing_failed)
      })
    end

    GenServer.reply(job.from, result)

    %{
      state
      | jobs: Map.delete(state.jobs, id),
        fetch: List.delete(state.fetch, id),
        processing: List.delete(state.processing, id)
    }
  end

  @impl true
  def terminate(_, state) do
    for {_, %{task: %Task{} = task}} <- state.jobs, do: Task.shutdown(task, :brutal_kill)
    :ok
  end

  defp emit(event, measurements, meta),
    do: :telemetry.execute([:phoenix_image, event], measurements, meta)

  defp now, do: System.monotonic_time(:millisecond)
end
