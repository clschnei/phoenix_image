defmodule PhoenixImage.Admission do
  @moduledoc false
  use GenServer, shutdown: :infinity

  def start_link(limit) do
    GenServer.start_link(__MODULE__, limit, name: __MODULE__)
  end

  def run(job) do
    case request(job) do
      {:raised, kind, reason, stacktrace} -> :erlang.raise(kind, reason, stacktrace)
      result -> result
    end
  end

  defp request(job) do
    GenServer.call(__MODULE__, {:run, job}, :infinity)
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  @impl true
  def init(limit) do
    Process.flag(:trap_exit, true)
    {:ok, {limit, %{}}}
  end

  @impl true
  def handle_call({:run, _job}, _from, {limit, jobs} = state) when map_size(jobs) >= limit do
    {:reply, {:error, :busy}, state}
  end

  def handle_call({:run, job}, {owner, _tag} = from, {limit, jobs}) do
    permit = Process.monitor(owner)
    controller = self()

    {:ok, worker} =
      Task.Supervisor.start_child(
        PhoenixImage.Jobs,
        fn ->
          receive do
            ^permit -> send(controller, {:finished, permit, execute(job)})
          end
        end,
        shutdown: :brutal_kill
      )

    worker_ref = :erlang.monitor(:process, worker, [{:tag, {:worker_down, permit}}])
    send(worker, permit)
    {:noreply, {limit, Map.put(jobs, permit, {from, worker, worker_ref})}}
  end

  @impl true
  def handle_info({:finished, permit, result}, state) do
    {:noreply, finish(permit, result, state)}
  end

  def handle_info(
        {{:worker_down, permit}, ref, :process, worker, _reason},
        {_limit, jobs} = state
      ) do
    case jobs do
      %{^permit => {_from, ^worker, ^ref}} ->
        {:noreply, finish(permit, {:error, :unavailable}, state)}

      %{} ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, permit, :process, owner, _reason}, {_limit, jobs} = state) do
    case jobs do
      %{^permit => {{^owner, _tag}, worker, _worker_ref}} -> Process.exit(worker, :kill)
      %{} -> :ok
    end

    # The worker's result or DOWN releases capacity, even if the caller has already died.
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, {_limit, jobs}) do
    # If the task supervisor is the failed child, it cannot perform its usual
    # shutdown. Drain tracked workers before this child can be restarted.
    for {_permit, {_from, worker, _worker_ref}} <- jobs do
      ref = Process.monitor(worker)
      Process.exit(worker, :kill)

      receive do
        {:DOWN, ^ref, :process, ^worker, _reason} -> :ok
      end
    end
  end

  defp finish(permit, result, {limit, jobs}) do
    case Map.pop(jobs, permit) do
      {nil, _jobs} ->
        {limit, jobs}

      {{from, _worker, worker_ref}, remaining} ->
        Process.demonitor(permit, [:flush])
        Process.demonitor(worker_ref, [:flush])
        GenServer.reply(from, result)
        {limit, remaining}
    end
  end

  defp execute(job) do
    job.()
  catch
    kind, reason -> {:raised, kind, reason, __STACKTRACE__}
  end
end
