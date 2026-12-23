defmodule PhoenixImage.ImageRegressionTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias PhoenixImage.Optimizer
  alias PhoenixImage.Plug, as: ImagePlug

  @fixtures_dir Path.expand("../fixtures/images", __DIR__)
  @settings [
    :max_concurrent_jobs,
    :max_queued_jobs,
    :queue_timeout,
    :mode,
    :input_limits,
    :fetch,
    :processing
  ]

  @formats [
    {:webp, "image/webp"},
    {:avif, "image/avif"},
    {:jpg, "image/jpeg"},
    {:png, "image/png"}
  ]

  defmodule FixtureServer do
    import Plug.Conn

    def init(dir), do: dir

    def call(conn, dir) do
      name = String.trim_leading(conn.request_path, "/")
      root = Path.expand(dir)
      path = Path.expand(name, root)

      if name != "" and String.starts_with?(path, root <> "/") and File.regular?(path) do
        content_type =
          Map.get(
            %{
              ".jpg" => "image/jpeg",
              ".png" => "image/png",
              ".webp" => "image/webp",
              ".bin" => "application/octet-stream"
            },
            Path.extname(name),
            "application/octet-stream"
          )

        conn
        |> put_resp_content_type(content_type)
        |> send_resp(200, File.read!(path))
      else
        send_resp(conn, 404, "Not Found")
      end
    end
  end

  setup_all do
    available =
      for {format, mime} <- @formats do
        {format, mime, match?({:ok, _}, Vix.Vips.Foreign.find_save_buffer(".#{format}"))}
      end

    unavailable = for {format, _mime, false} <- available, do: format

    if unavailable != [] do
      IO.puts(
        "\n[ImageRegressionTest] Codec-dependent skips (encoder unavailable in local libvips): " <>
          Enum.map_join(unavailable, ", ", &Atom.to_string/1)
      )
    end

    server =
      start_supervised!(
        {Bandit, plug: {FixtureServer, @fixtures_dir}, ip: {127, 0, 0, 1}, port: 0}
      )

    {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(server)
    %{base_url: "http://127.0.0.1:#{port}", formats: available}
  end

  setup tags do
    mode = tags[:mode] || :static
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

    for key <- @settings, do: Application.delete_env(:phx_image, key)

    if mode == :protected do
      Application.put_env(:phx_image, :mode, :protected)
    end

    :ok = Application.start(:phx_image)
    :ok
  end

  for mode <- [:static, :protected] do
    describe "#{mode} mode" do
      @describetag mode: mode

      test "EXIF orientation 6 autorotates and bakes pixels on resize", %{
        base_url: base_url,
        formats: formats
      } do
        for {format, mime, available?} <- formats do
          conn =
            request(base_url, %{
              "src" => "/exif_orientation_6.jpg",
              "w" => "40",
              "h" => "40",
              "f" => Atom.to_string(format)
            })

          if available? do
            assert conn.status == 200
            assert media_type(conn) == mime
            {:ok, image} = Image.from_binary(conn.resp_body)
            # Pre-existing quirk in PhoenixImage.Optimizer pinned as current
            # behavior: without upscale, `constrain_requested_size/5` clamps the
            # box against the pre-autorotation 40x20 dimensions before libvips
            # autorotates to 20x40, fitting the rotated image inside 40x20 as
            # 10x20.
            assert {Image.width(image), Image.height(image)} == {10, 20}
            assert_orientation_cleared(image)

            assert_red_dominant(pixel!(image, 5, 4))
            assert_blue_dominant(pixel!(image, 5, 16))
          else
            assert_encoder_unavailable(conn, base_url <> "/exif_orientation_6.jpg", format)
          end
        end
      end

      test "EXIF orientation 6 preserves raw dimensions and metadata when unresized", %{
        base_url: base_url,
        formats: formats
      } do
        for {format, mime, available?} <- formats do
          conn =
            request(base_url, %{
              "src" => "/exif_orientation_6.jpg",
              "f" => Atom.to_string(format)
            })

          if available? do
            assert conn.status == 200
            assert media_type(conn) == mime
            {:ok, image} = Image.from_binary(conn.resp_body)
            assert {Image.width(image), Image.height(image)} == {40, 20}
            assert {:ok, 6} = Vix.Vips.Image.header_value(image, "orientation")
          else
            assert_encoder_unavailable(conn, base_url <> "/exif_orientation_6.jpg", format)
          end
        end
      end

      test "EXIF orientation 3 flips pixels 180 degrees on resize", %{
        base_url: base_url,
        formats: formats
      } do
        for {format, mime, available?} <- formats do
          conn =
            request(base_url, %{
              "src" => "/exif_orientation_3.jpg",
              "w" => "40",
              "h" => "40",
              "f" => Atom.to_string(format)
            })

          if available? do
            assert conn.status == 200
            assert media_type(conn) == mime
            {:ok, image} = Image.from_binary(conn.resp_body)
            assert {Image.width(image), Image.height(image)} == {40, 20}
            assert_orientation_cleared(image)

            # Source has red on the left and blue on the right; 180° flips them.
            assert_blue_dominant(pixel!(image, 8, 10))
            assert_red_dominant(pixel!(image, 32, 10))
          else
            assert_encoder_unavailable(conn, base_url <> "/exif_orientation_3.jpg", format)
          end
        end
      end

      for src <- ["/alpha_half.png", "/alpha_half.webp"] do
        test "preserves alpha on supported encoders for #{src}", %{
          base_url: base_url,
          formats: formats
        } do
          for {format, mime, available?} <- formats do
            conn =
              request(base_url, %{
                "src" => unquote(src),
                "w" => "20",
                "f" => Atom.to_string(format)
              })

            if available? do
              assert conn.status == 200
              assert media_type(conn) == mime
              {:ok, image} = Image.from_binary(conn.resp_body)
              assert {Image.width(image), Image.height(image)} == {20, 10}

              if format == :jpg do
                refute Image.has_alpha?(image)
              else
                assert Image.has_alpha?(image)
                assert alpha!(image, 4, 5) >= 240
                assert alpha!(image, 16, 5) <= 15
              end
            else
              assert_encoder_unavailable(conn, base_url <> unquote(src), format)
            end
          end
        end
      end

      test "handles extreme landscape aspect ratio without collapsing height", %{
        base_url: base_url,
        formats: formats
      } do
        for {format, mime, available?} <- formats do
          conn =
            request(base_url, %{
              "src" => "/wide_aspect.png",
              "w" => "100",
              "f" => Atom.to_string(format)
            })

          if available? do
            assert conn.status == 200
            assert media_type(conn) == mime
            {:ok, image} = Image.from_binary(conn.resp_body)
            assert {Image.width(image), Image.height(image)} == {100, 1}
          else
            assert_encoder_unavailable(conn, base_url <> "/wide_aspect.png", format)
          end
        end
      end

      test "handles extreme portrait aspect ratio without collapsing width", %{
        base_url: base_url,
        formats: formats
      } do
        for {format, mime, available?} <- formats do
          conn =
            request(base_url, %{
              "src" => "/tall_aspect.png",
              "h" => "100",
              "f" => Atom.to_string(format)
            })

          if available? do
            assert conn.status == 200
            assert media_type(conn) == mime
            {:ok, image} = Image.from_binary(conn.resp_body)
            assert {Image.width(image), Image.height(image)} == {1, 100}
          else
            assert_encoder_unavailable(conn, base_url <> "/tall_aspect.png", format)
          end
        end
      end

      test "returns controlled errors for truncated and malformed fixtures", %{
        base_url: base_url
      } do
        cases =
          unquote(
            if mode == :protected do
              Macro.escape([
                {"/truncated.png", :invalid_metadata, 422},
                {"/truncated.jpg", :invalid_metadata, 422},
                {"/truncated.webp", :invalid_image, 422},
                {"/malformed_header.bin", :unsupported_input, 415},
                {"/malformed_png_bitdepth.png", :invalid_image, 422}
              ])
            else
              Macro.escape([
                {"/truncated.png", :invalid_image, 422},
                {"/truncated.jpg", :invalid_image, 422},
                {"/truncated.webp", :invalid_image, 422},
                {"/malformed_header.bin", :invalid_image, 422},
                {"/malformed_png_bitdepth.png", :invalid_image, 422}
              ])
            end
          )

        for {path, expected_reason, expected_status} <- cases do
          assert {:error, ^expected_reason} = Optimizer.process(base_url <> path)

          conn = request(base_url, %{"src" => path})
          assert conn.status == expected_status
          assert conn.halted
        end
      end
    end
  end

  defp request(base_url, params) do
    conn(:get, "/", params)
    |> ImagePlug.call(ImagePlug.init(origin: base_url))
  end

  defp assert_encoder_unavailable(conn, source, format) do
    assert {:error, :encoder_unavailable} = Optimizer.process(source, format: format)
    assert %{status: 500, halted: true, resp_body: "Image optimization failed"} = conn
  end

  defp media_type(conn) do
    conn
    |> get_resp_header("content-type")
    |> List.first()
    |> String.split(";")
    |> hd()
    |> String.trim()
  end

  defp pixel!(image, x, y), do: Image.get_pixel!(image, x, y)

  defp alpha!(image, x, y) do
    image
    |> Image.get_pixel!(x, y)
    |> List.last()
  end

  defp assert_orientation_cleared(image) do
    # After autorotation, libvips either removes the orientation tag or resets it to 1.
    assert Vix.Vips.Image.header_value(image, "orientation") in [
             {:error, "No such field"},
             {:ok, 1}
           ]
  end

  defp assert_red_dominant([r, g, b | _]) do
    assert r > 180 and r > g + 100 and r > b + 100
  end

  defp assert_blue_dominant([r, g, b | _]) do
    assert b > 180 and b > r + 100 and b > g + 100
  end
end
