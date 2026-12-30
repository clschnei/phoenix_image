defmodule PhoenixImage.PlugTest do
  use ExUnit.Case, async: true
  import Plug.Conn
  import Plug.Test

  alias PhoenixImage.Plug, as: ImagePlug

  @origin "https://images.example.com"

  defmodule MockImageServer do
    use Plug.Router

    plug(:match)
    plug(:dispatch)

    get "/image.png" do
      # Create a 200x100 red PNG to test aspect ratio (2:1)
      {:ok, image} = Image.new(200, 100, color: :red)
      {:ok, binary} = Image.write(image, :memory, suffix: ".png")

      conn
      |> put_resp_content_type("image/png")
      |> send_resp(200, binary)
    end

    get "/images/logo.png" do
      {:ok, image} = Image.new(240, 120, color: :green)
      {:ok, binary} = Image.write(image, :memory, suffix: ".png")

      conn
      |> put_resp_content_type("image/png")
      |> send_resp(200, binary)
    end

    get "/landscape-bands.png" do
      # 300x100 horizontal bands: left red, middle green, right blue
      {:ok, left} = Image.new(100, 100, color: [255, 0, 0])
      {:ok, middle} = Image.new(100, 100, color: [0, 255, 0])
      {:ok, right} = Image.new(100, 100, color: [0, 0, 255])
      {:ok, image} = Image.join([left, middle, right], across: 3)
      {:ok, binary} = Image.write(image, :memory, suffix: ".png")

      conn
      |> put_resp_content_type("image/png")
      |> send_resp(200, binary)
    end

    get "/portrait-bands.png" do
      # 100x300 vertical bands: top red, middle green, bottom blue
      {:ok, top} = Image.new(100, 100, color: [255, 0, 0])
      {:ok, middle} = Image.new(100, 100, color: [0, 255, 0])
      {:ok, bottom} = Image.new(100, 100, color: [0, 0, 255])
      {:ok, image} = Image.join([top, middle, bottom], across: 1)
      {:ok, binary} = Image.write(image, :memory, suffix: ".png")

      conn
      |> put_resp_content_type("image/png")
      |> send_resp(200, binary)
    end

    get "/object.json" do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, ~s({"error":"Image unavailable"}))
    end

    get "/array.json" do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, ~s(["Image unavailable"]))
    end

    get "/malformed.png" do
      conn
      |> put_resp_content_type("image/png")
      |> send_resp(200, <<137, "PNG\r\n", 26, 10>>)
    end

    match _ do
      send_resp(conn, 404, "Not Found")
    end
  end

  setup_all do
    server = start_supervised!({Bandit, plug: MockImageServer, ip: {127, 0, 0, 1}, port: 0})

    {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(server)
    base_url = "http://localhost:#{port}"
    %{port: port, base_url: base_url, image_url: base_url <> "/image.png"}
  end

  defp local_conn(params) do
    conn(:get, "/", params)
  end

  defp optimize(conn, opts \\ []), do: ImagePlug.call(conn, ImagePlug.init(opts))

  describe "success transforms contract" do
    test "resizes with width+height by fitting inside box", %{
      base_url: base_url,
      image_url: image_url
    } do
      conn =
        local_conn(%{
          "src" => image_url,
          "w" => "5",
          "h" => "5",
          "f" => "webp"
        })

      conn = optimize(conn, origin: base_url)

      assert conn.status == 200
      {:ok, image} = Image.from_binary(conn.resp_body)
      assert Image.width(image) == 5
      assert Image.height(image) == 3
      assert get_resp_header(conn, "content-type") == ["image/webp"]
      assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
      assert get_resp_header(conn, "cache-control") == ["public, max-age=31536000, immutable"]
    end

    test "resizes image by width and preserves aspect ratio", %{
      base_url: base_url,
      image_url: image_url
    } do
      conn = local_conn(%{"src" => image_url, "w" => "100"})

      conn = optimize(conn, origin: base_url)

      assert conn.status == 200
      {:ok, image} = Image.from_binary(conn.resp_body)
      assert Image.width(image) == 100
      assert Image.height(image) == 50
    end

    test "resizes image by height and preserves aspect ratio", %{
      base_url: base_url,
      image_url: image_url
    } do
      conn = local_conn(%{"src" => image_url, "h" => "20"})

      conn = optimize(conn, origin: base_url)

      assert conn.status == 200
      {:ok, image} = Image.from_binary(conn.resp_body)
      assert Image.height(image) == 20
      assert Image.width(image) == 40
    end

    test "serves supported output formats and handles missing encoders", %{
      base_url: base_url,
      image_url: image_url
    } do
      expected_media = %{
        webp: "image/webp",
        avif: "image/avif",
        jpg: "image/jpeg",
        png: "image/png"
      }

      for {format, mime} <- expected_media do
        conn =
          local_conn(%{"src" => image_url, "f" => Atom.to_string(format)})
          |> optimize(origin: base_url)

        case Vix.Vips.Foreign.find_save_buffer(".#{format}") do
          {:ok, _} ->
            assert conn.status == 200
            assert get_resp_header(conn, "content-type") == [mime]
            assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
            assert byte_size(conn.resp_body) > 0

          {:error, _} ->
            assert {:error, :encoder_unavailable} =
                     PhoenixImage.Optimizer.process(image_url, format: format)

            assert %{status: 500, halted: true, resp_body: "Image optimization failed"} = conn
        end
      end
    end

    test "defaults to webp format when f missing", %{base_url: base_url, image_url: image_url} do
      conn = local_conn(%{"src" => image_url})
      conn = optimize(conn, origin: base_url)

      assert conn.status == 200
      assert get_resp_header(conn, "content-type") == ["image/webp"]
      assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    end

    test "treats blank width, height, and quality as omitted", %{
      base_url: base_url,
      image_url: image_url
    } do
      params = %{"src" => image_url, "f" => "webp"}
      omitted = optimize(local_conn(params), origin: base_url)

      blank =
        params
        |> Map.merge(%{"w" => "", "h" => "", "q" => ""})
        |> local_conn()
        |> optimize(origin: base_url)

      assert blank.status == 200
      assert blank.resp_body == omitted.resp_body
    end

    test "does not upscale by default and marks header when skipped", %{
      base_url: base_url,
      image_url: image_url
    } do
      conn = local_conn(%{"src" => image_url, "w" => "400"})
      conn = optimize(conn, origin: base_url)

      assert conn.status == 200
      {:ok, image} = Image.from_binary(conn.resp_body)
      assert Image.width(image) == 200
      assert Image.height(image) == 100
      assert get_resp_header(conn, "x-phoenix-image-upscale") == ["skipped"]
    end

    test "allows opt-in upscale within 2x cap", %{base_url: base_url, image_url: image_url} do
      conn =
        local_conn(%{
          "src" => image_url,
          "w" => "300",
          "upscale" => "true"
        })

      conn = optimize(conn, origin: base_url)

      assert conn.status == 200
      {:ok, image} = Image.from_binary(conn.resp_body)
      assert Image.width(image) == 300
      assert Image.height(image) == 150
      assert get_resp_header(conn, "x-phoenix-image-upscale") == []
    end

    test "clamps opt-in upscale at 2x and marks header when skipped", %{
      base_url: base_url,
      image_url: image_url
    } do
      conn =
        local_conn(%{
          "src" => image_url,
          "w" => "1000",
          "upscale" => "true"
        })

      conn = optimize(conn, origin: base_url)

      assert conn.status == 200
      {:ok, image} = Image.from_binary(conn.resp_body)
      assert Image.width(image) == 400
      assert Image.height(image) == 200
      assert get_resp_header(conn, "x-phoenix-image-upscale") == ["skipped"]
    end
  end

  describe "route variant policy" do
    test "allows requested dimensions and leaves omitted dimensions unconstrained", %{
      base_url: base_url
    } do
      opts =
        ImagePlug.init(
          origin: base_url,
          allowed_widths: [100],
          allowed_heights: [40],
          allowed_qualities: [80],
          allowed_formats: [:webp]
        )

      for {params, expected_size} <- [
            {%{"w" => "100", "h" => "40"}, {80, 40}},
            {%{"w" => "100", "h" => "", "q" => ""}, {100, 50}},
            {%{"h" => "40", "q" => "80", "f" => "webp"}, {80, 40}},
            {%{}, {200, 100}}
          ] do
        conn =
          ImagePlug.call(local_conn(Map.put(params, "src", "/image.png")), opts)

        assert conn.status == 200
        assert media_type(conn) == "image/webp"
        assert {:ok, image} = Image.from_binary(conn.resp_body)
        assert {Image.width(image), Image.height(image)} == expected_size
      end
    end

    test "rejects each disallowed value, including omitted or blank defaults", %{
      base_url: base_url
    } do
      opts =
        ImagePlug.init(
          origin: base_url,
          allowed_widths: [100],
          allowed_heights: [40],
          allowed_qualities: [75],
          allowed_formats: [:png]
        )

      params = %{"src" => "/image.png", "w" => "100", "h" => "40", "q" => "75", "f" => "png"}

      for {param, value} <- [
            {"w", "101"},
            {"h", "41"},
            {"q", "80"},
            {"q", nil},
            {"q", ""},
            {"f", "webp"},
            {"f", nil}
          ] do
        request =
          if is_nil(value), do: Map.delete(params, param), else: Map.put(params, param, value)

        conn = ImagePlug.call(local_conn(request), opts)

        assert conn.status == 403
        assert conn.resp_body == "Forbidden: #{param} not allowed"
        assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
      end

      conn = ImagePlug.call(local_conn(params), opts)
      assert conn.status == 200
      assert media_type(conn) == "image/png"
    end

    test "keeps malformed values and out-of-range values on the 400 path", %{base_url: base_url} do
      opts =
        ImagePlug.init(
          origin: base_url,
          allowed_widths: [],
          allowed_heights: [],
          allowed_formats: []
        )

      for {param, value} <- [{"w", "8193"}, {"h", "0"}, {"q", "101"}, {"f", ""}] do
        conn =
          ImagePlug.call(local_conn(%{"src" => "/image.png", param => value}), opts)

        assert conn.status == 400
      end
    end

    test "an empty dimension allowlist only allows omission", %{base_url: base_url} do
      opts = ImagePlug.init(origin: base_url, allowed_widths: [])

      assert ImagePlug.call(local_conn(%{"src" => "/image.png"}), opts).status == 200

      assert ImagePlug.call(local_conn(%{"src" => "/image.png", "w" => "1"}), opts).status ==
               403
    end

    test "raises for invalid allowlist configuration" do
      for {key, values} <- [
            allowed_widths: [nil, 100, [0], [1.0], [8193], [100 | 40]],
            allowed_heights: [1..100, ["100"], [8193]],
            allowed_qualities: [:any, [0], [101]],
            allowed_formats: [:webp, ["webp"], [:gif]]
          ],
          value <- values do
        assert_raise ArgumentError, ~r/expected #{inspect(key)} to be a list/, fn ->
          ImagePlug.init([{key, value}])
        end
      end
    end
  end

  describe "validation and origin policy contract" do
    test "returns 400 when src parameter is missing" do
      conn = local_conn(%{})
      conn = optimize(conn)

      assert conn.status == 400
      assert conn.resp_body =~ "Invalid parameters:"
      assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    end

    test "returns 400 for non-http schemes" do
      conn = local_conn(%{"src" => "ftp://images.example.com/image.png"})
      conn = optimize(conn)

      assert conn.status == 400
      assert conn.resp_body =~ "Invalid parameters:"
    end

    test "returns 400 for invalid width" do
      conn = local_conn(%{"src" => @origin <> "/image.png", "w" => "abc"})
      conn = optimize(conn)

      assert conn.status == 400
      assert conn.resp_body =~ "Width (w) must be a whole number from 1 to 8192 pixels"
    end

    test "returns 400 for width over max" do
      conn = local_conn(%{"src" => @origin <> "/image.png", "w" => "9000"})
      conn = optimize(conn)

      assert conn.status == 400
      assert conn.resp_body =~ "Width (w) must be a whole number from 1 to 8192 pixels"
    end

    test "returns 400 for quality out of range" do
      conn = local_conn(%{"src" => @origin <> "/image.png", "q" => "101"})
      conn = optimize(conn)

      assert conn.status == 400
      assert conn.resp_body =~ "Quality (q) must be a whole number from 1 to 100"
    end

    test "returns 400 for unknown format" do
      conn = local_conn(%{"src" => @origin <> "/image.png", "f" => "gif"})
      conn = optimize(conn)

      assert conn.status == 400
      assert conn.resp_body =~ "Invalid parameters:"
    end

    test "returns 400 for invalid upscale value" do
      conn = local_conn(%{"src" => @origin <> "/image.png", "upscale" => "yes"})
      conn = optimize(conn)

      assert conn.status == 400
      assert conn.resp_body =~ "Invalid parameters:"
    end

    test "fetches a root-relative source from the configured origin", %{base_url: base_url} do
      conn = local_conn(%{"src" => "/images/logo.png"})
      conn = optimize(conn, origin: base_url)

      assert conn.status == 200
      {:ok, image} = Image.from_binary(conn.resp_body)
      assert Image.width(image) == 240
      assert media_type(conn) == "image/webp"
    end

    test "allows an explicit absolute origin without a base origin", %{port: port} do
      conn = local_conn(%{"src" => "http://127.0.0.1:#{port}/image.png"})
      conn = optimize(conn, allowed_origins: ["HTTP://127.0.0.1:0#{port}/"])

      assert conn.status == 200
      assert get_resp_header(conn, "content-type") == ["image/webp"]
      assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    end
  end

  describe "origin configuration" do
    test "rejects legacy Plug allowed_hosts, including :any and empty lists" do
      for legacy <- [:any, [], ["localhost"]] do
        assert_raise ArgumentError, ~r/no longer accepts :allowed_hosts/, fn ->
          ImagePlug.init(allowed_hosts: legacy)
        end
      end
    end

    test "requires a list of explicit origins in allowed_origins" do
      for invalid <- [:any, nil, @origin] do
        assert_raise ArgumentError, ~r/:allowed_origins must be a list/, fn ->
          ImagePlug.init(allowed_origins: invalid)
        end
      end
    end

    test "validates configured origins at initialization" do
      for invalid <- [
            false,
            "localhost:4001",
            "//localhost:4001",
            "ftp://localhost:4001",
            "http://localhost:",
            "http://localhost:65536",
            "http://user@localhost:4001",
            @origin <> "/images",
            @origin <> "?",
            @origin <> "/#preview"
          ] do
        assert_raise ArgumentError, ~r/:origin must use HTTP\(S\) origins/, fn ->
          ImagePlug.init(origin: invalid)
        end

        assert_raise ArgumentError, ~r/:allowed_origins must use HTTP\(S\) origins/, fn ->
          ImagePlug.init(allowed_origins: [invalid])
        end
      end
    end
  end

  describe "upstream and options contract" do
    for path <- ~w(/object.json /array.json /malformed.png) do
      test "returns controlled optimizer and Plug errors for #{path}", %{base_url: base_url} do
        source = base_url <> unquote(path)

        assert {:error, :invalid_image} = PhoenixImage.Optimizer.process(source)

        conn = optimize(local_conn(%{"src" => source}), origin: base_url)

        assert %{status: 422, halted: true, resp_body: "Source image could not be read"} = conn
      end
    end

    test "rejects a non-binary body returned by a custom Req response step", %{base_url: base_url} do
      source =
        Req.new(url: base_url <> "/object.json")
        |> Req.Request.append_response_steps(
          parse_json: fn {request, response} ->
            {request, %{response | body: Jason.decode!(response.body)}}
          end
        )

      assert {:error, :fetch_failed} = PhoenixImage.Optimizer.process(source)
    end

    test "returns 404 when source image is not found", %{base_url: base_url} do
      conn = local_conn(%{"src" => base_url <> "/non-existent.png"})
      conn = optimize(conn, origin: base_url)

      assert %{status: 404, halted: true, resp_body: "Source image not found"} = conn
      assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    end

    test "uses cache-control option override", %{base_url: base_url, image_url: image_url} do
      conn =
        local_conn(%{"src" => image_url})
        |> optimize(origin: base_url, cache_control: "public, max-age=60")

      assert conn.status == 200
      assert get_resp_header(conn, "cache-control") == ["public, max-age=60"]
    end
  end

  describe "fit and crop strategies" do
    test "center-crops landscape image to exact square box and removes outer bands", %{
      base_url: base_url
    } do
      source = base_url <> "/landscape-bands.png"

      conn =
        local_conn(%{"src" => source, "w" => "100", "h" => "100", "fit" => "crop", "f" => "png"})
        |> optimize(origin: base_url)

      assert conn.status == 200
      {:ok, image} = Image.from_binary(conn.resp_body)
      assert {Image.width(image), Image.height(image)} == {100, 100}

      assert green_dominant?(pixel_at(image, 5, 50))
      assert green_dominant?(pixel_at(image, 50, 50))
      assert green_dominant?(pixel_at(image, 95, 50))
    end

    test "default fit and explicit fit=fit preserve outer bands inside box", %{
      base_url: base_url
    } do
      source = base_url <> "/landscape-bands.png"

      for params <- [
            %{"src" => source, "w" => "100", "h" => "100", "f" => "png"},
            %{"src" => source, "w" => "100", "h" => "100", "fit" => "fit", "f" => "png"}
          ] do
        conn = local_conn(params) |> optimize(origin: base_url)

        assert conn.status == 200
        {:ok, image} = Image.from_binary(conn.resp_body)
        assert {Image.width(image), Image.height(image)} == {100, 33}

        assert red_dominant?(pixel_at(image, 5, 16))
        assert green_dominant?(pixel_at(image, 50, 16))
        assert blue_dominant?(pixel_at(image, 95, 16))
      end
    end

    test "center-crops portrait image to exact square box and removes outer bands", %{
      base_url: base_url
    } do
      source = base_url <> "/portrait-bands.png"

      conn =
        local_conn(%{"src" => source, "w" => "100", "h" => "100", "fit" => "crop", "f" => "png"})
        |> optimize(origin: base_url)

      assert conn.status == 200
      {:ok, image} = Image.from_binary(conn.resp_body)
      assert {Image.width(image), Image.height(image)} == {100, 100}

      assert green_dominant?(pixel_at(image, 50, 5))
      assert green_dominant?(pixel_at(image, 50, 50))
      assert green_dominant?(pixel_at(image, 50, 95))
    end

    test "crop is a no-op without dimensions and preserves aspect ratio with one dimension", %{
      base_url: base_url
    } do
      source = base_url <> "/landscape-bands.png"

      no_dims =
        local_conn(%{"src" => source, "fit" => "crop", "f" => "png"})
        |> optimize(origin: base_url)

      assert no_dims.status == 200
      {:ok, img} = Image.from_binary(no_dims.resp_body)
      assert {Image.width(img), Image.height(img)} == {300, 100}

      width_only =
        local_conn(%{"src" => source, "w" => "150", "fit" => "crop", "f" => "png"})
        |> optimize(origin: base_url)

      assert width_only.status == 200
      {:ok, img} = Image.from_binary(width_only.resp_body)
      assert {Image.width(img), Image.height(img)} == {150, 50}

      height_only =
        local_conn(%{"src" => source, "h" => "50", "fit" => "crop", "f" => "png"})
        |> optimize(origin: base_url)

      assert height_only.status == 200
      {:ok, img} = Image.from_binary(height_only.resp_body)
      assert {Image.width(img), Image.height(img)} == {150, 50}
    end

    test "crop clamps effective dimensions according to upscale flag", %{base_url: base_url} do
      source = base_url <> "/landscape-bands.png"

      # upscale=false clamps 400x200 -> 300x100
      clamped =
        local_conn(%{"src" => source, "w" => "400", "h" => "200", "fit" => "crop", "f" => "png"})
        |> optimize(origin: base_url)

      assert clamped.status == 200
      assert get_resp_header(clamped, "x-phoenix-image-upscale") == ["skipped"]
      {:ok, img} = Image.from_binary(clamped.resp_body)
      assert {Image.width(img), Image.height(img)} == {300, 100}

      # upscale=true clamps 800x400 -> 600x200 (2x source dimensions)
      upscaled =
        local_conn(%{
          "src" => source,
          "w" => "800",
          "h" => "400",
          "fit" => "crop",
          "upscale" => "true",
          "f" => "png"
        })
        |> optimize(origin: base_url)

      assert upscaled.status == 200
      assert get_resp_header(upscaled, "x-phoenix-image-upscale") == ["skipped"]
      {:ok, img} = Image.from_binary(upscaled.resp_body)
      assert {Image.width(img), Image.height(img)} == {600, 200}

      assert {:ok, bin, "image/png", %{upscale_skipped: true}} =
               PhoenixImage.Optimizer.process(source,
                 width: 400,
                 height: 200,
                 fit: :crop,
                 format: :png
               )

      {:ok, img} = Image.from_binary(bin)
      assert {Image.width(img), Image.height(img)} == {300, 100}

      # One-sided clamping: only width exceeds source (400 > 300, 80 <= 100)
      width_clamped =
        local_conn(%{"src" => source, "w" => "400", "h" => "80", "fit" => "crop", "f" => "png"})
        |> optimize(origin: base_url)

      assert width_clamped.status == 200
      assert get_resp_header(width_clamped, "x-phoenix-image-upscale") == ["skipped"]
      {:ok, img} = Image.from_binary(width_clamped.resp_body)
      assert {Image.width(img), Image.height(img)} == {300, 80}

      # One-sided clamping: only height exceeds source (200 <= 300, 150 > 100)
      height_clamped =
        local_conn(%{"src" => source, "w" => "200", "h" => "150", "fit" => "crop", "f" => "png"})
        |> optimize(origin: base_url)

      assert height_clamped.status == 200
      assert get_resp_header(height_clamped, "x-phoenix-image-upscale") == ["skipped"]
      {:ok, img} = Image.from_binary(height_clamped.resp_body)
      assert {Image.width(img), Image.height(img)} == {200, 100}

      # Custom max_upscale_factor via Optimizer (1.5x of 300x100 -> 450x150)
      assert {:ok, bin, "image/png", %{upscale_skipped: true}} =
               PhoenixImage.Optimizer.process(source,
                 width: 600,
                 height: 200,
                 fit: :crop,
                 upscale: true,
                 max_upscale_factor: 1.5,
                 format: :png
               )

      {:ok, img} = Image.from_binary(bin)
      assert {Image.width(img), Image.height(img)} == {450, 150}

      # Custom max_upscale_factor with one-sided clamping (300*1.5=450, 100*1.5=150)
      assert {:ok, bin, "image/png", %{upscale_skipped: true}} =
               PhoenixImage.Optimizer.process(source,
                 width: 400,
                 height: 200,
                 fit: :crop,
                 upscale: true,
                 max_upscale_factor: 1.5,
                 format: :png
               )

      {:ok, img} = Image.from_binary(bin)
      assert {Image.width(img), Image.height(img)} == {400, 150}
    end

    test "rejects invalid fit values in Optimizer and Plug", %{base_url: base_url} do
      source = base_url <> "/landscape-bands.png"

      for bad_fit <- [:cover, "crop", :invalid, 123] do
        assert {:error, {:bad_request, "fit must be :fit or :crop"}} =
                 PhoenixImage.Optimizer.process(source, fit: bad_fit)
      end

      for bad_fit <- ["", "cover", "contain", "FIT"] do
        conn =
          local_conn(%{"src" => source, "fit" => bad_fit})
          |> optimize(origin: base_url)

        assert conn.status == 400
        assert conn.halted
        assert conn.resp_body =~ "fit must be one of fit,crop"
      end
    end

    test "enforces allowed_fits allowlist at init and request time", %{base_url: base_url} do
      source = base_url <> "/landscape-bands.png"

      assert_raise ArgumentError, ~r/:allowed_fits/, fn ->
        ImagePlug.init(origin: base_url, allowed_fits: [:cover])
      end

      only_fit = ImagePlug.init(origin: base_url, allowed_fits: [:fit])

      assert local_conn(%{"src" => source, "w" => "100", "h" => "100"})
             |> ImagePlug.call(only_fit)
             |> Map.fetch!(:status) == 200

      forbidden =
        local_conn(%{"src" => source, "w" => "100", "h" => "100", "fit" => "crop"})
        |> ImagePlug.call(only_fit)

      assert forbidden.status == 403
      assert forbidden.halted
      assert forbidden.resp_body =~ "fit not allowed"

      only_crop = ImagePlug.init(origin: base_url, allowed_fits: [:crop])

      assert local_conn(%{"src" => source, "w" => "100", "h" => "100"})
             |> ImagePlug.call(only_crop)
             |> Map.fetch!(:status) == 403

      assert local_conn(%{"src" => source, "w" => "100", "h" => "100", "fit" => "crop"})
             |> ImagePlug.call(only_crop)
             |> Map.fetch!(:status) == 200
    end

    test "rejects disallowed fit before serving a cached crop variant", %{base_url: base_url} do
      cache = start_supervised!(PhoenixImage.Test.MemoryCache, id: :fit_auth_cache)
      source = base_url <> "/landscape-bands.png"
      params = %{"src" => source, "w" => "100", "h" => "100", "fit" => "crop", "f" => "png"}

      allowed_opts =
        ImagePlug.init(
          origin: base_url,
          allowed_fits: [:fit, :crop],
          cache: {PhoenixImage.Test.MemoryCache, store: cache}
        )

      warmed = local_conn(params) |> ImagePlug.call(allowed_opts)
      assert warmed.status == 200
      assert PhoenixImage.Test.MemoryCache.stats(cache) == %{get_count: 1, put_count: 1}

      restricted_opts =
        ImagePlug.init(
          origin: base_url,
          allowed_fits: [:fit],
          cache: {PhoenixImage.Test.MemoryCache, store: cache}
        )

      forbidden = local_conn(params) |> ImagePlug.call(restricted_opts)
      assert forbidden.status == 403
      assert forbidden.halted
      assert forbidden.resp_body =~ "fit not allowed"
      # Authorization runs before cache lookup, so get_count must not advance.
      assert PhoenixImage.Test.MemoryCache.stats(cache) == %{get_count: 1, put_count: 1}
    end
  end

  defp pixel_at(image, x, y), do: Image.get_pixel!(image, x, y)
  defp red_dominant?([r, g, b | _]), do: r > 200 and g < 50 and b < 50
  defp green_dominant?([r, g, b | _]), do: g > 200 and r < 50 and b < 50
  defp blue_dominant?([r, g, b | _]), do: b > 200 and r < 50 and g < 50

  defp media_type(conn) do
    conn
    |> get_resp_header("content-type")
    |> List.first()
    |> String.split(";")
    |> hd()
    |> String.trim()
  end
end
