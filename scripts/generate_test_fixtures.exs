# Generates synthetic, reproducible regression fixtures for PhoenixImage tests.
#
# Run from the repository root:
#
#     mix run scripts/generate_test_fixtures.exs
#
# All fixtures are created locally with `Image` (libvips) and simple binary
# manipulation—no external assets are downloaded or copied.

defmodule PhoenixImage.FixtureGenerator do
  @dir Path.expand("../test/fixtures/images", __DIR__)

  def run do
    File.mkdir_p!(@dir)

    write("exif_orientation_6.jpg", exif_orientation_jpeg(6))
    write("exif_orientation_3.jpg", exif_orientation_jpeg(3))

    alpha = half_alpha_image()
    write("alpha_half.png", Image.write!(alpha, :memory, suffix: ".png"))
    write("alpha_half.webp", Image.write!(alpha, :memory, suffix: ".webp", quality: 100))

    wide = Image.new!(400, 4, color: :blue)
    write("wide_aspect.png", Image.write!(wide, :memory, suffix: ".png"))

    tall = Image.new!(4, 400, color: :green)
    write("tall_aspect.png", Image.write!(tall, :memory, suffix: ".png"))

    base = Image.new!(40, 20, color: :red)
    base_png = Image.write!(base, :memory, suffix: ".png")
    base_jpg = Image.write!(base, :memory, suffix: ".jpg", quality: 80)
    base_webp = Image.write!(base, :memory, suffix: ".webp", quality: 80)

    write("truncated.png", binary_part(base_png, 0, div(byte_size(base_png), 2)))
    write("truncated.jpg", binary_part(base_jpg, 0, div(byte_size(base_jpg), 2)))
    write("truncated.webp", binary_part(base_webp, 0, div(byte_size(base_webp), 2)))

    write("malformed_header.bin", "not an image payload")

    # Valid PNG signature + IHDR with invalid bit depth (0): passes header
    # dimension probing, then fails libvips decoding. Zeroing this byte also
    # invalidates the IHDR CRC-32, so both bit-depth and CRC make the fixture
    # intentionally malformed.
    <<header::binary-size(24), _bit_depth, rest::binary>> = base_png
    write("malformed_png_bitdepth.png", <<header::binary, 0, rest::binary>>)
  end

  defp exif_orientation_jpeg(orientation) do
    # 40x20: left half red, right half blue.
    left = Image.new!(20, 20, color: :red)
    right = Image.new!(20, 20, color: :blue)
    img = Image.join!([left, right], across: 2)
    raw_jpg = Image.write!(img, :memory, suffix: ".jpg", quality: 100)

    # Minimal little-endian TIFF header with a single IFD0 Orientation tag (0x0112).
    tiff =
      <<"II", 42::little-16, 8::little-32, 1::little-16, 0x0112::little-16, 3::little-16,
        1::little-32, orientation::little-16, 0::little-16, 0::little-32>>

    payload = "Exif\0\0" <> tiff
    segment = <<0xFF, 0xE1, byte_size(payload) + 2::big-16, payload::binary>>
    <<0xFF, 0xD8, rest::binary>> = raw_jpg
    <<0xFF, 0xD8, segment::binary, rest::binary>>
  end

  defp half_alpha_image do
    # 40x20 RGBA: left half opaque red, right half fully transparent blue.
    opaque = Image.new!(20, 20, color: [255, 0, 0, 255])
    transparent = Image.new!(20, 20, color: [0, 0, 255, 0])
    Image.join!([opaque, transparent], across: 2)
  end

  defp write(name, binary) do
    path = Path.join(@dir, name)
    File.write!(path, binary)
    IO.puts("wrote #{name} (#{byte_size(binary)} bytes)")
  end
end

PhoenixImage.FixtureGenerator.run()
