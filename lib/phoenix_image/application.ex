defmodule PhoenixImage.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    limit = Application.get_env(:phx_image, :max_concurrent_jobs, 2)

    if is_integer(limit) and limit > 0 do
      children = [
        {Task.Supervisor, name: PhoenixImage.Jobs},
        {PhoenixImage.Admission, limit}
      ]

      # Close admission first on shutdown, and restart it only after the old tasks stop.
      Supervisor.start_link(children, strategy: :one_for_all, name: PhoenixImage.Supervisor)
    else
      {:error, "config :phx_image, :max_concurrent_jobs must be a positive integer"}
    end
  end
end
