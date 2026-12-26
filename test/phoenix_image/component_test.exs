defmodule PhoenixImage.ComponentTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  import Plug.Conn
  import Plug.Test

  alias PhoenixImage.Component

  defmodule MockImageServer do
    use Plug.Router

    plug(:match)
    plug(:dispatch)

    get "/image.png" do
      {:ok, image} = Image.new(200, 100, color: :red)
      {:ok, binary} = Image.write(image, :memory, suffix: ".png")

      conn
      |> put_resp_content_type("image/png")
      |> send_resp(200, binary)
    end

    get "/medium.png" do
      {:ok, image} = Image.new(500, 250, color: :green)
      {:ok, binary} = Image.write(image, :memory, suffix: ".png")

      conn
      |> put_resp_content_type("image/png")
      |> send_resp(200, binary)
    end

    get "/large.png" do
      {:ok, image} = Image.new(1600, 800, color: :blue)
      {:ok, binary} = Image.write(image, :memory, suffix: ".png")

      conn
      |> put_resp_content_type("image/png")
      |> send_resp(200, binary)
    end

    get "/tall.png" do
      {:ok, image} = Image.new(200, 8000, color: :yellow)
      {:ok, binary} = Image.write(image, :memory, suffix: ".png")

      conn
      |> put_resp_content_type("image/png")
      |> send_resp(200, binary)
    end

    get "/query-image.png" do
      if conn.query_string == "album=summer&v=2" do
        {:ok, image} = Image.new(200, 100, color: :blue)
        {:ok, binary} = Image.write(image, :memory, suffix: ".png")

        conn
        |> put_resp_content_type("image/png")
        |> send_resp(200, binary)
      else
        send_resp(conn, 404, "Query mismatch: #{conn.query_string}")
      end
    end

    get "/avatar-large.png" do
      {:ok, image} = Image.new(256, 256, color: :blue)
      {:ok, binary} = Image.write(image, :memory, suffix: ".png")

      conn
      |> put_resp_content_type("image/png")
      |> send_resp(200, binary)
    end

    get "/avatar-small.png" do
      {:ok, image} = Image.new(96, 96, color: :green)
      {:ok, binary} = Image.write(image, :memory, suffix: ".png")

      conn
      |> put_resp_content_type("image/png")
      |> send_resp(200, binary)
    end

    get "/avatar-tiny.png" do
      {:ok, image} = Image.new(64, 64, color: :red)
      {:ok, binary} = Image.write(image, :memory, suffix: ".png")

      conn
      |> put_resp_content_type("image/png")
      |> send_resp(200, binary)
    end

    match _ do
      send_resp(conn, 404, "Not Found")
    end
  end

  setup_all do
    server = start_supervised!({Bandit, plug: MockImageServer, ip: {127, 0, 0, 1}, port: 0})

    {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(server)

    %{
      port: port,
      image_url: "http://localhost:#{port}/image.png",
      medium_image_url: "http://localhost:#{port}/medium.png",
      large_image_url: "http://localhost:#{port}/large.png",
      tall_image_url: "http://localhost:#{port}/tall.png",
      avatar_large_url: "http://localhost:#{port}/avatar-large.png",
      avatar_small_url: "http://localhost:#{port}/avatar-small.png",
      avatar_tiny_url: "http://localhost:#{port}/avatar-tiny.png"
    }
  end

  setup do
    old = Application.get_env(:phx_image, :image_component)

    Application.put_env(:phx_image, :image_component,
      optimize_path: "/images/optimize",
      device_sizes: [320, 640, 1024],
      image_sizes: [16, 32, 64, 128],
      allowed_hosts: ["localhost"]
    )

    on_exit(fn ->
      if is_nil(old) do
        Application.delete_env(:phx_image, :image_component)
      else
        Application.put_env(:phx_image, :image_component, old)
      end
    end)

    :ok
  end

  test "renders next-like img attrs and optimized src/srcset", %{image_url: image_url} do
    html =
      render_component(&Component.image/1,
        src: image_url,
        alt: "Red box",
        width: 200,
        height: 100,
        intrinsic_width: 200,
        intrinsic_height: 100,
        sizes: "100vw"
      )

    assert html =~ ~s(src="/images/optimize?)
    assert html =~ ~s(alt="Red box")
    assert html =~ ~s(width="200")
    assert html =~ ~s(height="100")
    assert html =~ ~s(srcset=")
  end

  test "generated src URL resolves through plug pipeline", %{port: port, image_url: image_url} do
    attrs =
      Component.image_attrs(
        src: image_url,
        alt: "Red box",
        width: 120,
        height: 60,
        quality: 70
      )

    conn = run_optimize_request(attrs.src, port)

    assert conn.status == 200
    assert get_resp_header(conn, "content-type") |> hd() |> String.starts_with?("image/")
    {:ok, image} = Image.from_binary(conn.resp_body)
    assert Image.width(image) == 120
    assert Image.height(image) == 60
  end

  test "fill disallows width/height", %{image_url: image_url} do
    for extra <- [
          [width: 100],
          [height: 50],
          [width: 100, height: 50],
          [width: 0],
          [rest: %{width: 100}],
          [rest: %{height: 50}],
          [rest: %{"width" => 100}],
          [rest: %{"height" => 50}]
        ] do
      assert_raise ArgumentError, "fill=true cannot be used with width/height", fn ->
        Component.image_attrs([src: image_url, alt: "Red box", fill: true] ++ extra)
      end
    end

    attrs =
      Component.image_attrs(
        src: image_url,
        alt: "Red box",
        fill: true,
        width: nil,
        height: nil,
        rest: %{width: nil}
      )

    refute Map.has_key?(attrs, :width)
    refute Map.has_key?(attrs, :height)
  end

  test "fill applies default inline style contract and omits dimensions", %{
    image_url: image_url
  } do
    default_style =
      "position: absolute; inset: 0; width: 100%; height: 100%; object-fit: cover;"

    attrs = Component.image_attrs(src: image_url, alt: "Hero", fill: true)

    assert attrs.style == default_style
    refute Map.has_key?(attrs, :width)
    refute Map.has_key?(attrs, :height)

    unoptimized =
      Component.image_attrs(src: image_url, alt: "Hero", fill: true, unoptimized: true)

    assert unoptimized.src == image_url
    assert unoptimized.style == default_style

    html =
      render_component(&Component.image/1,
        src: image_url,
        alt: "Hero",
        fill: true,
        intrinsic_width: 200,
        intrinsic_height: 100,
        sizes: "100vw"
      )

    assert html =~ ~s(style="#{default_style}")
    refute html =~ ~s( width=")
    refute html =~ ~s( height=")
  end

  test "fill preserves user class and merges style overrides without clobbering defaults", %{
    image_url: image_url
  } do
    html =
      render_component(&Component.image/1,
        src: image_url,
        alt: "Diagram",
        fill: true,
        class: "rounded-lg bg-slate-50",
        style: "OBJECT-FIT: contain; object-position: top center; border-radius: 8px;"
      )

    assert html =~ ~s(class="rounded-lg bg-slate-50")

    assert html =~
             ~s(style="position: absolute; inset: 0; width: 100%; height: 100%; object-fit: contain; object-position: top center; border-radius: 8px;")

    string_key_attrs =
      Component.image_attrs(
        src: image_url,
        alt: "Diagram",
        fill: true,
        rest: %{
          "style" => "object-fit: scale-down;; background: url(data:image/png;base64,abc);",
          class: "card-img"
        }
      )

    assert string_key_attrs.class == "card-img"
    refute Map.has_key?(string_key_attrs, "style")

    assert string_key_attrs.style ==
             "position: absolute; inset: 0; width: 100%; height: 100%; object-fit: scale-down; background: url(data:image/png;base64,abc);"

    for empty_style <- [nil, "", "   ;  "] do
      attrs =
        Component.image_attrs(
          src: image_url,
          alt: "Hero",
          fill: true,
          rest: %{style: empty_style}
        )

      assert attrs.style ==
               "position: absolute; inset: 0; width: 100%; height: 100%; object-fit: cover;"
    end

    assert_raise ArgumentError, "style must be a string, got: 123", fn ->
      Component.image_attrs(src: image_url, alt: "Hero", fill: true, rest: %{style: 123})
    end

    custom_props =
      Component.image_attrs(
        src: image_url,
        alt: "Hero",
        fill: true,
        rest: %{
          style: "--Bg: #fff; --bg: #000; --Label: \"a\\\";b\"; OBJECT-FIT: contain;"
        }
      )

    assert custom_props.style ==
             "position: absolute; inset: 0; width: 100%; height: 100%; object-fit: contain; --Bg: #fff; --bg: #000; --Label: \"a\\\";b\";"

    mixed_keys =
      Component.image_attrs(
        src: image_url,
        alt: "Hero",
        fill: true,
        rest: %{"style" => "object-fit: none;", style: nil}
      )

    refute Map.has_key?(mixed_keys, "style")

    assert mixed_keys.style ==
             "position: absolute; inset: 0; width: 100%; height: 100%; object-fit: none;"
  end

  test "non-fill mode preserves caller class and style without injecting fill defaults", %{
    image_url: image_url
  } do
    attrs =
      Component.image_attrs(
        src: image_url,
        alt: "Fixed",
        width: 200,
        height: 100,
        rest: %{class: "avatar", style: "border-radius: 9999px;"}
      )

    assert attrs.width == 200
    assert attrs.height == 100
    assert attrs.class == "avatar"
    assert attrs.style == "border-radius: 9999px;"
  end

  test "requires width and height when fill=false", %{image_url: image_url} do
    assert_raise ArgumentError, "width and height are required when fill is false", fn ->
      Component.image_attrs(src: image_url, alt: "Red box", width: 100)
    end
  end

  test "preload sets eager loading and fetch priority", %{image_url: image_url} do
    attrs =
      Component.image_attrs(
        src: image_url,
        alt: "Red box",
        width: 120,
        height: 60,
        preload: true
      )

    assert attrs.loading == "eager"
    assert attrs.fetchpriority == "high"
  end

  test "unoptimized bypasses optimize url and srcset", %{image_url: image_url} do
    attrs =
      Component.image_attrs(
        src: image_url,
        alt: "Red box",
        width: 120,
        height: 60,
        unoptimized: true
      )

    assert attrs.src == image_url
    refute Map.has_key?(attrs, :srcset)
  end

  test "disallowed host fails early" do
    assert_raise ArgumentError, ~r/src host not allowed/, fn ->
      Component.image_attrs(
        src: "http://example.com/image.png",
        alt: "x",
        width: 100,
        height: 50
      )
    end
  end

  test "round-trips fallback and all srcset candidate URLs against matching route settings", %{
    port: port,
    large_image_url: large_image_url
  } do
    attrs =
      Component.image_attrs(
        src: large_image_url,
        alt: "Blue box",
        width: 120,
        height: 60,
        intrinsic_width: 1600,
        intrinsic_height: 800,
        quality: 75,
        format: "webp",
        sizes: "100vw"
      )

    route_opts =
      PhoenixImage.Plug.init(
        origin: "http://localhost:#{port}",
        allowed_widths: [120, 320, 640, 1024],
        allowed_heights: [60],
        allowed_qualities: [75],
        allowed_formats: [:webp]
      )

    fallback = run_optimize_request(attrs.src, route_opts)
    assert fallback.status == 200
    assert {:ok, image} = Image.from_binary(fallback.resp_body)
    assert {Image.width(image), Image.height(image)} == {120, 60}

    candidates = parse_srcset_urls(attrs.srcset)
    assert length(candidates) == 3

    for url <- candidates do
      conn = run_optimize_request(url, route_opts)
      assert conn.status == 200
      assert get_resp_header(conn, "content-type") |> hd() |> String.starts_with?("image/webp")
    end
  end

  test "round-trips nested query parameters in fallback and candidate URLs", %{port: port} do
    nested_src = "http://localhost:#{port}/query-image.png?album=summer&v=2"

    attrs =
      Component.image_attrs(
        src: nested_src,
        alt: "Query image",
        width: 100,
        height: 50,
        intrinsic_width: 200,
        intrinsic_height: 100,
        sizes: "100vw"
      )

    route_opts = PhoenixImage.Plug.init(origin: "http://localhost:#{port}")

    for url <- [attrs.src | parse_srcset_urls(attrs.srcset)] do
      decoded = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
      assert decoded["src"] == nested_src

      conn = run_optimize_request(url, route_opts)
      assert conn.status == 200
    end
  end

  test "component validation does not bypass independent plug authorization", %{
    port: port,
    image_url: image_url
  } do
    attrs =
      Component.image_attrs(
        src: image_url,
        alt: "Red box",
        width: 120,
        height: 60,
        quality: 70
      )

    no_origin = PhoenixImage.Plug.init([])
    assert run_optimize_request(attrs.src, no_origin).status == 403

    restricted_variant =
      PhoenixImage.Plug.init(origin: "http://localhost:#{port}", allowed_qualities: [80])

    assert run_optimize_request(attrs.src, restricted_variant).status == 403
  end

  test "rejects invalid boundary values and accepts valid boundary values", %{
    image_url: image_url
  } do
    assert Component.image_attrs(
             src: image_url,
             alt: "min",
             width: 1,
             height: 1,
             quality: 1,
             format: "png",
             upscale: false
           )

    assert Component.image_attrs(
             src: image_url,
             alt: "max",
             width: 8192,
             height: 8192,
             quality: 100,
             format: "webp",
             upscale: true
           )

    assert Component.image_attrs(
             src: image_url,
             alt: "defaults from nil",
             width: 100,
             height: 50,
             quality: nil,
             format: nil,
             upscale: nil
           )

    for invalid <- [
          [width: 0, height: 100],
          [width: -1, height: 100],
          [width: 8193, height: 100],
          [width: 100, height: 0],
          [width: 100, height: -5],
          [width: 100, height: 8193],
          [width: 100, height: 100, quality: 0],
          [width: 100, height: 100, quality: -1],
          [width: 100, height: 100, quality: 101],
          [width: 100, height: 100, quality: "80"],
          [width: 100, height: 100, format: "gif"],
          [width: 100, height: 100, format: ""],
          [width: 100, height: 100, format: :webp],
          [width: 100, height: 100, upscale: "true"],
          [width: 100, height: 100, upscale: 1]
        ] do
      assert_raise ArgumentError, fn ->
        Component.image_attrs([src: image_url, alt: "x"] ++ invalid)
      end
    end
  end

  test "rejects invalid source URL syntax matching plug rules" do
    for bad_src <- [
          "//localhost/image.png",
          "ftp://localhost/image.png",
          "http://user:pass@localhost/image.png",
          "http://localhost:65536/image.png",
          "http://localhost:/image.png",
          123,
          :not_a_url,
          nil
        ] do
      assert_raise ArgumentError, fn ->
        Component.image_attrs(src: bad_src, alt: "x", width: 100, height: 50)
      end
    end
  end

  test "round-trips upscale: true and root-relative src against the plug", %{
    port: port,
    image_url: image_url
  } do
    upscaled_attrs =
      Component.image_attrs(
        src: image_url,
        alt: "Upscaled box",
        width: 300,
        height: 150,
        upscale: true
      )

    route_opts = PhoenixImage.Plug.init(origin: "http://localhost:#{port}")
    upscaled_conn = run_optimize_request(upscaled_attrs.src, route_opts)
    assert upscaled_conn.status == 200
    assert {:ok, image} = Image.from_binary(upscaled_conn.resp_body)
    assert {Image.width(image), Image.height(image)} == {300, 150}

    relative_attrs =
      Component.image_attrs(
        src: "/image.png",
        alt: "Relative box",
        width: 100,
        height: 50
      )

    relative_conn = run_optimize_request(relative_attrs.src, route_opts)
    assert relative_conn.status == 200
    assert {:ok, relative_image} = Image.from_binary(relative_conn.resp_body)
    assert {Image.width(relative_image), Image.height(relative_image)} == {100, 50}
  end

  test "validates configured device_sizes and image_sizes candidate lists", %{
    image_url: image_url
  } do
    for key <- [:device_sizes, :image_sizes],
        invalid <- [[], 640, [0], [-1], [8193], [640.0], ["640"], [320 | 640]] do
      Application.put_env(:phx_image, :image_component,
        allowed_hosts: ["localhost"],
        device_sizes: if(key == :device_sizes, do: invalid, else: [320, 640]),
        image_sizes: if(key == :image_sizes, do: invalid, else: [16, 32])
      )

      assert_raise ArgumentError,
                   ~r/expected #{inspect(key)} to be a non-empty list of integers/,
                   fn ->
                     Component.image_attrs(src: image_url, alt: "x", width: 100, height: 50)
                   end
    end

    Application.put_env(:phx_image, :image_component,
      allowed_hosts: ["localhost"],
      device_sizes: [1, 8192],
      image_sizes: [1, 8192]
    )

    assert Component.image_attrs(src: image_url, alt: "x", width: 100, height: 50)
  end

  test "unoptimized still validates inputs against shared rules", %{image_url: image_url} do
    assert_raise ArgumentError, ~r/quality must be a whole number from 1 to 100/, fn ->
      Component.image_attrs(
        src: image_url,
        alt: "x",
        width: 100,
        height: 50,
        quality: 101,
        unoptimized: true
      )
    end

    assert_raise ArgumentError, ~r/width must be a whole number from 1 to 8192 pixels/, fn ->
      Component.image_attrs(
        src: image_url,
        alt: "x",
        width: 8193,
        height: 50,
        unoptimized: true
      )
    end

    assert_raise ArgumentError, ~r/format must be one of webp, avif, jpg, png/, fn ->
      Component.image_attrs(
        src: image_url,
        alt: "x",
        width: 100,
        height: 50,
        format: "gif",
        unoptimized: true
      )
    end
  end

  test "omits srcset and sizes when intrinsic dimensions are unknown while preserving fallback src",
       %{port: port, image_url: image_url} do
    fixed =
      Component.image_attrs(
        src: image_url,
        alt: "Red box",
        width: 120,
        height: 60,
        sizes: "100vw"
      )

    refute Map.has_key?(fixed, :srcset)
    refute Map.has_key?(fixed, :sizes)
    assert run_optimize_request(fixed.src, port).status == 200

    fill =
      Component.image_attrs(
        src: image_url,
        alt: "Red box",
        fill: true,
        sizes: "100vw"
      )

    refute Map.has_key?(fill, :srcset)
    refute Map.has_key?(fill, :sizes)
    fill_conn = run_optimize_request(fill.src, port)
    assert fill_conn.status == 200
    assert {:ok, image} = Image.from_binary(fill_conn.resp_body)
    assert {Image.width(image), Image.height(image)} == {200, 100}
  end

  test "validates intrinsic_width and intrinsic_height", %{image_url: image_url} do
    assert_raise ArgumentError,
                 "intrinsic_width is required when intrinsic_height is provided",
                 fn ->
                   Component.image_attrs(
                     src: image_url,
                     alt: "x",
                     width: 100,
                     height: 50,
                     intrinsic_height: 100
                   )
                 end

    for invalid <- [
          [intrinsic_width: 0],
          [intrinsic_width: -1],
          [intrinsic_width: 8193],
          [intrinsic_width: "200"],
          [intrinsic_width: 200, intrinsic_height: 0],
          [intrinsic_width: 200, intrinsic_height: 8193],
          [intrinsic_width: 200, intrinsic_height: "100"],
          [intrinsic_width: 8193, unoptimized: true]
        ] do
      assert_raise ArgumentError, fn ->
        Component.image_attrs([src: image_url, alt: "x", width: 100, height: 50] ++ invalid)
      end
    end
  end

  test "small fixture srcset descriptors match decoded plug widths with no-upscale and upscale",
       %{
         port: port,
         image_url: image_url
       } do
    no_upscale =
      Component.image_attrs(
        src: image_url,
        alt: "Small box",
        fill: true,
        intrinsic_width: 200,
        intrinsic_height: 100,
        sizes: "100vw"
      )

    entries = parse_srcset_entries(no_upscale.srcset)
    assert Enum.map(entries, &elem(&1, 1)) == [200]
    assert_srcset_matches_plug(entries, port)

    upscaled =
      Component.image_attrs(
        src: image_url,
        alt: "Small box upscaled",
        fill: true,
        intrinsic_width: 200,
        intrinsic_height: 100,
        upscale: true,
        sizes: "100vw"
      )

    upscaled_entries = parse_srcset_entries(upscaled.srcset)
    assert Enum.map(upscaled_entries, &elem(&1, 1)) == [320, 400]
    assert_srcset_matches_plug(upscaled_entries, port)
  end

  test "medium and large fixtures align srcset descriptors with decoded plug widths", %{
    port: port,
    medium_image_url: medium_image_url,
    large_image_url: large_image_url
  } do
    medium =
      Component.image_attrs(
        src: medium_image_url,
        alt: "Medium box",
        fill: true,
        intrinsic_width: 500,
        intrinsic_height: 250,
        sizes: "100vw"
      )

    medium_entries = parse_srcset_entries(medium.srcset)
    assert Enum.map(medium_entries, &elem(&1, 1)) == [320, 500]
    assert_srcset_matches_plug(medium_entries, port)

    large =
      Component.image_attrs(
        src: large_image_url,
        alt: "Large box",
        fill: true,
        intrinsic_width: 1600,
        intrinsic_height: 800,
        sizes: "100vw"
      )

    large_entries = parse_srcset_entries(large.srcset)
    assert Enum.map(large_entries, &elem(&1, 1)) == [320, 640, 1024]
    assert_srcset_matches_plug(large_entries, port)
  end

  test "fixed-size srcset clamps to intrinsic width and deduplicates descriptors", %{
    port: port,
    image_url: image_url
  } do
    attrs =
      Component.image_attrs(
        src: image_url,
        alt: "Small box in larger slot",
        width: 240,
        height: 120,
        intrinsic_width: 200,
        intrinsic_height: 100
      )

    entries = parse_srcset_entries(attrs.srcset)
    assert Enum.map(entries, &elem(&1, 1)) == [16, 32, 64, 128, 200]
    assert_srcset_matches_plug(entries, port)
  end

  test "96px fixed-size slot serves 1x and 2x candidates with stable dimensions and fallback src",
       %{
         port: port,
         avatar_large_url: avatar_large_url,
         avatar_small_url: avatar_small_url,
         avatar_tiny_url: avatar_tiny_url
       } do
    Application.put_env(:phx_image, :image_component,
      optimize_path: "/images/optimize",
      device_sizes: [320, 640, 1024],
      image_sizes: [16, 32, 48, 64, 96, 128, 256, 384],
      allowed_hosts: ["localhost"]
    )

    # Large source (>= 192px): full 1x (96w) and 2x (192w) choices, stable 96x96 HTML dims
    large =
      Component.image_attrs(
        src: avatar_large_url,
        alt: "Large avatar",
        width: 96,
        height: 96,
        intrinsic_width: 256,
        intrinsic_height: 256
      )

    assert large.width == 96
    assert large.height == 96
    assert large.sizes == "96px"
    assert URI.decode_query(URI.parse(large.src).query)["w"] == "96"
    assert URI.decode_query(URI.parse(large.src).query)["h"] == "96"

    fallback_conn = run_optimize_request(large.src, port)
    assert fallback_conn.status == 200
    assert {:ok, fallback_img} = Image.from_binary(fallback_conn.resp_body)
    assert {Image.width(fallback_img), Image.height(fallback_img)} == {96, 96}

    large_entries = parse_srcset_entries(large.srcset)
    assert Enum.map(large_entries, &elem(&1, 1)) == [16, 32, 48, 64, 96, 128, 192]
    assert_srcset_matches_plug(large_entries, port)

    # Small source matching slot (96px): clamped and deduplicated at 96w (no upscale)
    small =
      Component.image_attrs(
        src: avatar_small_url,
        alt: "Small avatar",
        width: 96,
        height: 96,
        intrinsic_width: 96,
        intrinsic_height: 96
      )

    assert small.width == 96
    assert small.height == 96
    assert small.sizes == "96px"
    assert URI.decode_query(URI.parse(small.src).query)["w"] == "96"

    small_entries = parse_srcset_entries(small.srcset)
    assert Enum.map(small_entries, &elem(&1, 1)) == [16, 32, 48, 64, 96]
    assert_srcset_matches_plug(small_entries, port)

    # Small source with upscale: true: allows 2x (192w)
    small_upscaled =
      Component.image_attrs(
        src: avatar_small_url,
        alt: "Small avatar upscaled",
        width: 96,
        height: 96,
        intrinsic_width: 96,
        intrinsic_height: 96,
        upscale: true
      )

    small_upscaled_entries = parse_srcset_entries(small_upscaled.srcset)
    assert Enum.map(small_upscaled_entries, &elem(&1, 1)) == [16, 32, 48, 64, 96, 128, 192]
    assert_srcset_matches_plug(small_upscaled_entries, port)

    # Tiny source (64px): clamped at 64w without upscale, 128w with upscale
    tiny =
      Component.image_attrs(
        src: avatar_tiny_url,
        alt: "Tiny avatar",
        width: 96,
        height: 96,
        intrinsic_width: 64,
        intrinsic_height: 64
      )

    tiny_entries = parse_srcset_entries(tiny.srcset)
    assert Enum.map(tiny_entries, &elem(&1, 1)) == [16, 32, 48, 64]
    assert_srcset_matches_plug(tiny_entries, port)

    tiny_upscaled =
      Component.image_attrs(
        src: avatar_tiny_url,
        alt: "Tiny avatar upscaled",
        width: 96,
        height: 96,
        intrinsic_width: 64,
        intrinsic_height: 64,
        upscale: true
      )

    tiny_upscaled_entries = parse_srcset_entries(tiny_upscaled.srcset)
    assert Enum.map(tiny_upscaled_entries, &elem(&1, 1)) == [16, 32, 48, 64, 96, 128]
    assert_srcset_matches_plug(tiny_upscaled_entries, port)

    # Explicit sizes overrides fixed-size behavior and switches to device_sizes
    explicit_sizes =
      Component.image_attrs(
        src: avatar_large_url,
        alt: "Explicit sizes avatar",
        width: 96,
        height: 96,
        intrinsic_width: 256,
        intrinsic_height: 256,
        sizes: "(max-width: 600px) 100vw, 96px"
      )

    assert explicit_sizes.sizes == "(max-width: 600px) 100vw, 96px"
    assert explicit_sizes.srcset |> parse_srcset_entries() |> Enum.map(&elem(&1, 1)) == [256]

    # High-density 2x width is capped by Params.max_dimension/0
    near_limit =
      Component.image_attrs(
        src: avatar_large_url,
        alt: "Near limit",
        width: 5000,
        height: 5000,
        intrinsic_width: 8192,
        intrinsic_height: 8192
      )

    assert near_limit.sizes == "5000px"
    near_limit_widths = near_limit.srcset |> parse_srcset_entries() |> Enum.map(&elem(&1, 1))
    assert 5000 in near_limit_widths
    refute 10_000 in near_limit_widths
    assert List.last(near_limit_widths) == 8192
  end

  test "caps srcset widths when intrinsic height constrains output limit", %{
    port: port,
    image_url: image_url,
    tall_image_url: tall_image_url
  } do
    Application.put_env(:phx_image, :image_component,
      optimize_path: "/images/optimize",
      device_sizes: [640, 1024, 2048, 3840],
      image_sizes: [16, 32, 64, 128],
      allowed_hosts: ["localhost"]
    )

    attrs =
      Component.image_attrs(
        src: image_url,
        alt: "Tall image",
        fill: true,
        intrinsic_width: 2000,
        intrinsic_height: 8000,
        upscale: true,
        sizes: "100vw"
      )

    widths = attrs.srcset |> parse_srcset_entries() |> Enum.map(&elem(&1, 1))
    assert widths == [640, 1024, 2048]

    for w <- widths do
      derived_height = div(8000 * w + 2000 - 1, 2000)
      assert derived_height <= 8192
    end

    tall_attrs =
      Component.image_attrs(
        src: tall_image_url,
        alt: "Very tall image",
        fill: true,
        intrinsic_width: 200,
        intrinsic_height: 8000,
        upscale: true,
        sizes: "100vw"
      )

    tall_entries = parse_srcset_entries(tall_attrs.srcset)
    assert Enum.map(tall_entries, &elem(&1, 1)) == [204]

    for {url, descriptor_width} <- tall_entries do
      conn = run_optimize_request(url, port)
      assert conn.status == 200
      assert {:ok, image} = Image.from_binary(conn.resp_body)
      assert Image.width(image) == descriptor_width
      assert Image.height(image) <= 8192
    end
  end

  test "accepts intrinsic_width without intrinsic_height", %{port: port, image_url: image_url} do
    attrs =
      Component.image_attrs(
        src: image_url,
        alt: "Width only",
        fill: true,
        intrinsic_width: 200,
        sizes: "100vw"
      )

    entries = parse_srcset_entries(attrs.srcset)
    assert Enum.map(entries, &elem(&1, 1)) == [200]
    assert_srcset_matches_plug(entries, port)
  end

  describe "fit and crop strategies" do
    test "default fit omits fit query param and keeps width-only srcset" do
      attrs =
        Component.image_attrs(
          src: "/images/photo.jpg",
          alt: "Photo",
          width: 100,
          height: 50,
          intrinsic_width: 400,
          intrinsic_height: 200
        )

      fallback_query = URI.decode_query(URI.parse(attrs.src).query)
      refute Map.has_key?(fallback_query, "fit")

      for {url, _w} <- parse_srcset_entries(attrs.srcset) do
        query = URI.decode_query(URI.parse(url).query)
        refute Map.has_key?(query, "fit")
        refute Map.has_key?(query, "h")
      end
    end

    test "fit=crop with fixed dimensions emits paired w/h and fit=crop in srcset", %{
      port: port,
      image_url: image_url
    } do
      attrs =
        Component.image_attrs(
          src: image_url,
          alt: "Cropped photo",
          width: 100,
          height: 50,
          fit: "crop",
          intrinsic_width: 200,
          intrinsic_height: 100
        )

      fallback_query = URI.decode_query(URI.parse(attrs.src).query)
      assert fallback_query["fit"] == "crop"
      assert fallback_query["w"] == "100"
      assert fallback_query["h"] == "50"

      entries = parse_srcset_entries(attrs.srcset)
      assert entries != []

      for {url, descriptor_width} <- entries do
        query = URI.decode_query(URI.parse(url).query)
        assert query["fit"] == "crop"
        assert query["w"] == Integer.to_string(descriptor_width)
        expected_h = max(1, round(descriptor_width * 50 / 100))
        assert query["h"] == Integer.to_string(expected_h)

        conn = run_optimize_request(url, port)
        assert conn.status == 200
        {:ok, img} = Image.from_binary(conn.resp_body)
        assert {Image.width(img), Image.height(img)} == {descriptor_width, expected_h}
      end
    end

    test "fit=crop caps candidate widths by intrinsic_height and 8192 ceiling" do
      # Portrait target 1:2 with 400x400 source: max h is 400, so max w is 200.
      attrs =
        Component.image_attrs(
          src: "/images/square.jpg",
          alt: "Tall crop",
          width: 100,
          height: 200,
          fit: "crop",
          intrinsic_width: 400,
          intrinsic_height: 400,
          sizes: "100vw"
        )

      entries = parse_srcset_entries(attrs.srcset)
      assert Enum.map(entries, &elem(&1, 1)) == [200]
      [{url, 200}] = entries
      query = URI.decode_query(URI.parse(url).query)
      assert query["h"] == "400"
      assert query["fit"] == "crop"

      # Very tall target 1:4 with 8192x8192 source: height cap 8192 limits w to 2048.
      capped =
        Component.image_attrs(
          src: "/images/huge.jpg",
          alt: "Huge crop",
          width: 1000,
          height: 4000,
          fit: "crop",
          intrinsic_width: 8192,
          intrinsic_height: 8192,
          upscale: true,
          sizes: "100vw"
        )

      for {url, w} <- parse_srcset_entries(capped.srcset) do
        query = URI.decode_query(URI.parse(url).query)
        h = String.to_integer(query["h"])
        assert w <= 8192
        assert h <= 8192
      end
    end

    test "fit=crop with fill=true keeps srcset width-only" do
      attrs =
        Component.image_attrs(
          src: "/images/hero.jpg",
          alt: "Hero",
          fill: true,
          fit: "crop",
          intrinsic_width: 1600,
          intrinsic_height: 900,
          sizes: "100vw"
        )

      fallback_query = URI.decode_query(URI.parse(attrs.src).query)
      assert fallback_query["fit"] == "crop"

      for {url, _w} <- parse_srcset_entries(attrs.srcset) do
        query = URI.decode_query(URI.parse(url).query)
        assert query["fit"] == "crop"
        refute Map.has_key?(query, "h")
      end
    end

    test "rejects invalid fit values including when unoptimized" do
      for bad_fit <- ["cover", "contain", "", :crop] do
        assert_raise ArgumentError, "fit must be one of fit, crop", fn ->
          Component.image_attrs(
            src: "/images/photo.jpg",
            alt: "Photo",
            width: 100,
            height: 100,
            fit: bad_fit
          )
        end

        assert_raise ArgumentError, "fit must be one of fit, crop", fn ->
          Component.image_attrs(
            src: "/images/photo.jpg",
            alt: "Photo",
            width: 100,
            height: 100,
            fit: bad_fit,
            unoptimized: true
          )
        end
      end
    end
  end

  defp parse_srcset_entries(srcset) do
    srcset
    |> String.split(", ")
    |> Enum.map(fn entry ->
      [url, descriptor] = String.split(entry, " ")
      width = descriptor |> String.trim_trailing("w") |> String.to_integer()
      {url, width}
    end)
  end

  defp parse_srcset_urls(srcset) do
    srcset
    |> parse_srcset_entries()
    |> Enum.map(&elem(&1, 0))
  end

  defp assert_srcset_matches_plug(entries, port) do
    for {url, descriptor_width} <- entries do
      conn = run_optimize_request(url, port)
      assert conn.status == 200
      assert {:ok, image} = Image.from_binary(conn.resp_body)
      assert Image.width(image) == descriptor_width
    end
  end

  defp run_optimize_request(url, port) when is_integer(port) do
    run_optimize_request(url, PhoenixImage.Plug.init(origin: "http://localhost:#{port}"))
  end

  defp run_optimize_request(url, opts) when is_map(opts) do
    %URI{path: path, query: query} = URI.parse(url)
    params = URI.decode_query(query || "")

    conn(:get, path, params)
    |> PhoenixImage.Plug.call(opts)
  end
end
