defmodule PhoenixImage.Application do
  @moduledoc false
  use Application

  @settings [max_concurrent_jobs: {2, 1}, max_queued_jobs: {20, 0}, queue_timeout: {5_000, 1}]

  @impl true
  def start(_type, _args) do
    with {:ok, children} <- children(Application.get_env(:phx_image, :mode, :static)) do
      # Close admission first on shutdown, and restart it only after the old tasks stop.
      Supervisor.start_link(children, strategy: :one_for_all, name: PhoenixImage.Supervisor)
    end
  end

  defp children(:static) do
    with {:ok, settings} <- settings() do
      coalescer = %{
        max_waiters: settings.max_queued_jobs,
        wait_timeout: settings.queue_timeout
      }

      {:ok,
       [
         {Task.Supervisor, name: PhoenixImage.Jobs},
         {PhoenixImage.Coalescer, coalescer},
         {PhoenixImage.Admission, settings}
       ]}
    end
  end

  defp children(mode) when mode in [:protected, :adaptive] do
    with {:ok, settings} <- PhoenixImage.Limits.load(Application.get_all_env(:phx_image)) do
      coalescer = %{
        max_waiters: settings.fetch.max_queued,
        wait_timeout: settings.fetch.queue_timeout
      }

      {:ok,
       [
         {Finch,
          name: PhoenixImage.HTTP,
          pools: %{default: [size: settings.fetch.max_concurrent, pool_max_idle_time: 60_000]}},
         {Task.Supervisor, name: PhoenixImage.Jobs},
         {PhoenixImage.Coalescer, coalescer},
         {PhoenixImage.Protected, Map.put(settings, :mode, mode)}
       ]}
    end
  end

  defp children(_),
    do: {:error, "config :phx_image, :mode must be :static, :protected or :adaptive"}

  defp settings do
    Enum.reduce_while(@settings, {:ok, %{}}, fn {key, {default, minimum}}, {:ok, settings} ->
      value = Application.get_env(:phx_image, key, default)

      if is_integer(value) and value >= minimum do
        {:cont, {:ok, Map.put(settings, key, value)}}
      else
        requirement = if minimum == 0, do: "a non-negative integer", else: "a positive integer"
        {:halt, {:error, "config :phx_image, :#{key} must be #{requirement}"}}
      end
    end)
  end
end
