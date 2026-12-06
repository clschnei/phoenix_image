defmodule PhoenixImage.Application do
  @moduledoc false
  use Application

  @settings [max_concurrent_jobs: {2, 1}, max_queued_jobs: {20, 0}, queue_timeout: {5_000, 1}]

  @impl true
  def start(_type, _args) do
    with {:ok, settings} <- settings() do
      children = [
        {Task.Supervisor, name: PhoenixImage.Jobs},
        {PhoenixImage.Admission, settings}
      ]

      # Close admission first on shutdown, and restart it only after the old tasks stop.
      Supervisor.start_link(children, strategy: :one_for_all, name: PhoenixImage.Supervisor)
    end
  end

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
