defmodule PhoenixImage.ResourceWorkload do
  use ExUnit.Case, async: false
  alias PhoenixImage.{Optimizer, Resources}

  def init(images), do: images

  def call(conn, images),
    do: Plug.Conn.send_resp(conn, 200, Map.fetch!(images, conn.request_path))

  def report([:phoenix_image, event], values, meta, pid) do
    send(pid, {event, values, meta})
  end

  @tag timeout: 60_000
  test "Linux container resources and a sustained mixed image queue" do
    assert {:ok, initial} = Resources.sample()
    IO.inspect(initial, label: "Initial container sample")

    images =
      for {suffix, w, h} <- [{".jpg", 3000, 2000}, {".png", 1280, 720}, {".webp", 800, 1200}],
          into: %{} do
        image = Image.new!(w, h, color: :blue)
        {:ok, binary} = Image.write(image, :memory, suffix: suffix)
        {"/" <> suffix, binary}
      end

    server = start_supervised!({Bandit, plug: {__MODULE__, images}, ip: {127, 0, 0, 1}, port: 0})
    {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(server)
    :ok = Application.stop(:phx_image)
    Application.put_env(:phx_image, :mode, :adaptive)
    events = for key <- [:policy, :resources], do: [:phoenix_image, key]
    :ok = :telemetry.attach_many(__MODULE__, events, &__MODULE__.report/4, self())

    on_exit(fn ->
      :telemetry.detach(__MODULE__)
      Application.stop(:phx_image)
      Application.delete_env(:phx_image, :mode)
      Application.start(:phx_image)
    end)

    :ok = Application.start(:phx_image)
    stop = System.monotonic_time(:millisecond) + 7000

    process = fn path ->
      case Optimizer.process("http://127.0.0.1:#{port}" <> path, width: 640, format: :webp) do
        {:ok, _, _, _} -> :processed
        {:error, reason} -> reason
      end
    end

    results =
      Map.keys(images)
      |> Stream.cycle()
      |> Stream.take_while(fn _ -> System.monotonic_time(:millisecond) < stop end)
      |> Task.async_stream(process, max_concurrency: 6, timeout: 20_000)
      |> Enum.frequencies()

    IO.inspect(results, label: "Workload outcomes")
    assert Map.get(results, {:ok, :processed}, 0) > 0

    for _ <- 1..6 do
      assert_receive {:resources, %{capacity: capacity, rss: rss} = sample, _}
      assert_receive {:policy, policy, meta}
      IO.inspect({sample, policy, meta}, label: "Adaptive sample")
      assert rss > 0
      assert policy.target in 0..min(4, ceil(capacity))
      assert policy.budget <= min(536_870_912, div(sample.headroom, 2))
    end

    assert :sys.get_state(PhoenixImage.Protected).jobs == %{}
  end
end
