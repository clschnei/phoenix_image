defmodule PhoenixImage.AdmissionTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias PhoenixImage.{Admission, Optimizer}

  @timeout 5_000

  defmodule Upstream do
    import Plug.Conn

    def init(opts), do: opts

    def call(%{request_path: "/missing"} = conn, _opts), do: send_resp(conn, 404, "")
    def call(%{request_path: "/invalid"} = conn, _opts), do: send_resp(conn, 200, "not an image")

    def call(conn, {test, image}) do
      send(test, {:upstream, conn.request_path, self()})

      if String.starts_with?(conn.request_path, "/hold") do
        receive do
          :respond -> :ok
        end
      end

      send_resp(conn, 200, image)
    end
  end

  setup tags do
    previous = Application.fetch_env(:phx_image, :max_concurrent_jobs)
    :ok = Application.stop(:phx_image)

    on_exit(fn ->
      Application.stop(:phx_image)

      case previous do
        {:ok, value} -> Application.put_env(:phx_image, :max_concurrent_jobs, value)
        :error -> Application.delete_env(:phx_image, :max_concurrent_jobs)
      end

      :ok = Application.start(:phx_image)
    end)

    case tags do
      %{limit: limit} -> Application.put_env(:phx_image, :max_concurrent_jobs, limit)
      %{} -> Application.delete_env(:phx_image, :max_concurrent_jobs)
    end

    if tags[:start_app] != false do
      :ok = Application.start(:phx_image)
    end

    {:ok, image} = Image.new(8, 4, color: :red)
    {:ok, binary} = Image.write(image, :memory, suffix: ".png")

    pid =
      start_supervised!({Bandit, plug: {Upstream, {self(), binary}}, ip: {127, 0, 0, 1}, port: 0})

    {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(pid)
    %{url: "http://127.0.0.1:#{port}", image: binary}
  end

  test "default allows two concurrent fetches and rejects a third before upstream", %{url: url} do
    first = Task.async(fn -> optimize(url <> "/hold/first") end)
    assert_receive {:upstream, "/hold/first", first_upstream}, @timeout

    second = Task.async(fn -> optimize(url <> "/hold/second") end)
    assert_receive {:upstream, "/hold/second", second_upstream}, @timeout

    assert {:error, :busy} = optimize(url <> "/next")
    refute_received {:upstream, "/next", _}

    send(first_upstream, :respond)
    assert {:ok, _, "image/png", %{upscale_skipped: false}} = Task.await(first)
    assert {:ok, _, "image/png", _} = optimize(url <> "/next")
    assert_receive {:upstream, "/next", _}, @timeout

    send(second_upstream, :respond)
    assert {:ok, _, "image/png", _} = Task.await(second)
  end

  @tag limit: 1
  test "the Plug halts a 503 when full and succeeds after the permit is released", %{url: url} do
    task = Task.async(fn -> optimize(url <> "/hold") end)
    assert_receive {:upstream, "/hold", upstream}, @timeout

    assert_503(plug(url))
    refute_received {:upstream, "/next", _}

    send(upstream, :respond)
    assert {:ok, _, "image/png", _} = Task.await(task)
    assert %{status: 200, halted: false} = plug(url)
    assert_receive {:upstream, "/next", _}, @timeout
  end

  @tag limit: 1
  test "fetch errors, decode errors, and exceptions release the permit", %{url: url} do
    controller = Process.whereis(Admission)

    assert {:error, "Failed to fetch image: status 404"} = optimize(url <> "/missing")
    assert {:error, "Image processing failed: " <> _} = optimize(url <> "/invalid")

    source =
      Req.new(url: url)
      |> Req.Request.prepend_request_steps(fail: fn _request -> raise "execution failed" end)

    assert_raise RuntimeError, "execution failed", fn -> optimize(source) end

    assert {:ok, _, "image/png", _} = optimize(url <> "/next")
    assert Process.whereis(Admission) == controller
  end

  @tag limit: 1
  test "caller death reclaims capacity and stale messages cannot release the next permit",
       %{image: image, url: url} do
    controller = Process.whereis(Admission)
    observe_messages(controller)
    source = held_source(url, image)
    {owner, owner_ref} = spawn_monitor(fn -> optimize(source) end)
    assert_receive {:executing, worker}, @timeout

    {1, jobs} = :sys.get_state(controller)
    [{permit, {{^owner, _}, ^worker, worker_ref}}] = Map.to_list(jobs)

    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^owner_ref, :process, ^owner, :killed}, @timeout
    worker_down = {{:worker_down, permit}, worker_ref, :process, worker, :killed}
    assert_receive {:system_input, ^controller, ^worker_down}, @timeout

    next = Task.async(fn -> optimize(source) end)
    assert_receive {:executing, next_worker}, @timeout

    send(controller, worker_down)
    send(controller, {:DOWN, permit, :process, owner, :killed})
    send(controller, {:finished, permit, {:error, "late completion"}})
    assert {:error, :busy} = optimize(url <> "/next")
    refute_received {:upstream, "/next", _}

    send(next_worker, :respond)
    assert {:ok, _, "image/png", _} = Task.await(next)
  end

  @tag limit: 1
  test "controller crash interrupts old work before supervised admission reopens",
       %{image: image, url: url} do
    parent = Process.whereis(PhoenixImage.Supervisor)
    controller = Process.whereis(Admission)
    observe_messages(parent)
    source = held_source(url, image)
    task = Task.async(fn -> optimize(source) end)
    assert_receive {:executing, worker}, @timeout
    monitor = Process.monitor(worker)

    :ok = :sys.suspend(parent)

    try do
      ref = Process.monitor(controller)
      Process.exit(controller, :kill)
      assert_receive {:DOWN, ^ref, :process, ^controller, :killed}, @timeout
      assert Process.alive?(worker)
      assert {:error, :unavailable} = optimize(url <> "/next")
      assert {:error, :unavailable} = Task.await(task)
      assert_503(plug(url))
      refute_received {:upstream, "/next", _}
    after
      :ok = :sys.resume(parent)
    end

    assert_receive {:system_input, ^parent, {:EXIT, ^controller, :killed}}, @timeout
    assert_receive {:DOWN, ^monitor, :process, ^worker, _reason}, @timeout

    assert_restarted(parent, controller)
    assert {:ok, _, "image/png", _} = optimize(url <> "/next")
  end

  @tag limit: 1
  test "worker supervisor failure also drains old work", %{image: image, url: url} do
    parent = Process.whereis(PhoenixImage.Supervisor)
    controller = Process.whereis(Admission)
    jobs = Process.whereis(PhoenixImage.Jobs)
    observe_messages(parent)

    source = held_source(url, image)
    task = Task.async(fn -> optimize(source) end)
    assert_receive {:executing, worker}, @timeout
    monitor = Process.monitor(worker)

    Process.exit(jobs, :kill)
    assert_receive {:system_input, ^parent, {:EXIT, ^jobs, :killed}}, @timeout
    assert {:error, :unavailable} = Task.await(task)
    assert_restarted(parent, controller)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, @timeout
    assert {:ok, _, "image/png", _} = optimize(url <> "/next")
  end

  @tag start_app: false
  test "rejects invalid startup configuration" do
    for value <- [0, -1, 2.0, "2", nil] do
      Application.put_env(:phx_image, :max_concurrent_jobs, value)

      assert {:error, {reason, {PhoenixImage.Application, :start, [:normal, []]}}} =
               Application.start(:phx_image)

      assert reason =~ "max_concurrent_jobs must be a positive integer"
      assert Process.whereis(Admission) == nil
    end
  end

  defp observe_messages(server) do
    test = self()

    :ok =
      :sys.install(
        server,
        {fn
           state, {:in, message}, _name ->
             send(test, {:system_input, server, message})
             state

           state, _event, _name ->
             state
         end, nil}
      )
  end

  defp held_source(url, image) do
    test = self()

    Req.new(url: url)
    |> Req.Request.prepend_request_steps(
      hold: fn request ->
        Process.flag(:trap_exit, true)
        send(test, {:executing, self()})

        receive do
          :respond -> {request, Req.Response.new(status: 200, body: image)}
        end
      end
    )
  end

  defp assert_restarted(parent, old_controller) do
    assert {Admission, new, :worker, [Admission]} =
             List.keyfind(Supervisor.which_children(parent), Admission, 0)

    assert is_pid(new) and new != old_controller
  end

  defp optimize(source), do: Optimizer.process(source, format: :png)

  defp plug(url) do
    %{conn(:get, "/", %{"src" => url <> "/next", "f" => "png"}) | host: "127.0.0.1"}
    |> PhoenixImage.Plug.call([])
  end

  defp assert_503(conn) do
    assert %{status: 503, halted: true, resp_body: "Image optimization unavailable"} = conn
    assert get_resp_header(conn, "retry-after") == ["1"]
    assert get_resp_header(conn, "cache-control") == ["no-store"]
  end
end
