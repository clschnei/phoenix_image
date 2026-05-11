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

    match _ do
      send_resp(conn, 404, "Not Found")
    end
  end

  setup_all do
    start_supervised!({Bandit, plug: MockImageServer, scheme: :http, port: 4011})
    :ok
  end

  setup do
    old = Application.get_env(:phoenix_image, :image_component)

    Application.put_env(:phoenix_image, :image_component,
      optimize_path: "/images/optimize",
      device_sizes: [320, 640, 1024],
      image_sizes: [16, 32, 64, 128],
      allowed_hosts: ["localhost"]
    )

    on_exit(fn ->
      if is_nil(old) do
        Application.delete_env(:phoenix_image, :image_component)
      else
        Application.put_env(:phoenix_image, :image_component, old)
      end
    end)

    :ok
  end

  test "renders next-like img attrs and optimized src/srcset" do
    html =
      render_component(&Component.image/1,
        src: "http://localhost:4011/image.png",
        alt: "Red box",
        width: 200,
        height: 100,
        sizes: "100vw"
      )

    assert html =~ ~s(src="/images/optimize?)
    assert html =~ ~s(alt="Red box")
    assert html =~ ~s(width="200")
    assert html =~ ~s(height="100")
    assert html =~ ~s(srcset=")
  end

  test "generated src URL resolves through plug pipeline" do
    attrs =
      Component.image_attrs(
        src: "http://localhost:4011/image.png",
        alt: "Red box",
        width: 120,
        height: 60,
        quality: 70
      )

    conn = run_optimize_request(attrs.src)

    assert conn.status == 200
    assert get_resp_header(conn, "content-type") |> hd() |> String.starts_with?("image/")
    {:ok, image} = Image.from_binary(conn.resp_body)
    assert Image.width(image) == 120
    assert Image.height(image) == 60
  end

  test "fill disallows width/height" do
    assert_raise ArgumentError, "fill=true cannot be used with width/height", fn ->
      Component.image_attrs(
        src: "http://localhost:4011/image.png",
        alt: "Red box",
        fill: true,
        width: 100
      )
    end
  end

  test "requires width and height when fill=false" do
    assert_raise ArgumentError, "width and height are required when fill is false", fn ->
      Component.image_attrs(src: "http://localhost:4011/image.png", alt: "Red box", width: 100)
    end
  end

  test "preload sets eager loading and fetch priority" do
    attrs =
      Component.image_attrs(
        src: "http://localhost:4011/image.png",
        alt: "Red box",
        width: 120,
        height: 60,
        preload: true
      )

    assert attrs.loading == "eager"
    assert attrs.fetchpriority == "high"
  end

  test "unoptimized bypasses optimize url and srcset" do
    attrs =
      Component.image_attrs(
        src: "http://localhost:4011/image.png",
        alt: "Red box",
        width: 120,
        height: 60,
        unoptimized: true
      )

    assert attrs.src == "http://localhost:4011/image.png"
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

  defp run_optimize_request(url) do
    %URI{path: path, query: query} = URI.parse(url)
    params = URI.decode_query(query || "")

    conn =
      %{conn(:get, path, params) | host: "localhost", scheme: :http, port: 4011}

    PhoenixImage.Plug.call(conn, allowed_hosts: ["localhost"])
  end
end
