defmodule PhoenixImage.AdmissionTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias PhoenixImage.{Admission, Optimizer}

  @timeout 5_000
  @static_settings [:max_concurrent_jobs, :max_queued_jobs, :queue_timeout]
  @settings @static_settings ++ [:mode, :input_limits, :fetch, :processing]

  defmodule ImagePipeline do
    use Plug.Builder, copy_opts_to_assign: :image_options

    plug(:optimize_image)
    plug(:downstream)

    defp optimize_image(conn, _opts), do: PhoenixImage.Plug.call(conn, conn.assigns.image_options)

    defp downstream(conn, _opts), do: put_private(conn, :downstream_ran, true)
  end

  defmodule Upstream do
    import Plug.Conn

    def init(opts), do: opts

    def call(%{request_path: "/missing"} = conn, _opts), do: send_resp(conn, 404, "")
    def call(%{request_path: "/invalid"} = conn, _opts), do: send_resp(conn, 200, "not an image")

    def call(%{request_path: "/upstream-error"} = conn, _opts),
      do: send_resp(conn, 500, "Private upstream detail: status 404")

    def call(%{request_path: "/unreadable"} = conn, {_, image}) do
      # A PNG bit depth of zero passes the dimension probe but fails decoding.
      <<header::binary-size(24), _bit_depth, rest::binary>> = image
      send_resp(conn, 200, <<header::binary, 0, rest::binary>>)
    end

    def call(%{request_path: "/too-wide-for-webp"} = conn, _opts) do
      # WebP cannot encode a side longer than 16,383 pixels.
      image = Image.new!(16_384, 1, color: :red)
      send_resp(conn, 200, Image.write!(image, :memory, suffix: ".png"))
    end

    def call(%{request_path: "/chunks"} = conn, {_, image}) do
      conn = send_chunked(conn, 200)
      {:ok, conn} = chunk(conn, :binary.copy(<<0>>, 4096))
      {:ok, conn} = chunk(conn, image)
      conn
    end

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

  test "default startup settings" do
    assert %{max_concurrent_jobs: 2, max_queued_jobs: 20, queue_timeout: 5_000} =
             :sys.get_state(Admission)
  end

  @tag :source_authority
  test "rejects invalid authorities before admission or upstream requests", %{url: url} do
    %{host: host, port: port} = URI.parse(url)
    controller = Process.whereis(Admission)
    observe_messages(controller)

    max_label = String.duplicate("a", 63)
    long_host = Enum.join(List.duplicate(max_label, 4), ".")

    for source <- [
          "http:/image.png",
          "https:///image.png",
          "http://:#{port}/image.png",
          "https://./image.png",
          "https://.example.com/image.png",
          "https://images..example.com/image.png",
          "https://example.com../image.png",
          "https://#{max_label}a.example/image.png",
          "https://#{long_host}/image.png",
          "http://user:password@#{host}:#{port}/image.png",
          "http://@#{host}:#{port}/image.png",
          "http://#{host}\\:#{port}/image.png",
          "http://#{host} :#{port}/image.png",
          "http://#{host}%40:#{port}/image.png",
          "http://[#{host}]:#{port}/image.png",
          "http://[::1:#{port}/image.png",
          "http://[::1]suffix:#{port}/image.png",
          "http://::1:#{port}/image.png",
          "http://#{host}:/image.png",
          "http://#{host}:+#{port}/image.png",
          "http://#{host}:-1/image.png",
          "http://#{host}:0/image.png",
          "http://#{host}:65536/image.png",
          "http://#{host}:#{String.duplicate("9", 100)}/image.png",
          "http://#{host}:#{port}abc/image.png",
          "http://#{host}:#{port}:80/image.png",
          "https://cdn.example.com:abc/image.png",
          "//#{host}:#{port}abc/image.png",
          "//#{host}:#{port}/image.png",
          "///image.png",
          "/\\#{host}:#{port}/image.png",
          "image.png",
          "?src=/image.png"
        ] do
      assert plug_source(source, origin: url).status == 400, "expected HTTP 400 for #{source}"
    end

    refute_received {:system_input, ^controller, _}
    refute_received {:upstream, _, _}
  end

  @tag :source_authority
  test "fetches an authorized explicit port", %{url: url} do
    assert plug(url, "/image.png").status == 200
    assert_receive {:upstream, "/image.png", _}, @timeout

    %{host: host, port: port} = URI.parse(url)

    assert plug_source("HTTP://#{host}:000#{port}/another.png?label=a@b", origin: url).status ==
             200

    assert_receive {:upstream, "/another.png", _}, @timeout
  end

  @tag :source_authority
  test "denies unconfigured origins before admission even with matching request metadata", %{
    url: url
  } do
    %{host: host, port: port} = URI.parse(url)
    controller = Process.whereis(Admission)
    observe_messages(controller)

    for {source, opts} <- [
          {"/image.png", []},
          {"/image.png", [allowed_origins: [url]]},
          {url <> "/image.png", []},
          {"https://#{host}:#{port}/image.png", [origin: url]},
          {"http://#{host}/image.png", [origin: url]},
          {"http://localhost:#{port}/image.png", [origin: url]}
        ] do
      request =
        conn(:get, url <> "/images/optimize", %{"src" => source})
        |> put_req_header("forwarded", "host=#{host}:#{port};proto=http")
        |> put_req_header("x-forwarded-host", host)
        |> put_req_header("x-forwarded-proto", "http")
        |> put_req_header("x-forwarded-port", to_string(port))

      request = %{request | req_headers: [{"host", "#{host}:#{port}"} | request.req_headers]}

      assert %{status: 403} = PhoenixImage.Plug.call(request, PhoenixImage.Plug.init(opts))
    end

    refute_received {:system_input, ^controller, _}
    refute_received {:upstream, _, _}
  end

  @tag :source_authority
  @tag start_app: false
  test "compares normalized scheme, host and effective port" do
    opts = [
      origin: "http://127.0.0.1:80",
      allowed_origins: [
        "https://local.example",
        "http://127.0.0.1:1",
        "http://127.0.0.1:65535",
        "http://[::1]:80"
      ]
    ]

    for source <- [
          "http://127.0.0.1",
          "http://127.0.0.1:80",
          "http://127.0.0.1:1",
          "http://127.0.0.1:65535",
          "HTTPS://LOCAL.EXAMPLE:443",
          "https://local.example",
          "http://[0:0:0:0:0:0:0:1]"
        ] do
      assert plug_source(source, opts).status == 503
    end

    for source <- [
          "https://127.0.0.1",
          "http://local.example:443",
          "https://local.example:80",
          "https://local.example.",
          "https://other.local.example",
          "http://[::1]:81",
          "http://localhost",
          "http://image_store"
        ] do
      assert plug_source(source, opts).status == 403
    end

    refute_received {:upstream, _, _}
  end

  test "success and handled errors stop the image pipeline", %{url: url} do
    success = plug(url)
    assert %{status: 200, halted: true, resp_body: <<137, "PNG", _::binary>>} = success
    assert ["image/png" <> _] = get_resp_header(success, "content-type")
    assert get_resp_header(success, "cache-control") == ["public, max-age=31536000, immutable"]

    malformed =
      conn(:get, "/", %{"src" => "/image.png", "w" => "abc"})
      |> ImagePipeline.call(PhoenixImage.Plug.init(origin: url))

    assert %{status: 400, halted: true, resp_body: "Invalid parameters: Width (w)" <> _} =
             malformed

    denied =
      conn(:get, "/", %{"src" => "https://example.org/image.png"})
      |> ImagePipeline.call(PhoenixImage.Plug.init(origin: url))

    assert %{status: 403, halted: true, resp_body: "Forbidden: src origin not allowed"} = denied

    missing = plug(url, "/missing")

    assert %{status: 404, halted: true, resp_body: "Source image not found"} = missing

    for response <- [success, malformed, denied, missing] do
      refute response.private[:downstream_ran]
    end
  end

  @tag start_app: false
  test "denies disallowed variants before admission or fetching", %{url: url} do
    conn = conn(:get, "/", %{"src" => url <> "/denied", "w" => "9"})
    opts = PhoenixImage.Plug.init(origin: url, allowed_widths: [8])

    assert %{status: 403, resp_body: "Forbidden: w not allowed"} =
             PhoenixImage.Plug.call(conn, opts)

    refute_received {:upstream, "/denied", _}
  end

  @tag settings: [mode: :protected, input_limits: [max_output_dimension: 8]]
  test "allowed variants still respect protected output limits", %{url: url} do
    conn = conn(:get, "/", %{"src" => url <> "/allowed", "w" => "9"})
    opts = PhoenixImage.Plug.init(origin: url, allowed_widths: [9])

    assert PhoenixImage.Plug.call(conn, opts).status == 413
    refute_received {:upstream, "/allowed", _}
  end

  for mode <- [:static, :protected, :adaptive] do
    @tag settings: [mode: mode]
    test "#{mode} validates direct-call dimensions before fetching", %{url: url} do
      for dimension <- [-10_000, 0, 2.5, false, "2"] do
        assert {:error, {:bad_request, "Dimensions must be positive integers"}} =
                 Optimizer.process(url, width: dimension, height: 1000)

        assert {:error, {:bad_request, "Dimensions must be positive integers"}} =
                 Optimizer.process(url, height: dimension)
      end

      refute_received {:upstream, _, _}
    end

    @tag settings: [
           mode: mode,
           input_limits: [fetch_timeout: 250, max_dimension: 16_384, max_output_dimension: 16_384]
         ]
    test "#{mode} returns stable reasons and safe HTTP responses for shared failures", %{url: url} do
      previous_req_options = Req.default_options()
      on_exit(fn -> Req.default_options(previous_req_options) end)
      Req.default_options(Keyword.merge(previous_req_options, receive_timeout: 250, retry: false))

      for {path, reason, status, body} <- [
            {"/missing", :not_found, 404, "Source image not found"},
            {"/upstream-error", :fetch_failed, 502, "Source image fetch failed"},
            {"/unreadable", :invalid_image, 422, "Source image could not be read"}
          ] do
        assert {:error, ^reason} = optimize(url <> path)
        assert %{status: ^status, halted: true, resp_body: ^body} = response = plug(url, path)
        refute response.private[:downstream_ran]
        assert get_resp_header(response, "retry-after") == []
      end

      assert {:error, :fetch_timeout} = optimize(url <> "/hold/direct")
      assert_receive {:upstream, "/hold/direct", upstream}, @timeout
      send(upstream, :respond)

      assert %{status: 504, halted: true, resp_body: "Source image fetch timed out"} =
               plug(url, "/hold/http")

      assert_receive {:upstream, "/hold/http", upstream}, @timeout
      send(upstream, :respond)

      reason =
        case Vix.Vips.Foreign.find_save_buffer(".webp") do
          {:ok, _} -> :processing_failed
          {:error, _} -> :encoder_unavailable
        end

      assert {:error, ^reason} =
               Optimizer.process(url <> "/too-wide-for-webp", format: :webp)

      assert %{status: 500, halted: true, resp_body: "Image optimization failed"} =
               plug(url, "/too-wide-for-webp", "webp")

      assert {:ok, _, "image/png", _} = optimize(url)
    end
  end

  @tag settings: [mode: :static, input_limits: [max_output_dimension: 8]]
  test "static direct calls do not enforce the protected output cap", %{url: url} do
    assert {:ok, _, "image/png", _} = Optimizer.process(url, width: 9, format: :png)
  end

  test "static maps an HTTP/1 pool checkout timeout to the fetch timeout contract", %{url: url} do
    start_supervised!({Finch, name: CheckoutTestFinch, pools: %{default: [size: 1, count: 1]}})

    previous_req_options = Req.default_options()
    on_exit(fn -> Req.default_options(previous_req_options) end)

    Req.default_options(
      Keyword.merge(previous_req_options,
        finch: [name: CheckoutTestFinch, pool_timeout: 50],
        retry: false
      )
    )

    holder = Task.async(fn -> Req.get(url <> "/hold/checkout") end)
    assert_receive {:upstream, "/hold/checkout", upstream}, @timeout

    try do
      assert {:error, :fetch_timeout} = optimize(url <> "/checkout/direct")

      assert %{status: 504, halted: true, resp_body: "Source image fetch timed out"} =
               plug(url, "/checkout/http")

      refute_received {:upstream, _, _}
    after
      send(upstream, :respond)
    end

    assert {:ok, %{status: 200}} = Task.await(holder)
    assert {:ok, _, "image/png", _} = optimize(url)
  end

  test "static preserves unexpected Req exceptions", %{url: url} do
    request =
      Req.new(url: url)
      |> Req.Request.append_response_steps(
        unexpected_error: fn _ -> raise "unexpected response step error" end
      )

    assert_raise RuntimeError, "unexpected response step error", fn ->
      Optimizer.process(request)
    end
  end

  @tag settings: [
         mode: :protected,
         input_limits: [max_bytes: 4096, max_output_dimension: 8, fetch_timeout: 250]
       ]
  test "protected HTTP results, streaming, deadlines and recovery", %{url: url} do
    assert plug(url, "/missing").status == 404
    invalid = plug(url, "/invalid")
    assert %{status: 415, halted: true, resp_body: "Image error: unsupported_input"} = invalid
    refute invalid.private[:downstream_ran]
    assert plug(url, "/chunks").status == 413
    assert plug(url, "/hold/deadline").status == 504
    assert_receive {:upstream, "/hold/deadline", upstream}
    send(upstream, :respond)
    assert {:error, :output_limit} = Optimizer.process(url, width: 9)
    assert {:error, :output_limit} = Optimizer.process(url, width: 9, height: 6, fit: :crop)
    assert {:error, :output_limit} = Optimizer.process(url, height: 8, upscale: true)
    assert {:ok, _, "image/png", _} = optimize(url)
    assert :sys.get_state(PhoenixImage.Protected).jobs == %{}
  end

  @tag settings: [
         mode: :protected,
         input_limits: [max_bytes: 1024],
         fetch: [retained_bytes: 1024, max_queued: 0]
       ]
  test "retained capacity gates fetch independently of free slots", %{url: url} do
    task = Task.async(fn -> optimize(url <> "/hold/one") end)
    assert_receive {:upstream, _, pid}, @timeout
    assert_503(plug(url), "Image optimization queue full")
    send(pid, :respond)
    assert {:ok, _, _, _} = Task.await(task)
    assert {:ok, _, _, _} = optimize(url)
  end

  @tag settings: [
         mode: :protected,
         processing: [memory_budget: 100, max_queued: 1, queue_timeout: 250]
       ]
  test "processing FIFO reservations, overflow, timeout and worker exit", %{url: url} do
    observe_state()
    first = hold_processing(70)
    assert_receive {:processing, worker}, @timeout
    second = hold_processing(40)
    assert_receive %{reserved_bytes: 70, processing_waiting: 1, retained_bytes: 20}, @timeout
    assert {:error, :busy} = Task.await(hold_processing(10))
    assert plug(url).status == 413
    assert {:error, :queue_timeout} = Task.await(second)
    Process.exit(worker, :kill)
    assert {:error, :unavailable} = Task.await(first)
    assert :sys.get_state(PhoenixImage.Protected).jobs == %{}
  end

  @tag settings: [mode: :protected, processing: [max_concurrent: 2]]
  test "a lower target drains running work and caller exit releases reservations" do
    observe_state()
    first = hold_processing(10)
    assert_receive {:processing, one}, @timeout
    second = hold_processing(10)
    assert_receive {:processing, two}, @timeout
    :sys.replace_state(PhoenixImage.Protected, &put_in(&1.policy.target, 1))
    third = hold_processing(10)
    assert_receive %{processing_active: 2, processing_waiting: 1}, @timeout
    send(one, :finish)
    assert :done = Task.await(first)
    assert_receive %{processing_active: 1, processing_waiting: 1}, @timeout
    assert Process.alive?(two)
    Task.shutdown(second, :brutal_kill)
    assert_receive {:processing, three}, @timeout
    send(three, :finish)
    assert :done = Task.await(third)
    assert :sys.get_state(PhoenixImage.Protected).jobs == %{}
  end

  @tag settings: [mode: :protected]
  test "invalid reservations cannot reduce outstanding budgets" do
    for estimate <- [-1, 0, 1.5] do
      assert {:error, :memory_limit} = Task.await(hold_processing(estimate))
    end

    for bytes <- [-1, 0, 10_485_761] do
      assert {:error, :source_limit} =
               PhoenixImage.Protected.run(PhoenixImage.Protected, fn _, reserve ->
                 reserve.(bytes, 100)
               end)
    end

    assert :sys.get_state(PhoenixImage.Protected).jobs == %{}
  end

  @tag settings: [mode: :protected, processing: [memory_budget: 100]]
  test "a smaller reservation cannot jump the FIFO head" do
    observe_state()
    first = hold_processing(70)
    assert_receive {:processing, one}, @timeout
    second = hold_processing(90)
    assert_receive %{processing_waiting: 1}, @timeout
    third = hold_processing(20)
    assert_receive %{processing_waiting: 2}, @timeout
    send(one, :finish)
    assert :done = Task.await(first)
    assert_receive %{reserved_bytes: 90, processing_waiting: 1}, @timeout
    assert_receive {:processing, two}, @timeout
    send(two, :finish)
    assert :done = Task.await(second)
    assert_receive {:processing, three}, @timeout
    send(three, :finish)
    assert :done = Task.await(third)
  end

  @tag settings: [mode: :protected, fetch: [max_concurrent: 1, queue_timeout: 500]]
  test "fetch waiters expire or exit without starting a download", %{url: url} do
    observe_state()
    first = Task.async(fn -> optimize(url <> "/hold/first") end)
    assert_receive {:upstream, _, upstream}, @timeout
    abandoned = Task.async(fn -> optimize(url <> "/abandoned") end)
    assert_receive %{fetch_waiting: 1}, @timeout
    next = Task.async(fn -> optimize(url <> "/expires") end)
    assert_receive %{fetch_waiting: 2}, @timeout
    Task.shutdown(abandoned, :brutal_kill)
    assert_receive %{fetch_waiting: 1}, @timeout
    assert {:error, :queue_timeout} = Task.await(next)
    send(upstream, :respond)
    assert {:ok, _, _, _} = Task.await(first)
    refute_received {:upstream, _, _}
  end

  @tag settings: [mode: :protected, processing: [queue_timeout: 300]]
  test "a critical pause expires queued work and resumes after healthy samples" do
    observe_state()
    inject_sample(0, 0.01)
    assert_receive %{target: 0}, @timeout
    assert {:error, :queue_timeout} = Task.await(hold_processing(10))
    assert_receive %{target: 0, retained_bytes: 0, processing_waiting: 0}, @timeout
    next = hold_processing(10)
    assert_receive %{processing_waiting: 1, target: 0}, @timeout
    for i <- 1..5, do: inject_sample(i, 0.5)
    assert_receive {:processing, worker}, @timeout
    send(worker, :finish)
    assert :done = Task.await(next)
    assert :sys.get_state(PhoenixImage.Protected).jobs == %{}
  end

  @tag settings: [mode: :protected]
  test "a slow sample preserves successful completions until a fresh reading", %{url: url} do
    inject_sample(0, 0.5)
    assert {:ok, _, _, _} = optimize(url)
    ref = make_ref()
    :sys.replace_state(PhoenixImage.Protected, &%{&1 | sampler: %{ref: ref}})
    send(PhoenixImage.Protected, :tick)
    assert %{completions: 1} = :sys.get_state(PhoenixImage.Protected)

    send(
      PhoenixImage.Protected,
      {ref,
       {:ok,
        %{
          at: System.monotonic_time(:millisecond),
          capacity: 2,
          headroom: 500_000_000,
          free_ratio: 0.5,
          usage_us: 0
        }}}
    )

    assert %{completions: 0} = :sys.get_state(PhoenixImage.Protected)
  end

  defp inject_sample(i, ratio) do
    # Exercise the normal sample callback without consulting the test host.
    ref = make_ref()
    :sys.replace_state(PhoenixImage.Protected, &%{&1 | sampler: %{ref: ref}})
    at = System.monotonic_time(:millisecond) - 100 + i

    send(
      PhoenixImage.Protected,
      {ref, {:ok, %{at: at, capacity: 2, headroom: 500_000_000, free_ratio: ratio, usage_us: 0}}}
    )
  end

  @tag settings: [mode: :protected, processing: [max_concurrent: 1]]
  test "controller failure drains protected workers and releases waiting callers" do
    observe_state()
    first = hold_processing(10)
    assert_receive {:processing, worker}, @timeout
    ref = Process.monitor(worker)
    second = hold_processing(10)
    assert_receive %{processing_waiting: 1}, @timeout
    Process.exit(Process.whereis(PhoenixImage.Protected), :kill)
    assert {:error, :unavailable} = Task.await(first)
    assert {:error, :unavailable} = Task.await(second)
    assert_receive {:DOWN, ^ref, :process, ^worker, _}, @timeout
    Supervisor.which_children(PhoenixImage.Supervisor)
    assert :sys.get_state(PhoenixImage.Protected).jobs == %{}
  end

  defp observe_state do
    id = make_ref()
    :ok = :telemetry.attach(id, [:phoenix_image, :state], &__MODULE__.forward/4, self())
    on_exit(fn -> :telemetry.detach(id) end)
  end

  def forward(_, measurements, _, pid), do: send(pid, measurements)

  defp observe_job_events do
    id = make_ref()
    events = Enum.map([:admit, :complete, :reject], &[:phoenix_image, &1])
    :ok = :telemetry.attach_many(id, events, &__MODULE__.forward_job_event/4, self())
    on_exit(fn -> :telemetry.detach(id) end)
  end

  def forward_job_event([:phoenix_image, event], measurements, metadata, pid) do
    send(pid, {:job_event, event, measurements, metadata})
  end

  defp assert_static_admit do
    assert_receive {:job_event, :admit, measurements, meta}, @timeout
    assert meta == %{mode: :static, stage: :pipeline}
    assert %{wait_ms: wait_ms, estimated_bytes: 0} = measurements
    assert map_size(measurements) == 2
    assert is_integer(wait_ms) and wait_ms >= 0
  end

  defp assert_static_complete do
    assert_received {:job_event, :complete, measurements, meta}
    assert meta == %{mode: :static, stage: :pipeline}
    assert %{duration_ms: duration_ms} = measurements
    assert map_size(measurements) == 1
    assert is_integer(duration_ms) and duration_ms >= 0
  end

  defp assert_static_reject(reason) do
    assert_received {:job_event, :reject, measurements, meta}
    assert measurements == %{count: 1}
    assert meta == %{mode: :static, stage: :pipeline, reason: reason}
  end

  defp hold_processing(estimate) do
    parent = self()

    Task.async(fn ->
      PhoenixImage.Protected.run(PhoenixImage.Protected, fn _, reserve ->
        :ok = reserve.(10, estimate)
        send(parent, {:processing, self()})

        receive do
          :finish -> :done
        end
      end)
    end)
  end

  @tag settings: [max_concurrent_jobs: 2, max_queued_jobs: 2]
  test "two active jobs and a bounded FIFO queue shared by the optimizer and Plug", %{url: url} do
    controller = Process.whereis(Admission)
    observe_messages(controller)
    first = Task.async(fn -> optimize(url <> "/hold/first") end)
    assert_receive {:upstream, "/hold/first", first_upstream}, @timeout

    second = Task.async(fn -> optimize(url <> "/hold/second") end)
    assert_receive {:upstream, "/hold/second", second_upstream}, @timeout

    third = Task.async(fn -> optimize(url <> "/hold/third") end)
    {permit, _, _, _, timer} = assert_waiting(controller, third.pid)
    fourth = Task.async(fn -> plug(url, "/hold/fourth") end)
    assert_waiting(controller, fourth.pid)
    assert %{jobs: jobs, waiting: [_, _]} = :sys.get_state(controller)
    assert map_size(jobs) == 2
    refute_received {:upstream, "/hold/third", _}
    refute_received {:upstream, "/hold/fourth", _}

    assert {:error, :busy} = optimize(url <> "/rejected")
    assert_503(plug(url, "/also-rejected"), "Image optimization queue full")

    send(first_upstream, :respond)
    assert {:ok, _, "image/png", %{upscale_skipped: false}} = Task.await(first)
    assert_receive {:upstream, "/hold/third", third_upstream}, @timeout
    refute_received {:upstream, "/hold/fourth", _}

    # A timer already delivered when its waiter was promoted is harmless.
    send(controller, {:timeout, timer, permit})
    fifth = Task.async(fn -> optimize(url <> "/hold/fifth") end)
    assert_waiting(controller, fifth.pid)
    refute_received {:upstream, "/hold/fifth", _}

    send(second_upstream, :respond)
    assert {:ok, _, "image/png", _} = Task.await(second)
    assert_receive {:upstream, "/hold/fourth", fourth_upstream}, @timeout
    refute_received {:upstream, "/hold/fifth", _}

    send(third_upstream, :respond)
    assert {:ok, _, "image/png", _} = Task.await(third)
    assert_receive {:upstream, "/hold/fifth", fifth_upstream}, @timeout

    send(fourth_upstream, :respond)
    assert %{status: 200, halted: true} = Task.await(fourth)
    send(fifth_upstream, :respond)
    assert {:ok, _, "image/png", _} = Task.await(fifth)
    refute_received {:upstream, "/rejected", _}
    refute_received {:upstream, "/also-rejected", _}
  end

  @tag settings: [max_concurrent_jobs: 1, max_queued_jobs: 0]
  test "zero queue capacity rejects immediately when the sole permit is in use", %{url: url} do
    observe_job_events()
    task = Task.async(fn -> optimize(url <> "/hold") end)
    assert_receive {:upstream, "/hold", upstream}, @timeout
    assert_static_admit()

    assert_503(plug(url), "Image optimization queue full")
    assert_static_reject(:busy)
    refute_received {:job_event, _, _, _}
    refute_received {:upstream, "/next", _}

    send(upstream, :respond)
    assert {:ok, _, "image/png", _} = Task.await(task)
    assert_static_complete()
    assert %{status: 200, halted: true} = plug(url)
    assert_receive {:upstream, "/next", _}, @timeout
    assert_static_admit()
    assert_static_complete()
    refute_received {:job_event, _, _, _}
  end

  @tag settings: [max_concurrent_jobs: 1, max_queued_jobs: 1, queue_timeout: 300]
  test "queue expiry returns a controlled error, halts the Plug, and frees the queue position",
       %{url: url} do
    observe_job_events()
    active = Task.async(fn -> optimize(url <> "/hold") end)
    assert_receive {:upstream, "/hold", upstream}, @timeout
    assert_static_admit()

    assert {:error, :queue_timeout} = optimize(url <> "/expired")
    assert_static_reject(:queue_timeout)
    assert_503(plug(url, "/expired-plug"), "Image optimization queue wait expired")
    assert_static_reject(:queue_timeout)
    refute_received {:job_event, _, _, _}
    assert %{queue_timeout: 300, waiting: []} = :sys.get_state(Admission)

    send(upstream, :respond)
    assert {:ok, _, "image/png", _} = Task.await(active)
    assert {:ok, _, "image/png", _} = optimize(url <> "/next")
    assert_receive {:upstream, "/next", _}, @timeout
    refute_received {:upstream, "/expired", _}
    refute_received {:upstream, "/expired-plug", _}
  end

  @tag settings: [max_concurrent_jobs: 1, max_queued_jobs: 1]
  test "release skips an elapsed deadline before its timer is delivered", %{url: url} do
    observe_job_events()
    controller = Process.whereis(Admission)
    observe_messages(controller)
    active = Task.async(fn -> optimize(url <> "/hold") end)
    assert_receive {:upstream, "/hold", upstream}, @timeout
    assert_static_admit()
    expired = Task.async(fn -> optimize(url <> "/expired") end)
    {permit, from, job, _deadline, timer} = assert_waiting(controller, expired.pid)

    # Move the deadline into the past without delivering the timer.
    :sys.replace_state(controller, fn state ->
      %{state | waiting: [{permit, from, job, System.monotonic_time(:millisecond) - 1, timer}]}
    end)

    send(upstream, :respond)
    assert {:ok, _, "image/png", _} = Task.await(active)
    assert_static_complete()
    assert {:error, :queue_timeout} = Task.await(expired)
    assert_static_reject(:queue_timeout)
    assert %{waiting: []} = :sys.get_state(controller)

    # Simulate a request that already spent its entire budget in the mailbox.
    entered_at = System.monotonic_time(:millisecond) - 5_000

    assert {:error, :queue_timeout} =
             GenServer.call(
               controller,
               {:run, fn -> flunk("expired work started") end, entered_at}
             )

    assert_static_reject(:queue_timeout)
    refute_received {:job_event, _, _, _}
    assert {:ok, _, "image/png", _} = optimize(url <> "/next")
    refute_received {:upstream, "/expired", _}
  end

  @tag settings: [max_concurrent_jobs: 1, max_queued_jobs: 1]
  test "a terminated waiter frees its position and never starts work", %{url: url} do
    controller = Process.whereis(Admission)
    observe_messages(controller)
    active = Task.async(fn -> optimize(url <> "/hold") end)
    assert_receive {:upstream, "/hold", upstream}, @timeout
    {owner, monitor} = spawn_monitor(fn -> optimize(url <> "/cancelled") end)
    {permit, _, _, _, timer} = assert_waiting(controller, owner)

    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :killed}, @timeout
    assert_receive {:system_input, ^controller, {:DOWN, ^permit, :process, ^owner, :killed}}
    assert %{waiting: []} = :sys.get_state(controller)

    replacement = Task.async(fn -> optimize(url <> "/next") end)
    assert_waiting(controller, replacement.pid)
    send(controller, {:timeout, timer, permit})
    send(upstream, :respond)

    assert {:ok, _, "image/png", _} = Task.await(active)
    assert {:ok, _, "image/png", _} = Task.await(replacement)
    refute_received {:upstream, "/cancelled", _}
  end

  @tag settings: [max_concurrent_jobs: 1, max_queued_jobs: 0]
  test "fetch errors, decode errors, and exceptions release the permit", %{url: url} do
    observe_job_events()
    controller = Process.whereis(Admission)

    assert {:error, :not_found} = optimize(url <> "/missing")
    assert_static_admit()
    assert_static_reject(:not_found)
    assert {:error, :invalid_image} = optimize(url <> "/invalid")
    assert_static_admit()
    assert_static_reject(:invalid_image)

    source =
      Req.new(url: url)
      |> Req.Request.prepend_request_steps(fail: fn _request -> raise "execution failed" end)

    assert_raise RuntimeError, "execution failed", fn -> optimize(source) end
    assert_static_admit()
    assert_static_reject(:processing_failed)

    assert {:ok, _, "image/png", _} = optimize(url <> "/next")
    assert_static_admit()
    assert_static_complete()
    refute_received {:job_event, _, _, _}
    assert Process.whereis(Admission) == controller
  end

  test "a supervised job can use the optimizer caller's private Req stub",
       %{image: image, url: url} do
    Req.Test.expect(__MODULE__, fn conn -> send_resp(conn, 200, image) end)
    source = Req.new(url: url <> "/stubbed", plug: {Req.Test, __MODULE__})

    assert {:ok, _, "image/png", _} = Task.await(Task.async(fn -> optimize(source) end))
    assert :ok = Req.Test.verify!(__MODULE__)
    refute_received {:upstream, "/stubbed", _}
  end

  @tag settings: [max_concurrent_jobs: 1, max_queued_jobs: 0]
  test "caller death reclaims capacity and stale messages cannot release the next permit",
       %{image: image, url: url} do
    controller = Process.whereis(Admission)
    observe_messages(controller)
    source = held_source(url, image)
    {owner, owner_ref} = spawn_monitor(fn -> optimize(source) end)
    assert_receive {:executing, worker}, @timeout

    %{jobs: jobs} = :sys.get_state(controller)
    [{permit, {{^owner, _}, ^worker, worker_ref}}] = Map.to_list(jobs)

    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^owner_ref, :process, ^owner, :killed}, @timeout
    worker_down = {{:worker_down, permit}, worker_ref, :process, worker, :killed}
    assert_receive {:system_input, ^controller, ^worker_down}, @timeout

    next = Task.async(fn -> optimize(source) end)
    assert_receive {:executing, next_worker}, @timeout

    send(controller, worker_down)
    send(controller, {:DOWN, permit, :process, owner, :killed})
    send(controller, {:finished, permit, {:error, "late completion"}, 0})
    assert {:error, :busy} = optimize(url <> "/next")
    refute_received {:upstream, "/next", _}

    send(next_worker, :respond)
    assert {:ok, _, "image/png", _} = Task.await(next)
  end

  @tag settings: [max_concurrent_jobs: 1]
  test "controller crash interrupts old work before supervised admission reopens",
       %{image: image, url: url} do
    parent = Process.whereis(PhoenixImage.Supervisor)
    controller = Process.whereis(Admission)
    observe_messages(parent)
    observe_messages(controller)
    source = held_source(url, image)
    task = Task.async(fn -> optimize(source) end)
    assert_receive {:executing, worker}, @timeout
    monitor = monitor_held_worker(worker)
    queued = Task.async(fn -> optimize(url <> "/queued") end)
    assert_waiting(controller, queued.pid)

    :ok = :sys.suspend(parent)

    try do
      ref = Process.monitor(controller)
      Process.exit(controller, :kill)
      assert_receive {:DOWN, ^ref, :process, ^controller, :killed}, @timeout
      assert Process.alive?(worker)
      assert {:error, :unavailable} = optimize(url <> "/next")
      assert {:error, :unavailable} = Task.await(task)
      assert {:error, :unavailable} = Task.await(queued)
      assert_503(plug(url), "Image optimization unavailable")
      refute_received {:upstream, "/next", _}
    after
      :ok = :sys.resume(parent)
    end

    assert_receive {:system_input, ^parent, {:EXIT, ^controller, :killed}}, @timeout
    assert_receive {:DOWN, ^monitor, :process, ^worker, _reason}, @timeout

    assert_restarted(parent, controller)
    assert {:ok, _, "image/png", _} = optimize(url <> "/next")
    refute_received {:upstream, "/queued", _}
  end

  @tag settings: [max_concurrent_jobs: 1]
  test "worker supervisor failure also drains old work", %{image: image, url: url} do
    parent = Process.whereis(PhoenixImage.Supervisor)
    controller = Process.whereis(Admission)
    jobs = Process.whereis(PhoenixImage.Jobs)
    observe_messages(parent)

    source = held_source(url, image)
    task = Task.async(fn -> optimize(source) end)
    assert_receive {:executing, worker}, @timeout
    monitor = monitor_held_worker(worker)

    Process.exit(jobs, :kill)
    assert_receive {:system_input, ^parent, {:EXIT, ^jobs, :killed}}, @timeout
    assert {:error, :unavailable} = Task.await(task)
    assert_restarted(parent, controller)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, @timeout
    assert {:ok, _, "image/png", _} = optimize(url <> "/next")
  end

  @tag start_app: false
  test "rejects invalid startup configuration" do
    for key <- @static_settings,
        value <- [-1, 2.0, "2", nil] ++ if(key == :max_queued_jobs, do: [], else: [0]) do
      Application.put_env(:phx_image, key, value)

      assert {:error, {reason, {PhoenixImage.Application, :start, [:normal, []]}}} =
               Application.start(:phx_image)

      requirement = if key == :max_queued_jobs, do: "non-negative", else: "positive"
      assert reason =~ "#{key} must be a #{requirement} integer"
      assert Process.whereis(Admission) == nil
      Application.delete_env(:phx_image, key)
    end
  end

  defp assert_waiting(controller, owner) do
    assert_receive {:system_input, ^controller, {:"$gen_call", {^owner, _}, {:run, _, _}}},
                   @timeout

    assert %{waiting: waiting} = :sys.get_state(controller)
    assert waiter = Enum.find(waiting, fn {_, {pid, _}, _, _, _} -> pid == owner end)
    waiter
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

  defp monitor_held_worker(worker) do
    ref = Process.monitor(worker)
    # Synchronize with the worker before a different process initiates shutdown.
    # Otherwise the exit signal can overtake the monitor and yield :noproc.
    assert {:monitored_by, monitors} = Process.info(worker, :monitored_by)
    assert self() in monitors
    ref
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

  defp plug(url, path \\ "/next", format \\ "png") do
    plug_source(url <> path, [origin: url], format)
  end

  defp plug_source(source, opts, format \\ "png") do
    conn(:get, "/", %{"src" => source, "f" => format})
    |> ImagePipeline.call(PhoenixImage.Plug.init(opts))
  end

  defp assert_503(conn, body) do
    assert %{status: 503, halted: true, resp_body: ^body} = conn
    refute conn.private[:downstream_ran]
    assert get_resp_header(conn, "retry-after") == ["1"]
    assert get_resp_header(conn, "cache-control") == ["no-store"]
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
  end
end
