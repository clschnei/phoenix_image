defmodule PhoenixImage.CoalescerTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias PhoenixImage.{Admission, CacheKey, Coalescer, Optimizer}

  @timeout 5_000
  @static_settings [:max_concurrent_jobs, :max_queued_jobs, :queue_timeout]
  @settings @static_settings ++ [:mode, :input_limits, :fetch, :processing]

  defmodule Fixture do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, {test, image, agent}) do
      query = conn.query_string

      attempt =
        Agent.get_and_update(agent, fn counts ->
          key = conn.request_path
          next = Map.get(counts, key, 0) + 1
          {next, Map.put(counts, key, next)}
        end)

      send(test, {:fetch, conn.request_path, query, attempt, self()})

      if String.starts_with?(conn.request_path, "/hold") do
        receive do
          {:respond, status, body} -> send_resp(conn, status, body)
          :respond -> send_resp(conn, 200, image)
        end
      else
        send_resp(conn, 200, image)
      end
    end
  end

  setup tags do
    previous = Map.new(@settings, &{&1, Application.fetch_env(:phx_image, &1)})
    :ok = Application.stop(:phx_image)

    on_exit(fn ->
      Application.stop(:phx_image)

      for {key, setting} <- previous do
        case setting do
          {:ok, value} -> Application.put_env(:phx_image, key, value)
          :error -> Application.delete_env(:phx_image, key)
        end
      end

      :ok = Application.start(:phx_image)
    end)

    for key <- @settings do
      Application.delete_env(:phx_image, key)
    end

    for {key, value} <- tags[:settings] || [] do
      Application.put_env(:phx_image, key, value)
    end

    :ok = Application.start(:phx_image)

    {:ok, image} = Image.new(8, 4, color: :red)
    {:ok, binary} = Image.write(image, :memory, suffix: ".png")
    agent = start_supervised!({Agent, fn -> %{} end})

    pid =
      start_supervised!(
        {Bandit, plug: {Fixture, {self(), binary, agent}}, ip: {127, 0, 0, 1}, port: 0}
      )

    {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(pid)
    %{url: "http://127.0.0.1:#{port}", image: binary}
  end

  defp wait_for_waiters(server, key, expected_count) do
    wait_until(fn ->
      case Map.get(:sys.get_state(server).flights, key) do
        %{waiters: waiters} when length(waiters) == expected_count -> true
        _ -> false
      end
    end)
  end

  defp wait_for_clean_state(server) do
    wait_until(fn ->
      state = :sys.get_state(server)
      state.flights == %{} and state.monitors == %{}
    end)
  end

  defp wait_until(fun, attempts \\ 200)
  defp wait_until(_fun, 0), do: flunk("condition did not become true in time")

  defp wait_until(fun, attempts) do
    if fun.() do
      :ok
    else
      Process.sleep(5)
      wait_until(fun, attempts - 1)
    end
  end

  defp key_for(source, opts) do
    CacheKey.build!(source, opts)
  end

  defp signing_key, do: :crypto.strong_rand_bytes(32)

  defmodule TestSigner do
    def key do
      Application.fetch_env!(:phx_image, :test_coalescer_signing_key)
    end
  end

  describe "request coalescing through Optimizer and Plug" do
    @tag settings: [max_concurrent_jobs: 1, max_queued_jobs: 5, queue_timeout: 5_000]
    test "concurrent identical requests share one fetch and one admission slot", %{url: url} do
      source = url <> "/hold/shared?b=2&a=1"
      equivalent_source = String.replace(url, "http://", "HTTP://") <> "/hold/shared?a=1&b=2"
      key = key_for(source, format: :png)

      leader = Task.async(fn -> Optimizer.process(source, format: :png) end)
      assert_receive {:fetch, "/hold/shared", "b=2&a=1", 1, upstream}, @timeout

      follower_direct =
        Task.async(fn ->
          Optimizer.process(equivalent_source, format: :png, quality: 80, upscale: false)
        end)

      follower_plug =
        Task.async(fn ->
          conn =
            conn(:get, "/images/optimize", %{
              "src" => "/hold/shared?a=1&b=2",
              "f" => "png"
            })

          PhoenixImage.Plug.call(conn, PhoenixImage.Plug.init(origin: url))
        end)

      wait_for_waiters(Coalescer, key, 2)

      # Admission sees only the single leader job and no queued admission requests.
      admission = :sys.get_state(Admission)
      assert map_size(admission.jobs) == 1
      assert admission.waiting == []

      send(upstream, :respond)

      assert {:ok, body1, "image/png", %{upscale_skipped: false}} = Task.await(leader, @timeout)

      assert {:ok, body2, "image/png", %{upscale_skipped: false}} =
               Task.await(follower_direct, @timeout)

      assert %{status: 200, resp_body: body3, halted: true} = Task.await(follower_plug, @timeout)
      assert body1 == body2
      assert body1 == body3

      refute_received {:fetch, "/hold/shared", _, 2, _}
      wait_for_clean_state(Coalescer)
    end

    @tag settings: [max_concurrent_jobs: 2, max_queued_jobs: 5, queue_timeout: 5_000]
    test "distinct variants are isolated and fetch independently", %{url: url} do
      source = url <> "/hold/variant"

      png = Task.async(fn -> Optimizer.process(source, format: :png) end)
      webp = Task.async(fn -> Optimizer.process(source, format: :webp) end)

      assert_receive {:fetch, "/hold/variant", _, 1, upstream1}, @timeout
      assert_receive {:fetch, "/hold/variant", _, 2, upstream2}, @timeout

      assert map_size(:sys.get_state(Coalescer).flights) == 2

      send(upstream1, :respond)
      send(upstream2, :respond)

      assert {:ok, _, _, _} = Task.await(png, @timeout)
      assert {:ok, _, _, _} = Task.await(webp, @timeout)

      wait_for_clean_state(Coalescer)
    end

    @tag settings: [max_concurrent_jobs: 1, max_queued_jobs: 5, queue_timeout: 5_000]
    test "coalesces even when response caching is disabled on signed routes", %{url: url} do
      secret = signing_key()
      Application.put_env(:phx_image, :test_coalescer_signing_key, secret)
      on_exit(fn -> Application.delete_env(:phx_image, :test_coalescer_signing_key) end)

      plug_opts = PhoenixImage.Plug.init(origin: url, signing: {TestSigner, :key})
      params = %{"src" => "/hold/signed", "f" => "png"}
      key = key_for(url <> "/hold/signed", format: :png)

      signed_url = fn exp ->
        PhoenixImage.Signing.sign_url("/images/optimize", params,
          key_provider: {TestSigner, :key},
          expires_at: exp
        )
      end

      now = System.system_time(:second)
      req1 = conn(:get, signed_url.(now + 60))
      req2 = conn(:get, signed_url.(now + 120))

      task1 = Task.async(fn -> PhoenixImage.Plug.call(req1, plug_opts) end)
      assert_receive {:fetch, "/hold/signed", _, 1, upstream}, @timeout

      task2 = Task.async(fn -> PhoenixImage.Plug.call(req2, plug_opts) end)
      wait_for_waiters(Coalescer, key, 1)

      send(upstream, :respond)

      res1 = Task.await(task1, @timeout)
      res2 = Task.await(task2, @timeout)

      assert res1.status == 200
      assert res2.status == 200
      assert get_resp_header(res1, "cache-control") == ["private, no-store"]
      assert get_resp_header(res2, "cache-control") == ["private, no-store"]
      refute_received {:fetch, "/hold/signed", _, 2, _}

      # Results are not cached after completion, so a later request fetches again.
      task3 = Task.async(fn -> PhoenixImage.Plug.call(req1, plug_opts) end)
      assert_receive {:fetch, "/hold/signed", _, 2, upstream2}, @timeout
      send(upstream2, :respond)
      assert %{status: 200} = Task.await(task3, @timeout)

      wait_for_clean_state(Coalescer)
    end

    @tag settings: [max_concurrent_jobs: 1, max_queued_jobs: 0, queue_timeout: 5_000]
    test "zero queue capacity rejects concurrent duplicate follower with :busy", %{url: url} do
      source = url <> "/hold/nobuffer"

      leader = Task.async(fn -> Optimizer.process(source, format: :png) end)
      assert_receive {:fetch, "/hold/nobuffer", _, 1, upstream}, @timeout

      assert {:error, :busy} = Optimizer.process(source, format: :png)

      send(upstream, :respond)
      assert {:ok, _, "image/png", _} = Task.await(leader, @timeout)
      wait_for_clean_state(Coalescer)
    end

    @tag settings: [max_concurrent_jobs: 1, max_queued_jobs: 5, queue_timeout: 5_000]
    test "follower cancellation does not affect leader or other waiters", %{url: url} do
      source = url <> "/hold/cancel"
      key = key_for(source, format: :png)
      test = self()

      leader = Task.async(fn -> Optimizer.process(source, format: :png) end)
      assert_receive {:fetch, "/hold/cancel", _, 1, upstream}, @timeout

      {cancelled, cancel_ref} =
        spawn_monitor(fn ->
          send(test, :cancelled_started)
          Optimizer.process(source, format: :png)
        end)

      assert_receive :cancelled_started, @timeout
      wait_for_waiters(Coalescer, key, 1)

      survivor = Task.async(fn -> Optimizer.process(source, format: :png) end)
      wait_for_waiters(Coalescer, key, 2)

      Process.exit(cancelled, :kill)
      assert_receive {:DOWN, ^cancel_ref, :process, ^cancelled, :killed}, @timeout
      wait_for_waiters(Coalescer, key, 1)

      send(upstream, :respond)

      assert {:ok, _, "image/png", _} = Task.await(leader, @timeout)
      assert {:ok, _, "image/png", _} = Task.await(survivor, @timeout)
      refute_received {:fetch, "/hold/cancel", _, 2, _}

      wait_for_clean_state(Coalescer)
    end

    @tag settings: [max_concurrent_jobs: 1, max_queued_jobs: 5, queue_timeout: 5_000]
    test "leader crash promotes next live waiter and completes cleanly", %{url: url} do
      source = url <> "/hold/promote"
      key = key_for(source, format: :png)
      test = self()

      {leader, leader_ref} =
        spawn_monitor(fn ->
          send(test, :leader_started)
          Optimizer.process(source, format: :png)
        end)

      assert_receive :leader_started, @timeout
      assert_receive {:fetch, "/hold/promote", _, 1, _upstream1}, @timeout

      follower1 = Task.async(fn -> Optimizer.process(source, format: :png) end)
      wait_for_waiters(Coalescer, key, 1)
      follower2 = Task.async(fn -> Optimizer.process(source, format: :png) end)
      wait_for_waiters(Coalescer, key, 2)

      Process.exit(leader, :kill)
      assert_receive {:DOWN, ^leader_ref, :process, ^leader, :killed}, @timeout

      # follower1 is promoted to leader and runs a single fresh fetch shared with follower2.
      assert_receive {:fetch, "/hold/promote", _, 2, upstream2}, @timeout
      wait_for_waiters(Coalescer, key, 1)

      send(upstream2, :respond)

      assert {:ok, _, "image/png", _} = Task.await(follower1, @timeout)
      assert {:ok, _, "image/png", _} = Task.await(follower2, @timeout)
      refute_received {:fetch, "/hold/promote", _, 3, _}

      wait_for_clean_state(Coalescer)
    end

    @tag settings: [max_concurrent_jobs: 1, max_queued_jobs: 5, queue_timeout: 5_000]
    test "failure is shared with current waiters and reclaimed so a retry succeeds", %{url: url} do
      source = url <> "/hold/flaky"
      key = key_for(source, format: :png)

      leader = Task.async(fn -> Optimizer.process(source, format: :png) end)
      assert_receive {:fetch, "/hold/flaky", _, 1, upstream1}, @timeout

      follower = Task.async(fn -> Optimizer.process(source, format: :png) end)
      wait_for_waiters(Coalescer, key, 1)

      send(upstream1, {:respond, 404, ""})

      assert {:error, :not_found} = Task.await(leader, @timeout)
      assert {:error, :not_found} = Task.await(follower, @timeout)
      wait_for_clean_state(Coalescer)

      retry = Task.async(fn -> Optimizer.process(source, format: :png) end)
      assert_receive {:fetch, "/hold/flaky", _, 2, upstream2}, @timeout
      send(upstream2, :respond)
      assert {:ok, _, "image/png", _} = Task.await(retry, @timeout)
      wait_for_clean_state(Coalescer)
    end

    @tag settings: [max_concurrent_jobs: 1, max_queued_jobs: 5, queue_timeout: 5_000]
    test "invalid options bypass coalescing and preserve bad_request error", %{url: url} do
      assert {:error, {:bad_request, _}} =
               Optimizer.process(url <> "/image.png", width: 0)

      wait_for_clean_state(Coalescer)
    end

    @tag settings: [max_concurrent_jobs: 1, max_queued_jobs: 5, queue_timeout: 5_000]
    test "unauthorized Plug requests return 403 without joining an in-flight job", %{url: url} do
      secret = signing_key()
      Application.put_env(:phx_image, :test_coalescer_signing_key, secret)
      on_exit(fn -> Application.delete_env(:phx_image, :test_coalescer_signing_key) end)

      source = url <> "/hold/auth"
      key = key_for(source, format: :png)

      leader = Task.async(fn -> Optimizer.process(source, format: :png) end)
      assert_receive {:fetch, "/hold/auth", _, 1, upstream}, @timeout

      # Invalid signature
      signed_plug = PhoenixImage.Plug.init(origin: url, signing: {TestSigner, :key})

      bad_sig_conn =
        conn(:get, "/images/optimize", %{"src" => "/hold/auth", "f" => "png"})
        |> PhoenixImage.Plug.call(signed_plug)

      assert %{status: 403, halted: true} = bad_sig_conn

      # Disallowed origin
      other_origin_plug = PhoenixImage.Plug.init(origin: "https://allowed.example.com")

      bad_origin_conn =
        conn(:get, "/images/optimize", %{"src" => source, "f" => "png"})
        |> PhoenixImage.Plug.call(other_origin_plug)

      assert %{status: 403, halted: true} = bad_origin_conn

      # Disallowed variant
      variant_plug = PhoenixImage.Plug.init(origin: url, allowed_formats: [:webp])

      bad_variant_conn =
        conn(:get, "/images/optimize", %{"src" => "/hold/auth", "f" => "png"})
        |> PhoenixImage.Plug.call(variant_plug)

      assert %{status: 403, halted: true} = bad_variant_conn

      # None of the unauthorized requests joined the flight.
      assert %{waiters: []} = Map.fetch!(:sys.get_state(Coalescer).flights, key)
      refute_received {:fetch, "/hold/auth", _, 2, _}

      send(upstream, :respond)
      assert {:ok, _, "image/png", _} = Task.await(leader, @timeout)
      wait_for_clean_state(Coalescer)
    end
  end

  describe "Application coalescer wiring across modes" do
    @tag settings: [
           mode: :protected,
           max_queued_jobs: 99,
           queue_timeout: 99_000,
           fetch: [max_queued: 7, queue_timeout: 1_234]
         ]
    test "protected mode passes fetch queue limits to Coalescer" do
      state = :sys.get_state(Coalescer)
      assert state.max_waiters == 7
      assert state.wait_timeout == 1_234
    end

    @tag settings: [
           mode: :adaptive,
           max_queued_jobs: 99,
           queue_timeout: 99_000,
           fetch: [max_queued: 3, queue_timeout: 2_345]
         ]
    test "adaptive mode passes fetch queue limits to Coalescer" do
      state = :sys.get_state(Coalescer)
      assert state.max_waiters == 3
      assert state.wait_timeout == 2_345
    end
  end

  describe "Coalescer direct bounds and failure semantics" do
    test "enforces max_waiters and wait_timeout independently of leader" do
      server =
        start_supervised!(
          {Coalescer, name: :test_coalescer_bounds, max_waiters: 1, wait_timeout: 80}
        )

      test = self()

      leader =
        Task.async(fn ->
          Coalescer.run(
            "key:1",
            fn ->
              send(test, {:leader_in, self()})

              receive do
                :finish -> :ok_result
              end
            end,
            server
          )
        end)

      assert_receive {:leader_in, leader_pid}, @timeout

      waiter = Task.async(fn -> Coalescer.run("key:1", fn -> :should_not_run end, server) end)
      wait_for_waiters(server, "key:1", 1)

      assert {:error, :busy} = Coalescer.run("key:1", fn -> :should_not_run end, server)
      assert {:error, :queue_timeout} = Task.await(waiter, @timeout)

      # Leader is unaffected by waiter overflow or timeout.
      send(leader_pid, :finish)
      assert :ok_result = Task.await(leader, @timeout)
      wait_for_clean_state(server)
    end

    test "exception in leader fails waiters with :unavailable, re-raises in leader, and reclaims state" do
      server =
        start_supervised!(
          {Coalescer, name: :test_coalescer_exc, max_waiters: 2, wait_timeout: 5_000}
        )

      test = self()

      {leader, leader_ref} =
        spawn_monitor(fn ->
          Coalescer.run(
            "key:boom",
            fn ->
              send(test, {:leader_in, self()})

              receive do
                :explode -> raise "kaboom"
              end
            end,
            server
          )
        end)

      assert_receive {:leader_in, leader_pid}, @timeout

      follower =
        Task.async(fn -> Coalescer.run("key:boom", fn -> :should_not_run end, server) end)

      wait_for_waiters(server, "key:boom", 1)

      send(leader_pid, :explode)

      assert_receive {:DOWN, ^leader_ref, :process, ^leader,
                      {%RuntimeError{message: "kaboom"}, _}},
                     @timeout

      assert {:error, :unavailable} = Task.await(follower, @timeout)
      wait_for_clean_state(server)

      assert :recovered = Coalescer.run("key:boom", fn -> :recovered end, server)
      wait_for_clean_state(server)
    end

    test "returns {:leader, _} and {:error, _} results to followers verbatim" do
      server =
        start_supervised!(
          {Coalescer, name: :test_coalescer_tuple, max_waiters: 2, wait_timeout: 5_000}
        )

      test = self()

      for {key, value} <- [
            {"key:leader-tuple", {:leader, :payload}},
            {"key:err", {:error, :custom}}
          ] do
        leader =
          Task.async(fn ->
            Coalescer.run(
              key,
              fn ->
                send(test, {:leader_in, key, self()})

                receive do
                  :finish -> value
                end
              end,
              server
            )
          end)

        assert_receive {:leader_in, ^key, leader_pid}, @timeout

        follower =
          Task.async(fn ->
            Coalescer.run(key, fn -> flunk("follower must not execute fun") end, server)
          end)

        wait_for_waiters(server, key, 1)

        send(leader_pid, :finish)

        assert Task.await(leader, @timeout) == value
        assert Task.await(follower, @timeout) == value
        wait_for_clean_state(server)
      end
    end

    test "solo leader kill reclaims flights and monitors" do
      server =
        start_supervised!(
          {Coalescer, name: :test_coalescer_solo, max_waiters: 2, wait_timeout: 5_000}
        )

      test = self()

      {leader, leader_ref} =
        spawn_monitor(fn ->
          Coalescer.run(
            "key:solo",
            fn ->
              send(test, :solo_started)

              receive do
                :never -> :ok
              end
            end,
            server
          )
        end)

      assert_receive :solo_started, @timeout
      assert map_size(:sys.get_state(server).flights) == 1
      assert map_size(:sys.get_state(server).monitors) == 1

      Process.exit(leader, :kill)
      assert_receive {:DOWN, ^leader_ref, :process, ^leader, :killed}, @timeout
      wait_for_clean_state(server)
    end

    test "rejects invalid max_waiters and wait_timeout on startup" do
      Process.flag(:trap_exit, true)

      assert {:error, _} = Coalescer.start_link(name: :bad_max_waiters, max_waiters: -1)
      assert {:error, _} = Coalescer.start_link(name: :bad_max_waiters_type, max_waiters: :many)
      assert {:error, _} = Coalescer.start_link(name: :bad_wait_timeout, wait_timeout: 0)
      assert {:error, _} = Coalescer.start_link(name: :bad_wait_timeout_neg, wait_timeout: -5)
    end
  end
end
