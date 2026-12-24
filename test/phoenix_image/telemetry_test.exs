defmodule PhoenixImage.TelemetryTest do
  use ExUnit.Case, async: false

  import Plug.Test

  alias PhoenixImage.{Cache, CacheKey, Coalescer, Optimizer}
  alias PhoenixImage.Plug, as: ImagePlug
  alias PhoenixImage.Test.MemoryCache

  @timeout 5_000

  defmodule HeldImageServer do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, {test, image, counter}) do
      Agent.update(counter, &(&1 + 1))

      if String.starts_with?(conn.request_path, "/hold") do
        send(test, {:fetch_started, conn.request_path, self()})

        receive do
          :respond ->
            conn
            |> put_resp_content_type("image/png")
            |> send_resp(200, image)
        end
      else
        conn
        |> put_resp_content_type("image/png")
        |> send_resp(200, image)
      end
    end
  end

  def forward_event(event, measurements, metadata, test_pid) do
    send(test_pid, {:telemetry, event, measurements, metadata})
  end

  setup do
    handler_id = "phoenix-image-telemetry-test-#{System.unique_integer([:positive])}"
    events = [[:phoenix_image, :cache], [:phoenix_image, :coalesce]]
    :ok = :telemetry.attach_many(handler_id, events, &__MODULE__.forward_event/4, self())
    on_exit(fn -> :telemetry.detach(handler_id) end)

    counter = start_supervised!({Agent, fn -> 0 end})
    cache = start_supervised!({MemoryCache, []}, id: :telemetry_memory_cache)

    {:ok, image} = Image.new(32, 24, color: :green)
    {:ok, binary} = Image.write(image, :memory, suffix: ".png")

    server =
      start_supervised!(
        {Bandit, plug: {HeldImageServer, {self(), binary, counter}}, ip: {127, 0, 0, 1}, port: 0}
      )

    {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(server)
    base_url = "http://127.0.0.1:#{port}"

    %{
      counter: counter,
      cache: cache,
      base_url: base_url,
      image_url: base_url <> "/image.png"
    }
  end

  defp collect_events(event_name) do
    collect_events(event_name, [])
  end

  defp collect_events(event_name, acc) do
    receive do
      {:telemetry, ^event_name, measurements, metadata} ->
        collect_events(event_name, [{measurements, metadata} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp assert_no_sensitive_data(events, forbidden_substrings) do
    for {measurements, metadata} <- events do
      rendered = inspect({measurements, metadata})

      for forbidden <- forbidden_substrings do
        refute String.contains?(rendered, forbidden),
               "expected telemetry #{rendered} not to contain #{inspect(forbidden)}"
      end
    end
  end

  defp wait_for_waiters(server, key, expected_count, attempts \\ 200)
  defp wait_for_waiters(_server, _key, _expected_count, 0), do: flunk("waiters did not arrive")

  defp wait_for_waiters(server, key, expected_count, attempts) do
    case Map.get(:sys.get_state(server).flights, key) do
      %{waiters: waiters} when length(waiters) == expected_count ->
        :ok

      _ ->
        Process.sleep(5)
        wait_for_waiters(server, key, expected_count, attempts - 1)
    end
  end

  describe "cache telemetry" do
    test "emits miss and store on first request, then hit on second, without keys or URLs", %{
      base_url: base_url,
      cache: cache,
      counter: counter
    } do
      plug_opts = ImagePlug.init(origin: base_url, cache: {MemoryCache, store: cache})
      secret_src = "/image.png?token=super-secret-token"
      expected_key = CacheKey.build!(base_url <> secret_src, width: 16, format: :webp)

      conn1 =
        ImagePlug.call(
          conn(:get, "/", %{"src" => secret_src, "w" => "16", "f" => "webp"}),
          plug_opts
        )

      assert conn1.status == 200
      assert Agent.get(counter, & &1) == 1

      cache_events_1 = collect_events([:phoenix_image, :cache])

      assert [
               {%{count: 1, duration_ms: miss_ms}, %{operation: :lookup, outcome: :miss}},
               {%{count: 1, duration_ms: store_ms}, %{operation: :store, outcome: :ok}}
             ] = cache_events_1

      assert is_integer(miss_ms) and miss_ms >= 0
      assert is_integer(store_ms) and store_ms >= 0

      assert_no_sensitive_data(cache_events_1, [
        expected_key,
        "phoenix_image:",
        "super-secret-token",
        "image.png",
        "http://"
      ])

      conn2 =
        ImagePlug.call(
          conn(:get, "/", %{"src" => secret_src, "w" => "16", "f" => "webp"}),
          plug_opts
        )

      assert conn2.status == 200
      assert Agent.get(counter, & &1) == 1

      cache_events_2 = collect_events([:phoenix_image, :cache])

      assert [
               {%{count: 1, duration_ms: hit_ms}, %{operation: :lookup, outcome: :hit}}
             ] = cache_events_2

      assert is_integer(hit_ms) and hit_ms >= 0

      assert_no_sensitive_data(cache_events_2, [
        expected_key,
        "phoenix_image:",
        "super-secret-token",
        "image.png",
        "http://"
      ])
    end

    test "emits no cache events when cache is disabled or key build fails", %{
      base_url: base_url,
      image_url: image_url,
      cache: cache
    } do
      default_plug = ImagePlug.init(origin: base_url)
      false_plug = ImagePlug.init(origin: base_url, cache: false)

      assert ImagePlug.call(conn(:get, "/", %{"src" => "/image.png"}), default_plug).status == 200
      assert ImagePlug.call(conn(:get, "/", %{"src" => "/image.png"}), false_plug).status == 200

      assert {:ok, _, _, _} = Optimizer.process(image_url, width: 16, cache: false)
      assert {:ok, _, _, _} = Optimizer.process(image_url, width: 16, cache: nil)

      # Direct call with invalid cache-key option (quality out of range) bypasses cache.
      assert {:error, _} =
               Optimizer.process(image_url, quality: 0, cache: {MemoryCache, store: cache})

      assert collect_events([:phoenix_image, :cache]) == []
    end

    test "emits bounded failure reasons for lookup errors and malformed entries", %{
      cache: cache
    } do
      normalized = Cache.normalize!({MemoryCache, store: cache})
      key = CacheKey.build!("https://cdn.example.com/photo.jpg?token=secret", width: 100)

      cases = [
        {{:error, {:backend, "secret-cred"}}, :adapter_error},
        {{:raise, "boom-secret"}, :exception},
        {{:exit, :noproc}, :exit},
        {{:throw, :bad_state}, :throw},
        {{:return, {:ok, %{binary: :bad, mime_type: "image/webp", metadata: %{}}}},
         :malformed_entry},
        {{:return, {:ok, %{binary: "ok", mime_type: "", metadata: %{upscale_skipped: false}}}},
         :malformed_entry},
        {{:return, {:ok, %{binary: "ok", mime_type: "image/webp", metadata: %{}}}},
         :malformed_entry},
        {{:return, :unexpected}, :malformed_entry}
      ]

      for {fault, expected_reason} <- cases do
        MemoryCache.set_get_fault(cache, fault)
        assert :miss = Cache.fetch(normalized, key)

        assert_receive {:telemetry, [:phoenix_image, :cache], %{count: 1, duration_ms: ms},
                        metadata},
                       @timeout

        assert is_integer(ms) and ms >= 0
        assert metadata == %{operation: :lookup, outcome: :error, reason: expected_reason}

        assert_no_sensitive_data(
          [{%{count: 1, duration_ms: ms}, metadata}],
          [key, "secret-cred", "boom-secret", "photo.jpg", "token=secret"]
        )
      end
    end

    test "emits bounded failure reasons for store errors", %{cache: cache} do
      normalized = Cache.normalize!({MemoryCache, store: cache})
      key = CacheKey.build!("https://cdn.example.com/photo.jpg?token=secret", width: 100)

      cases = [
        {{:error, {:disk_full, "secret-path"}}, :adapter_error},
        {{:raise, "write-secret"}, :exception},
        {{:exit, :killed}, :exit},
        {{:throw, :overflow}, :throw},
        {{:return, :unexpected}, :unexpected_result}
      ]

      for {fault, expected_reason} <- cases do
        MemoryCache.set_put_fault(cache, fault)

        assert :ok =
                 Cache.store(normalized, key, "bytes", "image/webp", %{upscale_skipped: false})

        assert_receive {:telemetry, [:phoenix_image, :cache], %{count: 1, duration_ms: ms},
                        metadata},
                       @timeout

        assert is_integer(ms) and ms >= 0
        assert metadata == %{operation: :store, outcome: :error, reason: expected_reason}

        assert_no_sensitive_data(
          [{%{count: 1, duration_ms: ms}, metadata}],
          [key, "secret-path", "write-secret", "photo.jpg", "token=secret"]
        )
      end
    end
  end

  describe "coalescing telemetry" do
    test "distinguishes leader work from shared followers and records one store", %{
      base_url: base_url,
      cache: cache,
      counter: counter
    } do
      source = base_url <> "/hold/shared?token=secret-coalesce"
      key = CacheKey.build!(source, width: 16, format: :webp)
      opts = [width: 16, format: :webp, cache: {MemoryCache, store: cache}]

      leader = Task.async(fn -> Optimizer.process(source, opts) end)
      assert_receive {:fetch_started, "/hold/shared", upstream}, @timeout

      follower1 = Task.async(fn -> Optimizer.process(source, opts) end)
      follower2 = Task.async(fn -> Optimizer.process(source, opts) end)
      wait_for_waiters(Coalescer, key, 2)

      send(upstream, :respond)

      assert {:ok, b1, "image/webp", _} = Task.await(leader, @timeout)
      assert {:ok, b2, "image/webp", _} = Task.await(follower1, @timeout)
      assert {:ok, b3, "image/webp", _} = Task.await(follower2, @timeout)
      assert b1 == b2 and b2 == b3
      assert Agent.get(counter, & &1) == 1

      cache_events = collect_events([:phoenix_image, :cache])

      assert Enum.count(cache_events, &match?({_, %{operation: :lookup, outcome: :miss}}, &1)) ==
               3

      assert Enum.count(cache_events, &match?({_, %{operation: :store, outcome: :ok}}, &1)) == 1

      coalesce_events = collect_events([:phoenix_image, :coalesce])
      leaders = Enum.filter(coalesce_events, &match?({_, %{role: :leader}}, &1))
      followers = Enum.filter(coalesce_events, &match?({_, %{role: :follower}}, &1))

      assert [{%{count: 1, duration_ms: leader_ms}, %{role: :leader, outcome: :completed}}] =
               leaders

      assert is_integer(leader_ms) and leader_ms >= 0
      assert length(followers) == 2

      for {measurements, metadata} <- followers do
        assert %{count: 1, wait_ms: wait_ms} = measurements
        assert is_integer(wait_ms) and wait_ms >= 0
        assert metadata == %{role: :follower, outcome: :shared}
      end

      assert_no_sensitive_data(cache_events ++ coalesce_events, [
        key,
        "phoenix_image:",
        "secret-coalesce",
        "/hold/shared",
        "http://"
      ])
    end

    test "emits rejected outcomes for busy, queue_timeout, and unavailable followers" do
      server =
        start_supervised!(
          {Coalescer, name: :telemetry_coalescer_bounds, max_waiters: 1, wait_timeout: 50}
        )

      test = self()

      leader =
        Task.async(fn ->
          Coalescer.run(
            "secret-key",
            fn ->
              send(test, {:leader_in, self()})

              receive do
                :finish -> :ok
              end
            end,
            server
          )
        end)

      assert_receive {:leader_in, leader_pid}, @timeout

      waiter =
        Task.async(fn -> Coalescer.run("secret-key", fn -> :never end, server) end)

      wait_for_waiters(server, "secret-key", 1)

      assert {:error, :busy} = Coalescer.run("secret-key", fn -> :never end, server)
      assert {:error, :queue_timeout} = Task.await(waiter, @timeout)

      send(leader_pid, :finish)
      assert :ok = Task.await(leader, @timeout)

      assert {:error, :unavailable} =
               Coalescer.run("secret-key", fn -> :never end, :nonexistent_coalescer_server)

      coalesce_events = collect_events([:phoenix_image, :coalesce])

      reasons =
        for {_m, %{role: :follower, outcome: :rejected, reason: reason}} <- coalesce_events,
            do: reason

      assert Enum.sort(reasons) == [:busy, :queue_timeout, :unavailable]

      assert Enum.count(coalesce_events, &match?({_, %{role: :leader, outcome: :completed}}, &1)) ==
               1

      assert_no_sensitive_data(coalesce_events, ["secret-key"])
    end

    test "emits leader error outcome for exception, exit, and throw" do
      server =
        start_supervised!(
          {Coalescer, name: :telemetry_coalescer_errors, max_waiters: 1, wait_timeout: 1_000}
        )

      for {action, expected_reason} <- [
            {fn -> raise "secret-boom" end, :exception},
            {fn -> exit(:secret_exit) end, :exit},
            {fn -> throw(:secret_throw) end, :throw}
          ] do
        {pid, ref} =
          spawn_monitor(fn -> Coalescer.run("k:#{expected_reason}", action, server) end)

        assert_receive {:DOWN, ^ref, :process, ^pid, _}, @timeout

        assert_receive {:telemetry, [:phoenix_image, :coalesce], %{count: 1, duration_ms: ms},
                        metadata},
                       @timeout

        assert is_integer(ms) and ms >= 0
        assert metadata == %{role: :leader, outcome: :error, reason: expected_reason}

        assert_no_sensitive_data(
          [{%{count: 1, duration_ms: ms}, metadata}],
          ["secret-boom", "secret_exit", "secret_throw", "k:"]
        )
      end
    end

    test "emits leader telemetry when a waiter is promoted after a leader crash" do
      server =
        start_supervised!(
          {Coalescer, name: :telemetry_coalescer_promote, max_waiters: 1, wait_timeout: 1_000}
        )

      test = self()

      {leader_pid, leader_ref} =
        spawn_monitor(fn ->
          Coalescer.run(
            "secret-promote-key",
            fn ->
              send(test, {:leader_started, self()})

              receive do
                :never -> :ok
              end
            end,
            server
          )
        end)

      assert_receive {:leader_started, ^leader_pid}, @timeout

      waiter =
        Task.async(fn ->
          Coalescer.run("secret-promote-key", fn -> {:ok, :promoted} end, server)
        end)

      wait_for_waiters(server, "secret-promote-key", 1)

      Process.exit(leader_pid, :kill)
      assert_receive {:DOWN, ^leader_ref, :process, ^leader_pid, :killed}, @timeout

      assert {:ok, :promoted} = Task.await(waiter, @timeout)

      coalesce_events = collect_events([:phoenix_image, :coalesce])

      assert [{%{count: 1, duration_ms: ms}, %{role: :leader, outcome: :completed}}] =
               coalesce_events

      assert is_integer(ms) and ms >= 0
      assert_no_sensitive_data(coalesce_events, ["secret-promote-key"])
    end
  end
end
