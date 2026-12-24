defmodule PhoenixImage.ProtectionTest do
  use ExUnit.Case, async: true
  alias PhoenixImage.{Download, Limits, Probe, Resources, Policy}

  setup do
    {:ok, config} = Limits.load([])
    %{limits: config.input_limits, config: Map.put(config, :mode, :adaptive)}
  end

  test "invalid limits fail before admission starts" do
    for opts <- [
          [fetch: [max_queued: -1]],
          [processing: [queue_timeout: 0]],
          [fetch: [retained_bytes: 20]],
          [input_limits: [unknown: 1]],
          [fetch: false]
        ] do
      assert {:error, _} = Limits.load(opts)
    end
  end

  test "rejects advertised size before data and counts chunks independently of headers", %{
    limits: limits
  } do
    limits = %{limits | max_bytes: 5}

    assert {:halt, {:error, :source_limit}} =
             Download.consume({:headers, [{"content-length", "6"}]}, {<<>>, nil}, limits)

    for headers <- [[], [{"content-length", "1"}]] do
      {:cont, acc} = Download.consume({:headers, headers}, {<<>>, nil}, limits)
      {:cont, acc} = Download.consume({:data, "12345"}, acc, limits)
      assert {:halt, {:error, :source_limit}} = Download.consume({:data, "6"}, acc, limits)
    end
  end

  test "real files, truncated probes, side and pixel caps", %{limits: limits} do
    image = Image.new!(40, 20, color: :green)

    for suffix <- [".png", ".jpg", ".webp"] do
      {:ok, body} = Image.write(image, :memory, suffix: suffix)
      assert {:ok, {40, 20}} = Probe.read(body, limits)
      assert {:error, :invalid_metadata} = Probe.read(body, %{limits | probe_bytes: 12})
      assert {:error, :source_limit} = Probe.read(body, %{limits | max_pixels: 799})
      assert {:error, :source_limit} = Probe.read(body, %{limits | max_dimension: 39})
    end
  end

  test "rejects animated and multipage headers", %{limits: l} do
    for data <- [
          <<"RIFF", 0::32, "WEBPVP8X", 10::little-32, 2, 0::72>>,
          <<137, "PNG\r\n", 26, 10, 13::32, "IHDR", 1::32, 1::32, 0::72, 8::32, "acTL">>,
          <<255, 216, 255, 226, 6::16, "MPF", 0>>,
          "GIF89a"
        ] do
      assert {:error, :unsupported_input} = Probe.read(data, l)
    end
  end

  test "rejects deferred input formats and malformed metadata in protected probe", %{limits: l} do
    malformed_samples = [
      # Truncated/malformed ISOBMFF AVIF & HEIC headers
      <<0, 0, 0, 20, "ftyp", "avif", 0, 0, 0, 0, "mif1">>,
      <<0, 0, 0, 20, "ftyp", "avis", 0, 0, 0, 0, "msf1">>,
      <<0, 0, 0, 20, "ftyp", "heic", 0, 0, 0, 0, "mif1">>,
      # Invalid zero-length / oversized box size in ISOBMFF
      <<0, 0, 0, 0, "ftyp", "avif">>,
      # GIF with truncated screen descriptor and TIFF with out-of-range IFD offset
      <<"GIF87a", 40::little-16>>,
      <<"II", 42::little-16, 0xFFFFFFFF::little-32>>,
      <<"MM", 42::big-16, 0xFFFFFFFF::big-32>>,
      # SVG and BMP headers
      "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"40\" height=\"20\"></svg>",
      <<"BM", 0::little-32, 0::32, 54::little-32>>
    ]

    for data <- malformed_samples do
      assert {:error, :unsupported_input} = Probe.read(data, l)
    end

    # Representative encoded payloads (single-page and multi-page) produced by local libvips
    image = Image.new!(40, 20, color: :blue)
    f1 = Image.new!(40, 20, color: :red)
    f2 = Image.new!(40, 20, color: :blue)

    # across: 1 stacks vertically into a 40x40 image with page-height: 20 (two 40x20 pages)
    {:ok, two_page} =
      Image.join!([f1, f2], across: 1)
      |> Vix.Vips.Image.mutate(fn mut ->
        Vix.Vips.MutableImage.set(mut, "page-height", :gint, 20)
      end)

    for suffix <- [".avif", ".gif", ".tiff"], img <- [image, two_page] do
      assert {:ok, body} = Image.write(img, :memory, suffix: suffix)
      assert {:error, :unsupported_input} = Probe.read(body, l)
    end
  end

  test "nested cgroup v2 quota, affinity, RSS and tightest memory constraint" do
    files = %{
      "/proc/self/cgroup" => "0::/parent/child\n",
      "/proc/self/status" => "VmRSS: 123 kB\nCpus_allowed_list: 0-1,4\n",
      "/proc/meminfo" => "MemAvailable: 700 kB\nMemTotal: 1000 kB\n",
      "/sys/fs/cgroup/parent/child/cpuset.cpus.effective" => "0-3,5",
      "/sys/fs/cgroup/parent/child/cpu.stat" => "usage_usec 500",
      "/sys/fs/cgroup/parent/child/cpu.max" => "max 100000",
      "/sys/fs/cgroup/parent/child/memory.max" => "max",
      "/sys/fs/cgroup/parent/cpu.max" => "150000 100000",
      "/sys/fs/cgroup/parent/memory.max" => "1000000",
      "/sys/fs/cgroup/parent/memory.current" => "800000"
    }

    read = fn path ->
      Map.get_lazy(files, path, fn ->
        raise File.Error, reason: :enoent, action: "read", path: path
      end)
    end

    assert {:ok, %{capacity: 1.5, headroom: 200_000, free_ratio: 0.2, rss: 125_952}} =
             Resources.read(read)

    constrained =
      Map.merge(files, %{
        "/sys/fs/cgroup/cpu.max" => "50000 100000",
        "/sys/fs/cgroup/memory.max" => "500000",
        "/sys/fs/cgroup/memory.current" => "450000"
      })

    assert {:ok, %{capacity: 0.5, headroom: 50_000, free_ratio: 0.1}} =
             Resources.read(&Map.fetch!(constrained, &1))

    assert {:error, :unavailable} =
             Resources.read(fn
               "/sys/fs/cgroup/cpu.max" = path ->
                 raise File.Error, reason: :eacces, action: "read", path: path

               path ->
                 read.(path)
             end)

    assert {:error, :unsupported_cgroup} = Resources.read(fn _ -> "1:cpu:/" end)

    assert {:error, :unavailable} =
             Resources.read(fn path ->
               raise File.Error, reason: :enoent, action: "read", path: path
             end)
  end

  test "CPU pressure breaks the healthy completion window and quota cuts restart cooldown", %{
    config: config
  } do
    step = fn p, t, capacity, usage, completed ->
      sample = %{
        at: t * 1000,
        capacity: capacity,
        usage_us: usage,
        headroom: 500_000_000,
        free_ratio: 0.5
      }

      Policy.step(p, {:ok, sample}, sample.at, true, completed, config.processing)
    end

    p = step.(Policy.new(config), 1, 2, 0, 1)
    p = step.(p, 2, 2, 2_000_000, 0)
    assert p.reason == :pressure
    p = Enum.reduce(3..5, p, fn t, p -> step.(p, t, 2, 2_000_000, 0) end)
    assert p.target == 1
    p = step.(p, 6, 2, 2_000_000, 1)
    assert p.target == 2
    pressure = step.(p, 7, 2, 4_000_000, 0)
    assert pressure.target == 2
    assert step.(pressure, 8, 2, 6_000_000, 0).target == 1
    p = step.(p, 7, 0.5, 2_000_000, 0)
    assert %{target: 1, reason: :cpu_ceiling, cooldown: 5} = p
    p = Enum.reduce(8..11, p, fn t, p -> step.(p, t, 2, 2_000_000, 1) end)
    assert p.target == 1
    assert step.(p, 12, 2, 2_000_000, 1).target == 2
  end

  test "demand, sustained pressure, critical pause, cooldown and fallback", %{config: config} do
    p = Policy.new(config)
    sample = %{capacity: 4, headroom: 500_000_000, usage_us: 0, free_ratio: 0.5, at: 0}

    step = fn p, t, free ->
      Policy.step(
        p,
        {:ok, %{sample | at: t * 1000, free_ratio: free}},
        t * 1000,
        true,
        1,
        config.processing
      )
    end

    idle =
      Enum.reduce(1..5, p, fn t, p ->
        Policy.step(p, {:ok, %{sample | at: t}}, t, false, 1, config.processing)
      end)

    assert idle.target == 1
    p = Enum.reduce(1..3, p, &step.(&2, &1, 0.5))
    assert %{target: 2, budget: 250_000_000} = p
    assert step.(p, 4, 0.1).target == 2
    assert step.(step.(p, 4, 0.1), 5, 0.1).target == 1
    paused = step.(p, 4, 0.01)
    assert paused.target == 0
    recovering = Enum.reduce(5..8, paused, &step.(&2, &1, 0.5))
    assert recovering.target == 0
    assert step.(recovering, 9, 0.5).target == 1

    assert %{reason: :stale, target: 1} =
             Policy.step(p, {:ok, sample}, 4000, true, 1, config.processing)

    for reason <- [:unsupported_platform, :unavailable] do
      assert %{reason: ^reason, target: 1} =
               Policy.step(p, {:error, reason}, 4000, true, 1, config.processing)
    end
  end
end
