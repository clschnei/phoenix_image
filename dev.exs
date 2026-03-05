# dev.exs
# Run with: iex -S mix run dev.exs
# Or for background: mix run --no-halt dev.exs

Logger.configure(level: :debug)

defmodule DevRouter do
  use Plug.Router
  import Plug.Conn

  plug Plug.Logger
  plug :match
  plug :dispatch

  # Route to PhoenixImage.Plug
  # Example: http://localhost:4000/image?src=https://picsum.photos/200/300&w=100&q=50
  forward "/image", to: PhoenixImage.Plug

  match _ do
    send_resp(conn, 404, "Not Found")
  end
end

defmodule DevApp do
  @moduledoc """
  Minimal supervision tree for development.
  """
  use Supervisor

  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    children = [
      {Bandit, plug: DevRouter, port: 4000}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end

# Start the supervision tree
IO.puts("Starting Dev Server on http://localhost:4000")
IO.puts("Try: http://localhost:4000/image?src=https://picsum.photos/800/600&w=300")

{:ok, _pid} = DevApp.start_link()

# If running as a script (not in IEx), wait forever to keep the process alive.
# 'receive' is the most idiomatic way to wait for events or keep a process alive.
if Mix.env() == :dev and not IEx.started?() do
  receive do
    _ -> :ok
  end
end
