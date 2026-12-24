defmodule PhoenixImage.CacheTest do
  use ExUnit.Case, async: true
  import Plug.Test

  alias PhoenixImage.Cache
  alias PhoenixImage.CacheKey
  alias PhoenixImage.Optimizer
  alias PhoenixImage.Plug, as: ImagePlug
  alias PhoenixImage.Signing
  alias PhoenixImage.Test.MemoryCache

  @signing_key String.duplicate("k", 32)
  def signing_key, do: @signing_key

  defmodule CountingImageServer do
    use Plug.Router

    plug(:match)
    plug(:dispatch)

    get "/image.png" do
      counter = conn.assigns.counter
      Agent.update(counter, &(&1 + 1))

      {:ok, image} = Image.new(80, 40, color: :blue)
      {:ok, binary} = Image.write(image, :memory, suffix: ".png")

      conn
      |> Plug.Conn.put_resp_content_type("image/png")
      |> Plug.Conn.send_resp(200, binary)
    end

    get "/secret.png" do
      counter = conn.assigns.counter
      Agent.update(counter, &(&1 + 1))

      {:ok, image} = Image.new(60, 60, color: :red)
      {:ok, binary} = Image.write(image, :memory, suffix: ".png")

      conn
      |> Plug.Conn.put_resp_content_type("image/png")
      |> Plug.Conn.send_resp(200, binary)
    end

    get "/malformed.png" do
      counter = conn.assigns.counter
      Agent.update(counter, &(&1 + 1))

      conn
      |> Plug.Conn.put_resp_content_type("image/png")
      |> Plug.Conn.send_resp(200, "not-a-valid-image")
    end

    match _ do
      counter = conn.assigns.counter
      Agent.update(counter, &(&1 + 1))
      Plug.Conn.send_resp(conn, 404, "Not Found")
    end

    def call(conn, counter: counter) do
      conn
      |> Plug.Conn.assign(:counter, counter)
      |> super([])
    end
  end

  setup do
    counter = start_supervised!({Agent, fn -> 0 end})
    clock = start_supervised!({Agent, fn -> 1_000 end}, id: :clock)

    cache =
      start_supervised!(
        {MemoryCache, clock: fn -> Agent.get(clock, & &1) end},
        id: :memory_cache
      )

    server =
      start_supervised!(
        {Bandit, plug: {CountingImageServer, counter: counter}, ip: {127, 0, 0, 1}, port: 0}
      )

    {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(server)
    base_url = "http://localhost:#{port}"

    %{
      counter: counter,
      clock: clock,
      cache: cache,
      base_url: base_url,
      image_url: base_url <> "/image.png"
    }
  end

  defp fetch_count(counter), do: Agent.get(counter, & &1)
  defp advance_clock(clock, ms), do: Agent.update(clock, &(&1 + ms))
  defp call_plug(conn, opts), do: ImagePlug.call(conn, ImagePlug.init(opts))

  describe "Cache.normalize!/1 configuration" do
    test "defaults to disabled for nil and false" do
      assert Cache.normalize!(nil) == nil
      assert Cache.normalize!(false) == nil
    end

    test "accepts bare module and {module, opts}" do
      assert Cache.normalize!(MemoryCache) == {MemoryCache, [], []}

      assert Cache.normalize!({MemoryCache, namespace: "app", version: "2", ttl: 500, store: :x}) ==
               {MemoryCache, [namespace: "app", version: "2"], [ttl: 500, store: :x]}
    end

    test "rejects invalid cache configurations" do
      assert_raise ArgumentError, fn -> Cache.normalize!(true) end
      assert_raise ArgumentError, fn -> Cache.normalize!("cache") end
      assert_raise ArgumentError, fn -> Cache.normalize!({MemoryCache, [:not_kw]}) end
      assert_raise ArgumentError, fn -> Cache.normalize!({MemoryCache, namespace: ""}) end
      assert_raise ArgumentError, fn -> Cache.normalize!({MemoryCache, version: 123}) end
      assert_raise ArgumentError, fn -> Cache.normalize!({MemoryCache, ttl: 0}) end
      assert_raise ArgumentError, fn -> Cache.normalize!({MemoryCache, ttl: -10}) end
      assert_raise ArgumentError, fn -> Cache.normalize!({MemoryCache, ttl: "60"}) end

      assert_raise ArgumentError, fn ->
        Cache.normalize!({MemoryCache, namespace: "a", namespace: "b"})
      end

      assert_raise ArgumentError, fn ->
        Cache.normalize!({MemoryCache, version: "1", version: "2"})
      end

      assert_raise ArgumentError, fn ->
        Cache.normalize!({MemoryCache, ttl: 100, ttl: 200})
      end
    end
  end

  describe "enabled vs disabled paths" do
    test "disabled by default fetches upstream on every request", %{
      base_url: base_url,
      counter: counter
    } do
      plug_opts = ImagePlug.init(origin: base_url)

      conn1 = ImagePlug.call(conn(:get, "/", %{"src" => "/image.png", "w" => "40"}), plug_opts)
      conn2 = ImagePlug.call(conn(:get, "/", %{"src" => "/image.png", "w" => "40"}), plug_opts)

      assert conn1.status == 200
      assert conn2.status == 200
      assert conn1.resp_body == conn2.resp_body
      assert fetch_count(counter) == 2
    end

    test "explicit cache: false disables caching for Plug and Optimizer", %{
      base_url: base_url,
      image_url: image_url,
      counter: counter
    } do
      plug_opts = ImagePlug.init(origin: base_url, cache: false)

      conn1 = ImagePlug.call(conn(:get, "/", %{"src" => "/image.png", "w" => "40"}), plug_opts)
      conn2 = ImagePlug.call(conn(:get, "/", %{"src" => "/image.png", "w" => "40"}), plug_opts)

      assert conn1.status == 200
      assert conn2.status == 200
      assert fetch_count(counter) == 2

      assert {:ok, _bin, "image/webp", _meta} =
               Optimizer.process(image_url, width: 40, cache: false)

      assert {:ok, _bin, "image/webp", _meta} =
               Optimizer.process(image_url, width: 40, cache: false)

      assert fetch_count(counter) == 4
    end

    test "enabled cache serves miss then hit with one upstream fetch", %{
      base_url: base_url,
      counter: counter,
      cache: cache
    } do
      plug_opts = ImagePlug.init(origin: base_url, cache: {MemoryCache, store: cache})

      conn1 = ImagePlug.call(conn(:get, "/", %{"src" => "/image.png", "w" => "40"}), plug_opts)
      conn2 = ImagePlug.call(conn(:get, "/", %{"src" => "/image.png", "w" => "40"}), plug_opts)

      assert conn1.status == 200
      assert conn2.status == 200
      assert conn1.resp_body == conn2.resp_body
      assert Plug.Conn.get_resp_header(conn1, "content-type") == ["image/webp; charset=utf-8"]
      assert Plug.Conn.get_resp_header(conn2, "content-type") == ["image/webp; charset=utf-8"]
      assert fetch_count(counter) == 1
      assert MemoryCache.stats(cache) == %{get_count: 2, put_count: 1}
    end

    test "cache keys stored in adapter are opaque digests without raw URLs", %{
      image_url: image_url,
      cache: cache
    } do
      secret_url = image_url <> "?token=super-secret-value"

      assert {:ok, _bin, "image/webp", %{upscale_skipped: false}} =
               Optimizer.process(secret_url,
                 width: 40,
                 cache: {MemoryCache, store: cache}
               )

      keys = MemoryCache.seen_keys(cache)
      assert keys != []

      for key <- keys do
        assert String.starts_with?(key, "phoenix_image:#{CacheKey.schema_version()}:")
        refute String.contains?(key, "super-secret-value")
        refute String.contains?(key, "image.png")
      end
    end

    test "preserves MIME type and upscale_skipped metadata on cache hit", %{
      base_url: base_url,
      counter: counter,
      cache: cache
    } do
      plug_opts = ImagePlug.init(origin: base_url, cache: {MemoryCache, store: cache})
      params = %{"src" => "/image.png", "w" => "200", "f" => "png"}

      conn1 = ImagePlug.call(conn(:get, "/", params), plug_opts)
      conn2 = ImagePlug.call(conn(:get, "/", params), plug_opts)

      assert conn1.status == 200
      assert conn2.status == 200
      assert Plug.Conn.get_resp_header(conn1, "content-type") == ["image/png; charset=utf-8"]
      assert Plug.Conn.get_resp_header(conn2, "content-type") == ["image/png; charset=utf-8"]
      assert Plug.Conn.get_resp_header(conn1, "x-phoenix-image-upscale") == ["skipped"]
      assert Plug.Conn.get_resp_header(conn2, "x-phoenix-image-upscale") == ["skipped"]
      assert fetch_count(counter) == 1
    end

    test "direct Optimizer.process/2 caches hits and skips upstream fetch", %{
      image_url: image_url,
      counter: counter,
      cache: cache
    } do
      opts = [width: 40, format: :webp, cache: {MemoryCache, store: cache}]

      assert {:ok, bin1, mime1, meta1} = Optimizer.process(image_url, opts)
      assert {:ok, bin2, mime2, meta2} = Optimizer.process(image_url, opts)

      assert bin1 == bin2
      assert mime1 == mime2
      assert meta1 == meta2
      assert fetch_count(counter) == 1
      assert MemoryCache.stats(cache) == %{get_count: 2, put_count: 1}
    end
  end

  describe "expiry" do
    test "refetches after ttl expires", %{
      base_url: base_url,
      counter: counter,
      clock: clock,
      cache: cache
    } do
      plug_opts =
        ImagePlug.init(origin: base_url, cache: {MemoryCache, store: cache, ttl: 500})

      params = %{"src" => "/image.png", "w" => "40"}

      assert ImagePlug.call(conn(:get, "/", params), plug_opts).status == 200
      assert fetch_count(counter) == 1

      advance_clock(clock, 499)
      assert ImagePlug.call(conn(:get, "/", params), plug_opts).status == 200
      assert fetch_count(counter) == 1

      advance_clock(clock, 1)
      assert ImagePlug.call(conn(:get, "/", params), plug_opts).status == 200
      assert fetch_count(counter) == 2
      assert MemoryCache.stats(cache) == %{get_count: 3, put_count: 2}
    end
  end

  describe "caches successful results only" do
    test "does not store 404 or invalid image responses", %{
      base_url: base_url,
      counter: counter,
      cache: cache
    } do
      plug_opts = ImagePlug.init(origin: base_url, cache: {MemoryCache, store: cache})

      conn_missing = ImagePlug.call(conn(:get, "/", %{"src" => "/missing.png"}), plug_opts)
      conn_bad_img = ImagePlug.call(conn(:get, "/", %{"src" => "/malformed.png"}), plug_opts)

      assert conn_missing.status == 404
      assert conn_bad_img.status == 422
      assert fetch_count(counter) == 2
      assert MemoryCache.stats(cache) == %{get_count: 2, put_count: 0}
    end
  end

  describe "adapter failure degradation" do
    test "get failures degrade to origin fetch without failing requests", %{
      base_url: base_url,
      counter: counter,
      cache: cache
    } do
      plug_opts = ImagePlug.init(origin: base_url, cache: {MemoryCache, store: cache})
      params = %{"src" => "/image.png", "w" => "40"}

      for {fault, idx} <-
            Enum.with_index(
              [
                {:error, :timeout},
                {:raise, "boom"},
                {:exit, :noproc},
                {:throw, :bad_state},
                {:return, {:ok, %{binary: :corrupt, mime_type: "image/webp", metadata: %{}}}},
                {:return, {:ok, %{binary: "ok", mime_type: "image/webp", metadata: %{}}}},
                {:return,
                 {:ok, %{binary: "ok", mime_type: "", metadata: %{upscale_skipped: false}}}}
              ],
              1
            ) do
        MemoryCache.set_get_fault(cache, fault)
        conn = ImagePlug.call(conn(:get, "/", params), plug_opts)
        assert conn.status == 200
        assert fetch_count(counter) == idx
      end
    end

    test "put failures do not fail valid responses", %{
      base_url: base_url,
      counter: counter,
      cache: cache
    } do
      plug_opts = ImagePlug.init(origin: base_url, cache: {MemoryCache, store: cache})
      params = %{"src" => "/image.png", "w" => "40"}

      for {fault, idx} <-
            Enum.with_index(
              [
                {:error, :disk_full},
                {:raise, "write failed"},
                {:exit, :killed},
                {:throw, :overflow},
                {:return, :unexpected}
              ],
              1
            ) do
        MemoryCache.set_put_fault(cache, fault)
        conn = ImagePlug.call(conn(:get, "/", params), plug_opts)
        assert conn.status == 200
        assert fetch_count(counter) == idx
      end
    end
  end

  describe "authorization and validation before lookup" do
    test "denied origins, variants, and invalid params never touch the cache", %{
      base_url: base_url,
      counter: counter,
      cache: cache
    } do
      plug_opts =
        ImagePlug.init(
          origin: base_url,
          allowed_widths: [40],
          allowed_formats: [:webp],
          cache: {MemoryCache, store: cache}
        )

      # Disallowed origin
      assert ImagePlug.call(
               conn(:get, "/", %{"src" => "https://evil.example/image.png", "w" => "40"}),
               plug_opts
             ).status == 403

      # Disallowed width
      assert ImagePlug.call(conn(:get, "/", %{"src" => "/image.png", "w" => "80"}), plug_opts).status ==
               403

      # Disallowed format
      assert ImagePlug.call(
               conn(:get, "/", %{"src" => "/image.png", "w" => "40", "f" => "png"}),
               plug_opts
             ).status == 403

      # Invalid params
      assert ImagePlug.call(conn(:get, "/", %{"src" => "/image.png", "w" => "bad"}), plug_opts).status ==
               400

      assert ImagePlug.call(conn(:get, "/", %{}), plug_opts).status == 400

      assert fetch_count(counter) == 0
      assert MemoryCache.stats(cache) == %{get_count: 0, put_count: 0}
    end

    test "invalid or expired signatures never touch the cache and valid signed hits stay private",
         %{
           base_url: base_url,
           counter: counter,
           cache: cache
         } do
      plug_opts =
        ImagePlug.init(
          origin: base_url,
          signing: {__MODULE__, :signing_key},
          cache: {MemoryCache, store: cache}
        )

      valid_url =
        Signing.sign_url("/images/optimize", %{src: "/secret.png", w: 40},
          key_provider: {__MODULE__, :signing_key},
          expires_at: System.system_time(:second) + 300
        )

      expired_url =
        Signing.sign_url("/images/optimize", %{src: "/secret.png", w: 40},
          key_provider: {__MODULE__, :signing_key},
          expires_at: 1
        )

      # Populate cache via valid signed request
      conn1 = ImagePlug.call(conn(:get, valid_url), plug_opts)
      assert conn1.status == 200
      assert Plug.Conn.get_resp_header(conn1, "cache-control") == ["private, no-store"]
      assert fetch_count(counter) == 1
      assert MemoryCache.stats(cache) == %{get_count: 1, put_count: 1}

      # Valid signed cache hit keeps private, no-store
      conn2 = ImagePlug.call(conn(:get, valid_url), plug_opts)
      assert conn2.status == 200
      assert Plug.Conn.get_resp_header(conn2, "cache-control") == ["private, no-store"]
      assert fetch_count(counter) == 1
      assert MemoryCache.stats(cache) == %{get_count: 2, put_count: 1}

      # Expired and tampered requests are rejected BEFORE lookup
      assert ImagePlug.call(conn(:get, expired_url), plug_opts).status == 403
      assert ImagePlug.call(conn(:get, valid_url <> "x"), plug_opts).status == 403
      assert fetch_count(counter) == 1
      assert MemoryCache.stats(cache) == %{get_count: 2, put_count: 1}
    end

    test "direct Optimizer.process/2 validates dimensions before lookup", %{
      image_url: image_url,
      counter: counter,
      cache: cache
    } do
      assert {:error, {:bad_request, _}} =
               Optimizer.process(image_url, width: 0, cache: {MemoryCache, store: cache})

      assert fetch_count(counter) == 0
      assert MemoryCache.stats(cache) == %{get_count: 0, put_count: 0}
    end
  end

  describe "policy changes" do
    test "tightening allowlists denies previously cached variants without lookup", %{
      base_url: base_url,
      counter: counter,
      cache: cache
    } do
      params = %{"src" => "/image.png", "w" => "40"}

      # Initially allowed and cached
      conn1 =
        call_plug(conn(:get, "/", params),
          origin: base_url,
          allowed_widths: [40],
          cache: {MemoryCache, store: cache}
        )

      assert conn1.status == 200
      assert fetch_count(counter) == 1
      assert MemoryCache.stats(cache) == %{get_count: 1, put_count: 1}

      # Policy tightened: width 40 no longer allowed
      conn2 =
        call_plug(conn(:get, "/", params),
          origin: base_url,
          allowed_widths: [80],
          cache: {MemoryCache, store: cache}
        )

      assert conn2.status == 403
      assert fetch_count(counter) == 1
      assert MemoryCache.stats(cache) == %{get_count: 1, put_count: 1}
    end

    test "version and namespace changes bypass previous entries", %{
      base_url: base_url,
      counter: counter,
      cache: cache
    } do
      params = %{"src" => "/image.png", "w" => "40"}

      assert call_plug(conn(:get, "/", params),
               origin: base_url,
               cache: {MemoryCache, store: cache, namespace: "a", version: "1"}
             ).status == 200

      assert fetch_count(counter) == 1

      # New version misses
      assert call_plug(conn(:get, "/", params),
               origin: base_url,
               cache: {MemoryCache, store: cache, namespace: "a", version: "2"}
             ).status == 200

      assert fetch_count(counter) == 2

      # New namespace misses
      assert call_plug(conn(:get, "/", params),
               origin: base_url,
               cache: {MemoryCache, store: cache, namespace: "b", version: "2"}
             ).status == 200

      assert fetch_count(counter) == 3
    end

    test "current cache_control header is applied on cache hits", %{
      base_url: base_url,
      counter: counter,
      cache: cache
    } do
      params = %{"src" => "/image.png", "w" => "40"}

      conn1 =
        call_plug(conn(:get, "/", params),
          origin: base_url,
          cache_control: "public, max-age=60",
          cache: {MemoryCache, store: cache}
        )

      conn2 =
        call_plug(conn(:get, "/", params),
          origin: base_url,
          cache_control: "public, max-age=300",
          cache: {MemoryCache, store: cache}
        )

      assert conn1.status == 200
      assert conn2.status == 200
      assert Plug.Conn.get_resp_header(conn1, "cache-control") == ["public, max-age=60"]
      assert Plug.Conn.get_resp_header(conn2, "cache-control") == ["public, max-age=300"]
      assert fetch_count(counter) == 1
    end
  end
end
