# PhoenixImage

An on-demand image optimization library for Phoenix applications. `phoenix_image` provides a Plug that handles fetching remote images, resizing them, and serving them with optimal compression and caching headers.

## Features

- **On-Demand Optimization:** Fetch, resize, and convert images on the fly via HTTP.
- **Smart Resizing:** Automatically maintains aspect ratio or uses smart-cropping to fill specific dimensions.
- **Multiple Formats:** Supports outputting as `webp`, `avif`, `jpg`, and `png`.
- **High Performance:** Powered by `libvips` via the `image` library for extremely fast processing.
- **Built-in Caching Headers:** Automatically sets `Cache-Control` headers for long-term browser caching.

## Installation

The package can be installed by adding `phoenix_image` to your list of dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:phoenix_image, "~> 0.1.0"}
  ]
end
```

## Usage

### As a Plug

You can mount the `PhoenixImage.Plug` in your Phoenix router or as part of a standalone Plug pipeline:

```elixir
# In your router.ex
scope "/images" do
  pipe_through :browser
  get "/optimize", PhoenixImage.Plug, []
end
```

### Query Parameters

The Plug accepts the following parameters:

- `src`: The absolute URL of the source image (Required).
- `w`: Target width in pixels (Optional).
- `h`: Target height in pixels (Optional).
- `q`: Output quality, from 1 to 100 (Default: 80).
- `f`: Output format (`webp`, `avif`, `jpg`, `png`). Defaults to `webp`.

### Example

Requesting a 400px wide WebP version of an external image:

```text
GET /images/optimize?src=https://example.com/large-photo.jpg&w=400&f=webp
```

The response will include:
- The processed image binary.
- `Content-Type: image/webp`.
- `Cache-Control: public, max-age=31536000, immutable`.

## Requirements

- **libvips:** This library requires `libvips` to be installed on your system.
  - macOS: `brew install vips`
  - Linux: `apt install libvips-dev` (or equivalent for your distribution)

Documentation can be generated with [ExDoc](https://github.com/elixir-lang/ex_doc)
and published on [HexDocs](https://hexdocs.pm). Once published, the docs can
be found at <https://hexdocs.pm/phoenix_image>.
