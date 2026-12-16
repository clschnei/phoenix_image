defmodule PhoenixImage.PlugTest do
  use ExUnit.Case, async: true
  import Plug.Conn
  import Plug.Test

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

  defp local_conn(port, params) do
    %{conn(:get, "/", params) | host: "localhost", scheme: :http, port: port}
  end

  describe "success transforms contract" do
    test "resizes with width+height by fitting inside box", %{port: port, image_url: image_url} do
      conn =
        local_conn(port, %{
          "src" => image_url,
          "w" => "5",
          "h" => "5",
          "f" => "webp"
        })

      conn = PhoenixImage.Plug.call(conn, [])

      assert conn.status == 200
      {:ok, image} = Image.from_binary(conn.resp_body)
      assert Image.width(image) == 5
      assert Image.height(image) == 3
      assert media_type(conn) == "image/webp"
      assert get_resp_header(conn, "cache-control") == ["public, max-age=31536000, immutable"]
    end

    test "resizes image by width and preserves aspect ratio", %{port: port, image_url: image_url} do
      conn = local_conn(port, %{"src" => image_url, "w" => "100"})

      conn = PhoenixImage.Plug.call(conn, [])

      assert conn.status == 200
      {:ok, image} = Image.from_binary(conn.resp_body)
      assert Image.width(image) == 100
      assert Image.height(image) == 50
    end

    test "resizes image by height and preserves aspect ratio", %{port: port, image_url: image_url} do
      conn = local_conn(port, %{"src" => image_url, "h" => "20"})

      conn = PhoenixImage.Plug.call(conn, [])

      assert conn.status == 200
      {:ok, image} = Image.from_binary(conn.resp_body)
      assert Image.height(image) == 20
      assert Image.width(image) == 40
    end

    test "serves supported output formats and handles missing encoders", %{
      port: port,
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
          port
          |> local_conn(%{"src" => image_url, "f" => Atom.to_string(format)})
          |> PhoenixImage.Plug.call([])

        case Vix.Vips.Foreign.find_save_buffer(".#{format}") do
          {:ok, _} ->
            assert conn.status == 200
            assert media_type(conn) == mime
            assert byte_size(conn.resp_body) > 0

          {:error, _} ->
            assert {:error, :encoder_unavailable} =
                     PhoenixImage.Optimizer.process(image_url, format: format)

            assert %{status: 500, halted: true, resp_body: "Image optimization failed"} = conn
        end
      end
    end

    test "defaults to webp format when f missing", %{port: port, image_url: image_url} do
      conn = local_conn(port, %{"src" => image_url})
      conn = PhoenixImage.Plug.call(conn, [])

      assert conn.status == 200
      assert media_type(conn) == "image/webp"
    end

    test "treats blank width, height, and quality as omitted", %{port: port, image_url: image_url} do
      params = %{"src" => image_url, "f" => "webp"}
      omitted = PhoenixImage.Plug.call(local_conn(port, params), [])

      blank =
        PhoenixImage.Plug.call(
          local_conn(port, Map.merge(params, %{"w" => "", "h" => "", "q" => ""})),
          []
        )

      assert blank.status == 200
      assert blank.resp_body == omitted.resp_body
    end

    test "does not upscale by default and marks header when skipped", %{
      port: port,
      image_url: image_url
    } do
      conn = local_conn(port, %{"src" => image_url, "w" => "400"})
      conn = PhoenixImage.Plug.call(conn, [])

      assert conn.status == 200
      {:ok, image} = Image.from_binary(conn.resp_body)
      assert Image.width(image) == 200
      assert Image.height(image) == 100
      assert get_resp_header(conn, "x-phoenix-image-upscale") == ["skipped"]
    end

    test "allows opt-in upscale within 2x cap", %{port: port, image_url: image_url} do
      conn =
        local_conn(port, %{
          "src" => image_url,
          "w" => "300",
          "upscale" => "true"
        })

      conn = PhoenixImage.Plug.call(conn, [])

      assert conn.status == 200
      {:ok, image} = Image.from_binary(conn.resp_body)
      assert Image.width(image) == 300
      assert Image.height(image) == 150
      assert get_resp_header(conn, "x-phoenix-image-upscale") == []
    end

    test "clamps opt-in upscale at 2x and marks header when skipped", %{
      port: port,
      image_url: image_url
    } do
      conn =
        local_conn(port, %{
          "src" => image_url,
          "w" => "1000",
          "upscale" => "true"
        })

      conn = PhoenixImage.Plug.call(conn, [])

      assert conn.status == 200
      {:ok, image} = Image.from_binary(conn.resp_body)
      assert Image.width(image) == 400
      assert Image.height(image) == 200
      assert get_resp_header(conn, "x-phoenix-image-upscale") == ["skipped"]
    end
  end

  describe "route variant policy" do
    test "allows requested dimensions and leaves omitted dimensions unconstrained", %{port: port} do
      opts =
        PhoenixImage.Plug.init(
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
          PhoenixImage.Plug.call(local_conn(port, Map.put(params, "src", "/image.png")), opts)

        assert conn.status == 200
        assert media_type(conn) == "image/webp"
        assert {:ok, image} = Image.from_binary(conn.resp_body)
        assert {Image.width(image), Image.height(image)} == expected_size
      end
    end

    test "rejects each disallowed value, including omitted or blank defaults", %{port: port} do
      opts =
        PhoenixImage.Plug.init(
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

        conn = PhoenixImage.Plug.call(local_conn(port, request), opts)

        assert conn.status == 403
        assert conn.resp_body == "Forbidden: #{param} not allowed"
      end

      conn = PhoenixImage.Plug.call(local_conn(port, params), opts)
      assert conn.status == 200
      assert media_type(conn) == "image/png"
    end

    test "keeps malformed values and out-of-range values on the 400 path", %{port: port} do
      opts = PhoenixImage.Plug.init(allowed_widths: [], allowed_heights: [], allowed_formats: [])

      for {param, value} <- [{"w", "8193"}, {"h", "0"}, {"q", "101"}, {"f", ""}] do
        conn =
          PhoenixImage.Plug.call(local_conn(port, %{"src" => "/image.png", param => value}), opts)

        assert conn.status == 400
      end
    end

    test "an empty dimension allowlist only allows omission", %{port: port} do
      opts = PhoenixImage.Plug.init(allowed_widths: [])

      assert PhoenixImage.Plug.call(local_conn(port, %{"src" => "/image.png"}), opts).status ==
               200

      assert PhoenixImage.Plug.call(local_conn(port, %{"src" => "/image.png", "w" => "1"}), opts).status ==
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
          PhoenixImage.Plug.init([{key, value}])
        end
      end
    end
  end

  describe "validation and host policy contract" do
    test "returns 400 when src parameter is missing", %{port: port} do
      conn = local_conn(port, %{})
      conn = PhoenixImage.Plug.call(conn, [])

      assert conn.status == 400
      assert conn.resp_body =~ "Invalid parameters:"
    end

    test "returns 400 for non-http schemes", %{port: port} do
      conn = local_conn(port, %{"src" => "ftp://localhost:#{port}/image.png"})
      conn = PhoenixImage.Plug.call(conn, [])

      assert conn.status == 400
      assert conn.resp_body =~ "Invalid parameters:"
    end

    test "returns 400 for invalid width", %{port: port, image_url: image_url} do
      conn = local_conn(port, %{"src" => image_url, "w" => "abc"})
      conn = PhoenixImage.Plug.call(conn, [])

      assert conn.status == 400
      assert conn.resp_body =~ "Width (w) must be a whole number from 1 to 8192 pixels"
    end

    test "returns 400 for width over max", %{port: port, image_url: image_url} do
      conn = local_conn(port, %{"src" => image_url, "w" => "9000"})
      conn = PhoenixImage.Plug.call(conn, [])

      assert conn.status == 400
      assert conn.resp_body =~ "Width (w) must be a whole number from 1 to 8192 pixels"
    end

    test "returns 400 for quality out of range", %{port: port, image_url: image_url} do
      conn = local_conn(port, %{"src" => image_url, "q" => "101"})
      conn = PhoenixImage.Plug.call(conn, [])

      assert conn.status == 400
      assert conn.resp_body =~ "Quality (q) must be a whole number from 1 to 100"
    end

    test "returns 400 for unknown format", %{port: port, image_url: image_url} do
      conn = local_conn(port, %{"src" => image_url, "f" => "gif"})
      conn = PhoenixImage.Plug.call(conn, [])

      assert conn.status == 400
      assert conn.resp_body =~ "Invalid parameters:"
    end

    test "returns 400 for invalid upscale value", %{port: port, image_url: image_url} do
      conn = local_conn(port, %{"src" => image_url, "upscale" => "yes"})
      conn = PhoenixImage.Plug.call(conn, [])

      assert conn.status == 400
      assert conn.resp_body =~ "Invalid parameters:"
    end

    test "allows root-relative src on same host", %{port: port} do
      conn = local_conn(port, %{"src" => "/images/logo.png"})
      conn = PhoenixImage.Plug.call(conn, [])

      assert conn.status == 200
      {:ok, image} = Image.from_binary(conn.resp_body)
      assert Image.width(image) == 240
      assert media_type(conn) == "image/webp"
    end

    test "returns 403 when host is not same host or allowlisted", %{port: port} do
      conn = local_conn(port, %{"src" => "http://example.com/image.png"})
      conn = PhoenixImage.Plug.call(conn, [])

      assert conn.status == 403
      assert conn.resp_body =~ "Forbidden:"
    end

    test "allows explicit allowlisted host", %{port: port} do
      conn = local_conn(port, %{"src" => "http://127.0.0.1:#{port}/image.png"})
      conn = PhoenixImage.Plug.call(conn, allowed_hosts: ["127.0.0.1"])

      assert conn.status == 200
      assert media_type(conn) == "image/webp"
    end
  end

  describe "upstream and options contract" do
    for path <- ~w(/object.json /array.json /malformed.png) do
      test "returns controlled optimizer and Plug errors for #{path}", %{
        port: port,
        base_url: base_url
      } do
        source = base_url <> unquote(path)

        assert {:error, :invalid_image} = PhoenixImage.Optimizer.process(source)

        conn = PhoenixImage.Plug.call(local_conn(port, %{"src" => source}), [])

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

    test "returns 404 when source image is not found", %{port: port, base_url: base_url} do
      conn = local_conn(port, %{"src" => base_url <> "/non-existent.png"})
      conn = PhoenixImage.Plug.call(conn, [])

      assert %{status: 404, halted: true, resp_body: "Source image not found"} = conn
    end

    test "uses cache-control option override", %{port: port, image_url: image_url} do
      conn =
        local_conn(port, %{"src" => image_url})
        |> PhoenixImage.Plug.call(cache_control: "public, max-age=60")

      assert conn.status == 200
      assert get_resp_header(conn, "cache-control") == ["public, max-age=60"]
    end
  end

  defp media_type(conn) do
    conn
    |> get_resp_header("content-type")
    |> List.first()
    |> String.split(";")
    |> hd()
    |> String.trim()
  end
end
