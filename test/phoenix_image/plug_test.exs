defmodule PhoenixImage.PlugTest do
  use ExUnit.Case, async: true
  import Plug.Test
  import Plug.Conn

  defmodule MockImageServer do
    use Plug.Router

    plug :match
    plug :dispatch

    get "/image.png" do
      # Create a 200x100 red PNG to test aspect ratio (2:1)
      {:ok, image} = Image.new(200, 100, color: :red)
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
    # Start the mock image server
    start_supervised!({Bandit, plug: MockImageServer, scheme: :http, port: 4001})
    :ok
  end

  test "returns 200 OK with processed image and cache headers" do
    conn = conn(:get, "/", %{
      "src" => "http://localhost:4001/image.png",
      "w" => "5",
      "h" => "5",
      "f" => "webp"
    })

    conn = PhoenixImage.Plug.call(conn, [])

    assert conn.status == 200
    {:ok, image} = Image.from_binary(conn.resp_body)
    assert Image.width(image) == 5
    assert Image.height(image) == 5
    assert get_resp_header(conn, "content-type") == ["image/webp; charset=utf-8"]
    assert get_resp_header(conn, "cache-control") == ["public, max-age=31536000, immutable"]
    assert byte_size(conn.resp_body) > 0
  end

  test "resizes image to 150px width and preserves aspect ratio" do
    conn = conn(:get, "/", %{
      "src" => "http://localhost:4001/image.png",
      "w" => "100"
    })

    conn = PhoenixImage.Plug.call(conn, [])

    assert conn.status == 200
    {:ok, image} = Image.from_binary(conn.resp_body)
    assert Image.width(image) == 100
    # Original is 200x100 (2:1), so 100w -> 50h
    assert Image.height(image) == 50
  end

  test "resizes image to 20px height and preserves aspect ratio" do
    conn = conn(:get, "/", %{
      "src" => "http://localhost:4001/image.png",
      "h" => "20"
    })

    conn = PhoenixImage.Plug.call(conn, [])

    assert conn.status == 200
    {:ok, image} = Image.from_binary(conn.resp_body)
    assert Image.height(image) == 20
    # Original is 200x100 (2:1), so 20h -> 40w
    assert Image.width(image) == 40
  end

  test "returns 404 when source image is not found" do
    conn = conn(:get, "/", %{
      "src" => "http://localhost:4001/non-existent.png"
    })

    conn = PhoenixImage.Plug.call(conn, [])

    assert conn.status == 404
    assert conn.resp_body =~ "status 404"
  end

  test "returns 400 when src parameter is missing" do
    conn = conn(:get, "/", %{})

    conn = PhoenixImage.Plug.call(conn, [])

    assert conn.status == 400
    assert conn.resp_body =~ "Missing 'src' parameter"
  end
end
