defmodule PhoenixImage.SigningTest do
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest
  import Plug.Conn
  import Plug.Test

  alias PhoenixImage.{Component, Signing}
  alias PhoenixImage.Plug, as: ImagePlug

  @path "/images/optimize"
  @source "/image.png?album=a%26b&token=a+b%2Bc"
  @provider {__MODULE__, :key}
  @secret :binary.copy("signed-image-test-key-", 2)

  def key, do: Process.get(:image_signing_key, @secret)
  def failing_key, do: raise(@secret)

  defmodule Fixture do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, %{test: test, png: png}) do
      send(test, {:upstream, conn.request_path, conn.query_string})
      conn |> put_resp_content_type("image/png") |> send_resp(200, png)
    end
  end

  test "manual URLs round-trip exact nested queries and verified transformations" do
    origin = start_fixture()
    url = sign(src: @source, w: 80, h: 40, q: 70, f: "png", upscale: false)
    # An earlier Plug may have populated query_params. Verify and validate the raw query.
    request = %{conn(:get, url) | query_params: %{"src" => "/different.png", "w" => "12"}}

    response =
      ImagePlug.call(request, signing: @provider, origin: origin, cache_control: "public")

    assert response.status == 200
    assert get_resp_header(response, "cache-control") == ["private, no-store"]
    assert get_resp_header(response, "content-type") == ["image/png"]
    assert get_resp_header(response, "x-content-type-options") == ["nosniff"]
    assert_receive {:upstream, "/image.png", "album=a%26b&token=a+b%2Bc"}
    assert {:ok, image} = Image.from_binary(response.resp_body)
    assert {Image.width(image), Image.height(image)} == {80, 40}
    refute url =~ @secret
  end

  test "canonical signatures are independent of ordering and equivalent outer encodings" do
    url = sign(src: "/image.png?name=two words", w: "040")
    assert url == sign(w: "040", src: "/image.png?name=two words")
    query = URI.parse(url).query

    reordered =
      query |> String.split("&") |> Enum.reverse() |> Enum.join("&") |> String.replace("%20", "+")

    assert {:ok, %{"src" => "/image.png?name=two words", "w" => "040"}} =
             Signing.verify(@path, reordered, @provider, 100)
  end

  test "issuance and verification agree on the encoded query size limit" do
    prefix = "/image.png?label="
    overhead = byte_size(URI.parse(sign(src: prefix)).query)
    source = prefix <> String.duplicate("a", 1_000_000 - overhead)
    query = URI.parse(sign(src: source)).query

    assert byte_size(query) == 1_000_000
    assert {:ok, %{"src" => ^source}} = Signing.verify(@path, query, @provider, 100)

    assert_raise ArgumentError, "signed optimizer query exceeds 1000000 bytes", fn ->
      sign(src: source <> "a")
    end
  end

  test "canonical route paths are emitted and verified unchanged" do
    for path <- ["/", @path, "/v1/caf%C3%A9/optimize%20image", "/v1.0/~icons/optimize%2Epng"] do
      url = Signing.sign_url(path, %{src: @source}, key_provider: @provider)
      assert %URI{path: ^path, query: query} = URI.parse(url)
      assert {:ok, %{"src" => @source}} = Signing.verify(path, query, @provider, 100)
    end
  end

  test "noncanonical route paths are rejected rather than normalized" do
    for path <- [
          "images/optimize",
          "//example.com/optimize",
          "/café/optimize",
          "/images with spaces/optimize",
          "/images[old]/optimize",
          "/images\\optimize",
          "/images/optimize?w=10",
          "/images/optimize#top",
          "/images/%",
          "/images/%2",
          "/images/%2g",
          "/./optimize",
          "/images/..",
          "/images/%2E/optimize",
          "/images/%2e%2E/optimize",
          "/images/.%2e/optimize",
          "/images/%2E."
        ] do
      assert_raise ArgumentError,
                   "signed optimizer URL requires a canonical URL-encoded root-relative path",
                   fn ->
                     Signing.sign_url(path, %{src: @source}, key_provider: @provider)
                   end
    end
  end

  test "changing route, source, any transformation or expiry invalidates a signature" do
    url = sign([src: @source, w: 80, h: 40, q: 70, f: "png", upscale: false], expires_at: 120)
    query = URI.parse(url).query
    assert {:error, :invalid_signature} = Signing.verify("/other", query, @provider, 100)

    params = URI.decode_query(query)

    for {key, replacement} <- [
          {"src", String.replace(@source, "%26", "%26%26")},
          {"w", "080"},
          {"h", "41"},
          {"q", "71"},
          {"f", "webp"},
          {"upscale", "true"},
          {"exp", "121"}
        ] do
      modified = URI.encode_query(Map.put(params, key, replacement))
      missing = URI.encode_query(Map.delete(params, key))
      assert {:error, :invalid_signature} = Signing.verify(@path, modified, @provider, 100)
      assert {:error, :invalid_signature} = Signing.verify(@path, missing, @provider, 100)
    end

    omitted_width = URI.parse(sign(src: @source)).query

    assert {:error, :invalid_signature} =
             Signing.verify(@path, omitted_width <> "&w=", @provider, 100)
  end

  test "expiry is optional and the expiry second is exclusive" do
    query = URI.parse(sign([src: @source], expires_at: 120)).query
    assert {:ok, %{"src" => @source}} = Signing.verify(@path, query, @provider, 119)
    assert {:error, :invalid_signature} = Signing.verify(@path, query, @provider, 120)
    assert {:error, :invalid_signature} = Signing.verify(@path, query, @provider, 121)

    permanent = URI.parse(sign(src: @source)).query
    assert {:ok, %{"src" => @source}} = Signing.verify(@path, permanent, @provider, 999_999)
  end

  test "signed mode rejects missing, altered and ambiguous queries before validation or fetch" do
    origin = start_fixture()
    url = sign(src: @source, w: 80)
    opts = ImagePlug.init(origin: origin, signing: @provider, allowed_widths: [80])

    for rejected <- [
          @path <> "?" <> URI.encode_query(src: @source, w: "invalid"),
          String.replace(url, "w=80", "w=invalid"),
          String.replace(url, @path, "/other"),
          String.replace(url, ~r/sig=[^&]+/, "sig=" <> String.duplicate("A", 43)),
          sign([src: @source], expires_at: 1),
          url <> "&w=80",
          url <> "&%77=80",
          url <> "&sig=other",
          url <> "&w[]=80",
          url <> "&src%5Bvalue%5D=x",
          url <> "&other=x",
          url <> "&h",
          url <> "&h=%",
          url <> "&h=%ff",
          url <> "&"
        ] do
      response = ImagePlug.call(conn(:get, rejected), opts)
      assert response.status == 403
      assert response.halted
      assert response.resp_body == "Forbidden: invalid image signature"
      assert get_resp_header(response, "cache-control") == ["private, no-store"]
      assert get_resp_header(response, "x-content-type-options") == ["nosniff"]
    end

    refute_received {:upstream, _, _}

    # A valid signature still goes through the route's validation and policies.
    response = ImagePlug.call(conn(:get, sign(src: @source, w: "invalid")), opts)
    assert response.status == 400
    assert get_resp_header(response, "cache-control") == ["private, no-store"]
    assert get_resp_header(response, "x-content-type-options") == ["nosniff"]

    response = ImagePlug.call(conn(:get, sign(src: "https://example.com/image.png")), opts)
    assert response.status == 403
    assert response.resp_body == "Forbidden: src origin not allowed"
    assert get_resp_header(response, "x-content-type-options") == ["nosniff"]

    response = ImagePlug.call(conn(:get, sign(src: @source, w: 81)), opts)
    assert response.status == 403
    assert response.resp_body == "Forbidden: w not allowed"
    assert get_resp_header(response, "cache-control") == ["private, no-store"]
    assert get_resp_header(response, "x-content-type-options") == ["nosniff"]
    refute_received {:upstream, _, _}
  end

  test "runtime provider is resolved after Plug initialization and weak or failing keys fail closed" do
    opts = ImagePlug.init(signing: @provider)
    url = sign(src: @source)
    Process.put(:image_signing_key, :binary.copy("new-key-", 4))
    assert ImagePlug.call(conn(:get, url), opts).resp_body == "Forbidden: invalid image signature"

    assert ImagePlug.call(conn(:get, sign(src: @source)), opts).resp_body ==
             "Forbidden: src origin not allowed"

    Process.put(:image_signing_key, String.duplicate("x", 31))

    for provider <- [@provider, {__MODULE__, :failing_key}] do
      assert ImagePlug.call(conn(:get, url), signing: provider).resp_body ==
               "Forbidden: invalid image signature"

      assert_raise ArgumentError,
                   "image signing key provider must return at least 32 bytes",
                   fn ->
                     sign([src: @source], key_provider: provider)
                   end
    end

    assert_raise ArgumentError, "image signing requires a {module, function} key provider", fn ->
      ImagePlug.init(signing: @secret)
    end
  end

  test "component signs its rendered fallback and every srcset candidate for the chosen path" do
    origin = start_fixture()
    old_config = Application.fetch_env(:phx_image, :image_component)

    on_exit(fn ->
      case old_config do
        {:ok, config} -> Application.put_env(:phx_image, :image_component, config)
        :error -> Application.delete_env(:phx_image, :image_component)
      end
    end)

    Application.put_env(:phx_image, :image_component,
      signing: @provider,
      signature_ttl: 300,
      image_sizes: [40, 60]
    )

    path = "/prefix" <> @path

    assigns = [
      src: @source,
      alt: "Fixture",
      width: 80,
      height: 40,
      intrinsic_width: 200,
      intrinsic_height: 100,
      quality: 70,
      path: path
    ]

    html = render_component(&Component.image/1, assigns)
    [_, fallback] = Regex.run(~r/src="([^"]+)"/, html)
    [_, srcset] = Regex.run(~r/srcset="([^"]+)"/, html)
    refute html =~ @secret

    candidates = for candidate <- String.split(srcset, ", "), do: String.split(candidate)
    assert [[_, "40w"], [_, "60w"], [_, "80w"], [_, "160w"]] = candidates

    opts =
      ImagePlug.init(
        signing: @provider,
        origin: origin,
        allowed_widths: [40, 60, 80, 160],
        allowed_heights: [40],
        allowed_qualities: [70],
        allowed_formats: [:webp]
      )

    verified =
      for url <- [fallback | Enum.map(candidates, &hd/1)] do
        url = String.replace(url, "&amp;", "&")
        assert %URI{path: ^path, query: query} = URI.parse(url)
        assert %{"exp" => expiry} = URI.decode_query(query)
        assert {:ok, params} = Signing.verify(path, query, @provider)
        assert params["src"] == @source
        assert params["q"] == "70"
        response = ImagePlug.call(conn(:get, url), opts)
        assert response.status == 200
        assert get_resp_header(response, "cache-control") == ["private, no-store"]
        assert_receive {:upstream, "/image.png", "album=a%26b&token=a+b%2Bc"}
        {params["w"], params["h"], expiry}
      end

    assert [
             {"80", "40", expiry},
             {"40", nil, expiry},
             {"60", nil, expiry},
             {"80", nil, expiry},
             {"160", nil, expiry}
           ] = verified
  end

  test "signed URLs include and verify fit=crop and reject tampering" do
    origin = start_fixture()
    atom_url = sign(src: @source, w: 80, h: 80, fit: :crop, f: "png")
    str_url = sign(src: @source, w: 80, h: 80, fit: "crop", f: "png")
    assert atom_url == str_url
    assert atom_url =~ "fit=crop"

    response =
      ImagePlug.call(conn(:get, atom_url), signing: @provider, origin: origin)

    assert response.status == 200
    assert {:ok, image} = Image.from_binary(response.resp_body)
    assert {Image.width(image), Image.height(image)} == {80, 80}

    query = URI.parse(atom_url).query
    tampered_fit = String.replace(query, "fit=crop", "fit=fit")
    assert {:error, :invalid_signature} = Signing.verify(@path, tampered_fit, @provider)

    dropped_fit = String.replace(query, "fit=crop&", "")
    assert {:error, :invalid_signature} = Signing.verify(@path, dropped_fit, @provider)

    default_url = sign(src: @source, w: 80, h: 80)
    refute default_url =~ "fit="
    added_fit = URI.parse(default_url).query <> "&fit=crop"
    assert {:error, :invalid_signature} = Signing.verify(@path, added_fit, @provider)
  end

  defp sign(params, opts \\ []) do
    Signing.sign_url(@path, params, Keyword.put_new(opts, :key_provider, @provider))
  end

  defp start_fixture do
    image = Image.new!(200, 100, color: :red)
    {:ok, png} = Image.write(image, :memory, suffix: ".png")

    server =
      start_supervised!(
        {Bandit, plug: {Fixture, %{test: self(), png: png}}, ip: {127, 0, 0, 1}, port: 0}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    "http://127.0.0.1:#{port}"
  end
end
