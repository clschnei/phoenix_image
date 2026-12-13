defmodule PhoenixImage.ResourceWorkload do
  use ExUnit.Case, async: false
  alias PhoenixImage.{Optimizer, Resources}
  @moduletag :resource_workload
  @memory_budget 136_314_880
  @retained_bytes 33_554_432

  def init(images), do: images

  def call(conn, images),
    do: Plug.Conn.send_resp(conn, 200, Map.fetch!(images, conn.request_path))

  def report([:phoenix_image, event], values, meta, pid) do
    send(pid, {event, values, meta})
  end

  @tag timeout: 60_000
  test "resource limits and a sustained mixed image queue" do
    initial = Resources.sample()
    IO.inspect(initial, label: "Initial container sample")

    if expected = System.get_env("EXPECTED_CPU_CAPACITY") do
      assert {:ok, sample} = initial
      assert sample.capacity == String.to_integer(expected)

      assert sample.headroom <=
               String.to_integer(System.fetch_env!("MAX_HEADROOM_MIB")) * 1_048_576

      assert sample.headroom >= 2 * @memory_budget
    end

    images =
      for {suffix, w, h} <- [{".jpg", 3000, 2000}, {".png", 1280, 720}, {".webp", 800, 1200}],
          into: %{} do
        image = Image.linear_gradient!(w, h, start_color: :blue, finish_color: :yellow)
        {:ok, binary} = Image.write(image, :memory, suffix: suffix)
        {"/" <> suffix, binary}
      end

    server = start_supervised!({Bandit, plug: {__MODULE__, images}, ip: {127, 0, 0, 1}, port: 0})
    {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(server)
    :ok = Application.stop(:phx_image)

    previous =
      for key <- [:mode, :fetch, :processing], do: {key, Application.fetch_env(:phx_image, key)}

    Application.put_env(:phx_image, :mode, :adaptive)
    Application.put_env(:phx_image, :fetch, retained_bytes: @retained_bytes)
    Application.put_env(:phx_image, :processing, memory_budget: @memory_budget)
    events = for key <- [:policy, :resources, :state], do: [:phoenix_image, key]
    :ok = :telemetry.attach_many(__MODULE__, events, &__MODULE__.report/4, self())

    on_exit(fn ->
      :telemetry.detach(__MODULE__)
      Application.stop(:phx_image)

      for {key, setting} <- previous do
        case setting do
          {:ok, value} -> Application.put_env(:phx_image, key, value)
          :error -> Application.delete_env(:phx_image, key)
        end
      end

      Application.start(:phx_image)
    end)

    :ok = Application.start(:phx_image)
    stop = System.monotonic_time(:millisecond) + 7000

    process = fn path ->
      case Optimizer.process("http://127.0.0.1:#{port}" <> path, width: 640, format: :webp) do
        {:ok, binary, "image/webp", _} when byte_size(binary) > 0 -> {:processed, path}
        other -> {:unexpected, path, other}
      end
    end

    results =
      Map.keys(images)
      |> Stream.cycle()
      |> Stream.take_while(fn _ -> System.monotonic_time(:millisecond) < stop end)
      |> Task.async_stream(process, max_concurrency: 6, timeout: 20_000)
      |> Enum.frequencies()

    IO.inspect(results, label: "Workload outcomes")
    assert map_size(results) == map_size(images)
    for path <- Map.keys(images), do: assert(Map.get(results, {:ok, {:processed, path}}, 0) >= 2)

    for _ <- 1..6, do: check_sample(initial)

    assert :sys.get_state(PhoenixImage.Protected).jobs == %{}
    peak = drain_states(%{waiting: 0, reserved: 0, retained: 0})
    IO.inspect(peak, label: "Peak queue and reservations")
    assert peak.waiting > 0
    assert peak.reserved > 0
    assert peak.retained > 0
  end

  defp check_sample({:ok, _}) do
    assert_receive {:resources, %{capacity: capacity, rss: rss} = sample, _}
    assert_receive {:policy, policy, meta}
    IO.inspect({sample, policy, meta}, label: "Adaptive sample")
    assert rss > 0
    assert policy.target in 0..min(4, ceil(capacity))
    assert policy.budget == min(@memory_budget, div(sample.headroom, 2))
  end

  defp check_sample({:error, reason}) do
    assert_receive {:policy, %{target: 1, budget: @memory_budget}, %{reason: ^reason}}
  end

  defp drain_states(peak) do
    receive do
      {:state, s, _} ->
        assert s.reserved_bytes in 0..@memory_budget
        assert s.retained_bytes in 0..@retained_bytes
        assert s.fetch_active in 0..4
        assert s.processing_active in 0..4

        drain_states(%{
          waiting: max(peak.waiting, s.processing_waiting),
          reserved: max(peak.reserved, s.reserved_bytes),
          retained: max(peak.retained, s.retained_bytes)
        })
    after
      0 -> peak
    end
  end
end
