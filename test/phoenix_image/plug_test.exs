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
    # Start the mock image server
    start_supervised!({Bandit, plug: MockImageServer, scheme: :http, port: 4001})
    :ok
  end

  defp local_conn(params) do
    %{conn(:get, "/", params) | host: "localhost", scheme: :http, port: 4001}
  end

  describe "success transforms contract" do
    test "resizes with width+height by fitting inside box" do
      conn =
        local_conn(%{
          "src" => "http://localhost:4001/image.png",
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

    test "resizes image by width and preserves aspect ratio" do
      conn = local_conn(%{"src" => "http://localhost:4001/image.png", "w" => "100"})

      conn = PhoenixImage.Plug.call(conn, [])

      assert conn.status == 200
      {:ok, image} = Image.from_binary(conn.resp_body)
      assert Image.width(image) == 100
      assert Image.height(image) == 50
    end

    test "resizes image by height and preserves aspect ratio" do
      conn = local_conn(%{"src" => "http://localhost:4001/image.png", "h" => "20"})

      conn = PhoenixImage.Plug.call(conn, [])

      assert conn.status == 200
      {:ok, image} = Image.from_binary(conn.resp_body)
      assert Image.height(image) == 20
      assert Image.width(image) == 40
    end

    test "supports all output formats" do
      expected_media = %{
        "webp" => "image/webp",
        "avif" => "image/avif",
        "jpg" => "image/jpeg",
        "png" => "image/png"
      }

      for format <- ~w(webp avif jpg png) do
        conn = local_conn(%{"src" => "http://localhost:4001/image.png", "f" => format})
        conn = PhoenixImage.Plug.call(conn, [])

        assert conn.status == 200
        assert media_type(conn) == Map.fetch!(expected_media, format)
        assert byte_size(conn.resp_body) > 0
      end
    end

    test "defaults to webp format when f missing" do
      conn = local_conn(%{"src" => "http://localhost:4001/image.png"})
      conn = PhoenixImage.Plug.call(conn, [])

      assert conn.status == 200
      assert media_type(conn) == "image/webp"
    end

    test "treats blank width, height, and quality as omitted" do
      params = %{"src" => "http://localhost:4001/image.png", "f" => "webp"}
      omitted = PhoenixImage.Plug.call(local_conn(params), [])

      blank =
        PhoenixImage.Plug.call(
          local_conn(Map.merge(params, %{"w" => "", "h" => "", "q" => ""})),
          []
        )

      assert blank.status == 200
      assert blank.resp_body == omitted.resp_body
    end

    test "does not upscale by default and marks header when skipped" do
      conn = local_conn(%{"src" => "http://localhost:4001/image.png", "w" => "400"})
      conn = PhoenixImage.Plug.call(conn, [])

      assert conn.status == 200
      {:ok, image} = Image.from_binary(conn.resp_body)
      assert Image.width(image) == 200
      assert Image.height(image) == 100
      assert get_resp_header(conn, "x-phoenix-image-upscale") == ["skipped"]
    end

    test "allows opt-in upscale within 2x cap" do
      conn =
        local_conn(%{
          "src" => "http://localhost:4001/image.png",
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

    test "clamps opt-in upscale at 2x and marks header when skipped" do
      conn =
        local_conn(%{
          "src" => "http://localhost:4001/image.png",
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

  describe "validation and host policy contract" do
    test "returns 400 when src parameter is missing" do
      conn = local_conn(%{})
      conn = PhoenixImage.Plug.call(conn, [])

      assert conn.status == 400
      assert conn.resp_body =~ "Invalid parameters:"
    end

    test "returns 400 for non-http schemes" do
      conn = local_conn(%{"src" => "ftp://localhost:4001/image.png"})
      conn = PhoenixImage.Plug.call(conn, [])

      assert conn.status == 400
      assert conn.resp_body =~ "Invalid parameters:"
    end

    test "returns 400 for invalid width" do
      conn = local_conn(%{"src" => "http://localhost:4001/image.png", "w" => "abc"})
      conn = PhoenixImage.Plug.call(conn, [])

      assert conn.status == 400
      assert conn.resp_body =~ "Width (w) must be a whole number from 1 to 8192 pixels"
    end

    test "returns 400 for width over max" do
      conn = local_conn(%{"src" => "http://localhost:4001/image.png", "w" => "9000"})
      conn = PhoenixImage.Plug.call(conn, [])

      assert conn.status == 400
      assert conn.resp_body =~ "Width (w) must be a whole number from 1 to 8192 pixels"
    end

    test "returns 400 for quality out of range" do
      conn = local_conn(%{"src" => "http://localhost:4001/image.png", "q" => "101"})
      conn = PhoenixImage.Plug.call(conn, [])

      assert conn.status == 400
      assert conn.resp_body =~ "Quality (q) must be a whole number from 1 to 100"
    end

    test "returns 400 for unknown format" do
      conn = local_conn(%{"src" => "http://localhost:4001/image.png", "f" => "gif"})
      conn = PhoenixImage.Plug.call(conn, [])

      assert conn.status == 400
      assert conn.resp_body =~ "Invalid parameters:"
    end

    test "returns 400 for invalid upscale value" do
      conn = local_conn(%{"src" => "http://localhost:4001/image.png", "upscale" => "yes"})
      conn = PhoenixImage.Plug.call(conn, [])

      assert conn.status == 400
      assert conn.resp_body =~ "Invalid parameters:"
    end

    test "allows root-relative src on same host" do
      conn = local_conn(%{"src" => "/images/logo.png"})
      conn = PhoenixImage.Plug.call(conn, [])

      assert conn.status == 200
      {:ok, image} = Image.from_binary(conn.resp_body)
      assert Image.width(image) == 240
      assert media_type(conn) == "image/webp"
    end

    test "returns 403 when host is not same host or allowlisted" do
      conn = local_conn(%{"src" => "http://example.com/image.png"})
      conn = PhoenixImage.Plug.call(conn, [])

      assert conn.status == 403
      assert conn.resp_body =~ "Forbidden:"
    end

    test "allows explicit allowlisted host" do
      conn = local_conn(%{"src" => "http://127.0.0.1:4001/image.png"})
      conn = PhoenixImage.Plug.call(conn, allowed_hosts: ["127.0.0.1"])

      assert conn.status == 200
      assert media_type(conn) == "image/webp"
    end
  end

  describe "upstream and options contract" do
    for path <- ~w(/object.json /array.json /malformed.png) do
      test "returns controlled optimizer and Plug errors for #{path}" do
        source = "http://localhost:4001" <> unquote(path)

        assert {:error, "Image processing failed: " <> reason} =
                 PhoenixImage.Optimizer.process(source)

        conn = PhoenixImage.Plug.call(local_conn(%{"src" => source}), [])

        assert conn.status == 500
        assert conn.resp_body == "Error: Image processing failed: " <> reason
      end
    end

    test "rejects a non-binary body returned by a custom Req response step" do
      source =
        Req.new(url: "http://localhost:4001/object.json")
        |> Req.Request.append_response_steps(
          parse_json: fn {request, response} ->
            {request, %{response | body: Jason.decode!(response.body)}}
          end
        )

      assert {:error, "Failed to fetch image: expected a binary body"} =
               PhoenixImage.Optimizer.process(source)
    end

    test "returns 404 when source image is not found" do
      conn =
        local_conn(%{
          "src" => "http://localhost:4001/non-existent.png"
        })

      conn = PhoenixImage.Plug.call(conn, [])

      assert conn.status == 404
      assert conn.resp_body =~ "Error:"
    end

    test "uses cache-control option override" do
      conn =
        local_conn(%{
          "src" => "http://localhost:4001/image.png"
        })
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
