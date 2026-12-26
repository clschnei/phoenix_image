defmodule PhoenixImage.Cache.FileTest do
  use ExUnit.Case, async: true
  import Plug.Test

  alias PhoenixImage.Cache.File, as: FileCache
  alias PhoenixImage.Optimizer
  alias PhoenixImage.Plug, as: ImagePlug

  defmodule CountingImageServer do
    use Plug.Router

    plug(:match)
    plug(:dispatch)

    get "/photo.png" do
      counter = conn.assigns.counter
      Agent.update(counter, &(&1 + 1))

      {:ok, image} = Image.new(64, 32, color: :green)
      {:ok, binary} = Image.write(image, :memory, suffix: ".png")

      conn
      |> Plug.Conn.put_resp_content_type("image/png")
      |> Plug.Conn.send_resp(200, binary)
    end

    match _ do
      Plug.Conn.send_resp(conn, 404, "Not Found")
    end

    def call(conn, counter: counter) do
      conn
      |> Plug.Conn.assign(:counter, counter)
      |> super([])
    end
  end

  setup do
    unique = System.unique_integer([:positive, :monotonic])
    dir = Path.join(System.tmp_dir!(), "phoenix_image_file_cache_test_#{unique}")
    File.mkdir_p!(dir)

    on_exit(fn ->
      # Restore write permissions in case a test made the directory read-only.
      _ = File.chmod(dir, 0o700)
      _ = File.rm_rf(dir)
    end)

    %{dir: dir}
  end

  defp sample_entry(body \\ "webp-bytes", mime_type \\ "image/webp", skipped \\ false) do
    %{
      binary: body,
      mime_type: mime_type,
      metadata: %{upscale_skipped: skipped}
    }
  end

  defp start_clock(initial_ms) do
    start_supervised!({Agent, fn -> initial_ms end})
  end

  defp advance_clock(clock, ms) do
    Agent.update(clock, &(&1 + ms))
  end

  defp clock_fn(clock) do
    fn -> Agent.get(clock, & &1) end
  end

  defp list_entry_files(dir) do
    Path.join([dir, "*", "*.pimg"]) |> Path.wildcard()
  end

  describe "storage layout and roundtrip" do
    test "stores entries under sharded digest-only filenames without raw keys", %{dir: dir} do
      key = "https://cdn.example.com/private/../../photo.jpg?token=top-secret"
      entry = sample_entry(<<0, 1, 2, 255>>, "image/png", true)

      assert :ok = FileCache.put(key, entry, dir: dir)
      assert {:ok, ^entry} = FileCache.get(key, dir: dir)

      path = FileCache.entry_path(dir, key)
      rel = Path.relative_to(path, dir)

      assert rel =~ ~r/\A[0-9a-f]{2}\/[0-9a-f]{64}\.pimg\z/
      refute rel =~ "top-secret"
      refute rel =~ "photo.jpg"
      refute rel =~ ".."
      assert File.exists?(path)
    end

    test "returns :miss for unknown keys", %{dir: dir} do
      assert :miss = FileCache.get("phoenix_image:v1:missing", dir: dir)
    end

    test "leaves no temporary files after a successful put", %{dir: dir} do
      assert :ok = FileCache.put("k1", sample_entry(), dir: dir)
      tmp_dir = Path.join(dir, ".tmp")
      assert File.ls!(tmp_dir) == []
    end

    test "supports overwriting an existing key atomically", %{dir: dir} do
      e1 = sample_entry("version-1", "image/webp", false)
      e2 = sample_entry("version-2-longer", "image/png", true)

      assert :ok = FileCache.put("k1", e1, dir: dir)
      assert {:ok, ^e1} = FileCache.get("k1", dir: dir)

      assert :ok = FileCache.put("k1", e2, dir: dir)
      assert {:ok, ^e2} = FileCache.get("k1", dir: dir)
    end
  end

  describe "expiry" do
    test "expires entries using explicit metadata timestamp and removes them on read", %{dir: dir} do
      clock = start_clock(10_000)
      opts = [dir: dir, ttl: 500, clock: clock_fn(clock)]
      entry = sample_entry("timed-data")

      assert :ok = FileCache.put("exp-key", entry, opts)
      assert {:ok, ^entry} = FileCache.get("exp-key", opts)

      advance_clock(clock, 499)
      assert {:ok, ^entry} = FileCache.get("exp-key", opts)

      advance_clock(clock, 1)
      assert :miss = FileCache.get("exp-key", opts)
      refute File.exists?(FileCache.entry_path(dir, "exp-key"))
    end

    test "entries with :infinity ttl do not expire", %{dir: dir} do
      clock = start_clock(1_000)
      opts = [dir: dir, ttl: :infinity, clock: clock_fn(clock)]
      entry = sample_entry("forever")

      assert :ok = FileCache.put("inf-key", entry, opts)
      advance_clock(clock, 10_000_000_000)
      assert {:ok, ^entry} = FileCache.get("inf-key", opts)
    end
  end

  describe "restart persistence" do
    test "entries persisted on disk are readable with fresh options and wall clock", %{dir: dir} do
      entry = sample_entry("persisted-bytes", "image/webp", true)
      opts_writer = [dir: dir, ttl: :timer.hours(1)]
      opts_reader = [dir: dir]

      assert :ok = FileCache.put("restart-key", entry, opts_writer)
      assert {:ok, ^entry} = FileCache.get("restart-key", opts_reader)
    end

    test "already-expired wall-clock entries are missed after restart", %{dir: dir} do
      past_clock = fn -> System.system_time(:millisecond) - 10_000 end
      entry = sample_entry("stale-after-restart")

      assert :ok = FileCache.put("stale-key", entry, dir: dir, ttl: 1_000, clock: past_clock)
      assert :miss = FileCache.get("stale-key", dir: dir)
      refute File.exists?(FileCache.entry_path(dir, "stale-key"))
    end
  end

  describe "capacity bounds and cleanup" do
    test "enforces max_entries bound on put", %{dir: dir} do
      opts = [dir: dir, max_entries: 3]

      for i <- 1..6 do
        assert :ok = FileCache.put("entry-#{i}", sample_entry("payload-#{i}"), opts)
      end

      assert length(list_entry_files(dir)) == 3
    end

    test "enforces max_bytes bound on put", %{dir: dir} do
      # Each entry header (31) + mime ("image/webp", 10) + body (200) = 241 bytes
      body = String.duplicate("a", 200)
      max_bytes = 241 * 2 + 10
      opts = [dir: dir, max_bytes: max_bytes]

      for i <- 1..5 do
        assert :ok = FileCache.put("bytes-#{i}", sample_entry(body), opts)
      end

      files = list_entry_files(dir)
      total = Enum.reduce(files, 0, fn path, acc -> acc + File.stat!(path).size end)

      assert length(files) == 2
      assert total <= max_bytes
    end

    test "skips storing an entry larger than max_bytes without evicting existing entries", %{
      dir: dir
    } do
      small = sample_entry("tiny")
      large = sample_entry(String.duplicate("x", 500))
      opts = [dir: dir, max_bytes: 120]

      assert :ok = FileCache.put("small", small, opts)
      assert {:error, :entry_too_large} = FileCache.put("large", large, opts)
      assert {:ok, ^small} = FileCache.get("small", opts)
      assert :miss = FileCache.get("large", opts)
    end

    test "cleanup removes expired, corrupt, and stale tmp files while keeping fresh tmp files", %{
      dir: dir
    } do
      now_ms = System.system_time(:millisecond)
      clock = start_clock(now_ms)

      # Live entry
      assert :ok =
               FileCache.put("live", sample_entry("ok"),
                 dir: dir,
                 ttl: 60_000,
                 clock: clock_fn(clock)
               )

      # Expired entry
      assert :ok =
               FileCache.put("expired", sample_entry("old"),
                 dir: dir,
                 ttl: 100,
                 clock: clock_fn(clock)
               )

      # Corrupt entry
      corrupt_path = FileCache.entry_path(dir, "corrupt")
      File.mkdir_p!(Path.dirname(corrupt_path))
      File.write!(corrupt_path, "not-a-valid-phximg-file")

      # Stale and fresh tmp files
      tmp_dir = Path.join(dir, ".tmp")
      File.mkdir_p!(tmp_dir)
      stale_tmp = Path.join(tmp_dir, "stale.tmp")
      fresh_tmp = Path.join(tmp_dir, "fresh.tmp")
      File.write!(stale_tmp, "partial")
      File.write!(fresh_tmp, "in-flight")
      File.touch!(stale_tmp, div(now_ms, 1_000) - 600)

      advance_clock(clock, 200)

      assert {:ok, stats} =
               FileCache.cleanup(dir: dir, clock: clock_fn(clock), tmp_max_age: :timer.minutes(5))

      assert stats.removed_expired == 1
      assert stats.removed_corrupt == 1
      assert stats.removed_tmp == 1
      assert stats.removed_evicted == 0
      assert stats.remaining_entries == 1
      assert stats.remaining_bytes > 0

      assert {:ok, _} = FileCache.get("live", dir: dir, clock: clock_fn(clock))
      refute File.exists?(corrupt_path)
      refute File.exists?(stale_tmp)
      assert File.exists?(fresh_tmp)
    end

    test "cleanup returns zero stats when root directory does not exist", %{dir: dir} do
      missing = Path.join(dir, "does-not-exist")

      assert {:ok,
              %{
                removed_expired: 0,
                removed_corrupt: 0,
                removed_evicted: 0,
                removed_tmp: 0,
                remaining_entries: 0,
                remaining_bytes: 0
              }} = FileCache.cleanup(dir: missing)
    end
  end

  describe "corrupt, truncated, and partial entries" do
    test "returns :miss and removes corrupt files", %{dir: dir} do
      entry = sample_entry("0123456789abcdef")

      cases = [
        {"empty", <<>>},
        {"bad-magic", "NOPE00" <> :binary.copy(<<0>>, 40)},
        {"bad-version", "PHXIMG" <> <<99>> <> :binary.copy(<<0>>, 40)},
        {"truncated", fn valid -> binary_part(valid, 0, div(byte_size(valid), 2)) end},
        {"trailing-garbage", fn valid -> valid <> "extra" end},
        {"bitflip-body",
         fn valid ->
           prefix = binary_part(valid, 0, byte_size(valid) - 1)
           last = :binary.last(valid)
           prefix <> <<Bitwise.bxor(last, 0xFF)>>
         end}
      ]

      for {name, payload} <- cases do
        key = "corrupt-#{name}"
        path = FileCache.entry_path(dir, key)
        assert :ok = FileCache.put(key, entry, dir: dir)

        corrupted =
          case payload do
            fun when is_function(fun, 1) -> fun.(File.read!(path))
            bin when is_binary(bin) -> bin
          end

        File.write!(path, corrupted)
        assert :miss = FileCache.get(key, dir: dir)
        refute File.exists?(path)
      end
    end
  end

  describe "concurrent readers, writers, and cleanup" do
    test "handles concurrent writers and readers on the same key without corrupt reads", %{
      dir: dir
    } do
      key = "hot-key"

      entries =
        for i <- 1..10,
            do:
              sample_entry(String.duplicate("#{rem(i, 10)}", 4096), "image/webp", rem(i, 2) == 0)

      expected_set = MapSet.new(entries)

      # Seed initial valid entry
      assert :ok = FileCache.put(key, hd(entries), dir: dir)

      writers =
        for i <- 1..20 do
          Task.async(fn ->
            entry = Enum.at(entries, rem(i, length(entries)))
            assert :ok = FileCache.put(key, entry, dir: dir)
          end)
        end

      readers =
        for _ <- 1..40 do
          Task.async(fn ->
            for _ <- 1..5 do
              case FileCache.get(key, dir: dir) do
                {:ok, entry} -> assert MapSet.member?(expected_set, entry)
                :miss -> :ok
              end
            end
          end)
        end

      Task.await_many(writers ++ readers, 10_000)

      assert {:ok, final} = FileCache.get(key, dir: dir)
      assert MapSet.member?(expected_set, final)
    end

    test "handles concurrent writers with max_entries and cleanup", %{dir: dir} do
      opts = [dir: dir, max_entries: 10]

      tasks =
        for i <- 1..30 do
          Task.async(fn ->
            assert :ok = FileCache.put("c-#{i}", sample_entry("data-#{i}"), opts)
          end)
        end

      cleaner =
        Task.async(fn ->
          for _ <- 1..5 do
            assert {:ok, _stats} = FileCache.cleanup(opts)
          end
        end)

      Task.await_many([cleaner | tasks], 10_000)
      assert {:ok, stats} = FileCache.cleanup(opts)
      assert stats.remaining_entries <= 10
    end
  end

  describe "unavailable storage and invalid options" do
    test "returns {:error, reason} for invalid options", %{dir: dir} do
      entry = sample_entry()

      assert {:error, :invalid_dir} = FileCache.get("k", [])
      assert {:error, :invalid_dir} = FileCache.put("k", entry, dir: "")
      assert {:error, :invalid_ttl} = FileCache.put("k", entry, dir: dir, ttl: 0)

      assert {:error, {:invalid_option, :max_entries}} =
               FileCache.put("k", entry, dir: dir, max_entries: 0)

      assert {:error, {:invalid_option, :max_bytes}} =
               FileCache.put("k", entry, dir: dir, max_bytes: -5)

      assert {:error, :invalid_entry} = FileCache.put("k", %{binary: "x"}, dir: dir)
      assert {:error, :invalid_args} = FileCache.get("k", [:not_a_kw])
      assert {:error, :invalid_args} = FileCache.put("k", entry, [:not_a_kw])
      assert {:error, :invalid_args} = FileCache.cleanup([:not_a_kw])
    end

    test "cleanup rejects symlinks in shard directories as corrupt without deleting their targets",
         %{dir: dir} do
      target = Path.join(dir, "outside.txt")
      File.write!(target, "keep-me")

      link_path = FileCache.entry_path(dir, "symlinked")
      File.mkdir_p!(Path.dirname(link_path))
      File.ln_s!(target, link_path)

      assert {:ok, stats} = FileCache.cleanup(dir: dir)
      assert stats.removed_corrupt == 1
      refute File.exists?(link_path)
      assert File.read!(target) == "keep-me"
    end

    test "returns {:error, :enotdir} when dir path points to a regular file", %{dir: dir} do
      file_path = Path.join(dir, "not-a-dir")
      File.write!(file_path, "regular file")

      assert {:error, :enotdir} = FileCache.put("k", sample_entry(), dir: file_path)
      assert {:error, :enotdir} = FileCache.get("k", dir: file_path)
      assert {:error, :enotdir} = FileCache.cleanup(dir: file_path)
    end

    test "returns {:error, :eacces} when cache directory is read-only (non-root)", %{dir: dir} do
      ro_dir = Path.join(dir, "readonly")
      File.mkdir_p!(ro_dir)
      File.chmod!(ro_dir, 0o500)

      on_exit(fn -> _ = File.chmod(ro_dir, 0o700) end)

      case FileCache.put("k", sample_entry(), dir: ro_dir) do
        {:error, reason} -> assert reason in [:eacces, :eperm, :erofs]
        # Running as root bypasses POSIX 0500 write restrictions; accept :ok there.
        :ok -> :ok
      end
    end
  end

  describe "Plug and Optimizer integration" do
    test "caches optimized images on disk and serves hits without refetching origin", %{dir: dir} do
      counter = start_supervised!({Agent, fn -> 0 end})

      server =
        start_supervised!(
          {Bandit, plug: {CountingImageServer, counter: counter}, ip: {127, 0, 0, 1}, port: 0}
        )

      {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(server)
      base_url = "http://localhost:#{port}"

      plug_opts =
        ImagePlug.init(
          origin: base_url,
          cache: {FileCache, dir: dir, ttl: :timer.hours(1), max_entries: 10}
        )

      params = %{"src" => "/photo.png?token=secret-query", "w" => "200", "f" => "png"}

      conn1 = ImagePlug.call(conn(:get, "/", params), plug_opts)
      conn2 = ImagePlug.call(conn(:get, "/", params), plug_opts)

      assert conn1.status == 200
      assert conn2.status == 200
      assert conn1.resp_body == conn2.resp_body
      assert Plug.Conn.get_resp_header(conn1, "content-type") == ["image/png; charset=utf-8"]
      assert Plug.Conn.get_resp_header(conn2, "content-type") == ["image/png; charset=utf-8"]
      assert Plug.Conn.get_resp_header(conn1, "x-phoenix-image-upscale") == ["skipped"]
      assert Plug.Conn.get_resp_header(conn2, "x-phoenix-image-upscale") == ["skipped"]
      assert Agent.get(counter, & &1) == 1

      files = list_entry_files(dir)
      assert length(files) == 1
      refute hd(files) =~ "secret-query"
      refute hd(files) =~ "photo.png"

      # Direct Optimizer call with the same cache dir also hits the persisted entry.
      assert {:ok, bin, "image/png", %{upscale_skipped: true}} =
               Optimizer.process(
                 base_url <> "/photo.png?token=secret-query",
                 width: 200,
                 format: :png,
                 cache: {FileCache, dir: dir}
               )

      assert bin == conn1.resp_body
      assert Agent.get(counter, & &1) == 1
    end
  end
end
