# PhoenixImage

[![Hex version](https://img.shields.io/hexpm/v/phx_image.svg)](https://hex.pm/packages/phx_image)
[![HexDocs](https://img.shields.io/badge/docs-HexDocs-blue.svg)](https://hexdocs.pm/phx_image/)
[![CI](https://github.com/clschnei/phoenix_image/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/clschnei/phoenix_image/actions/workflows/ci.yml)
[![License](https://img.shields.io/badge/license-Apache_2.0-blue.svg)](LICENSE)

Serve responsive images from Phoenix without generating thumbnails ahead of time.

```heex
<.image
  src="/images/landscape.jpg"
  alt="Snow on the mountain ridge"
  width={1200}
  height={800}
  sizes="(max-width: 1200px) 100vw, 1200px"
/>
```

The component generates an `<img>` with a `srcset`. The browser chooses a
candidate, then `PhoenixImage.Plug` fetches the source over HTTP, resizes it
with [Image](https://hexdocs.pm/image/) and libvips, and returns WebP by default.
You can also request AVIF, JPEG or PNG, or use the Plug without LiveView.

## Installation

Add this dependency to `deps/0` in `mix.exs`, then run `mix deps.get`:

```elixir
{:phx_image, "~> 0.6.0"}
```

The package requires Elixir 1.17 or later, Erlang/OTP 27 or later, and Plug
`>= 1.20.5 and < 2.0.0`. Use an [Elixir and OTP pairing supported by Elixir](https://hexdocs.pm/elixir/compatibility-and-deprecations.html#between-elixir-and-erlang-otp).
For the HEEx component, also add `{:phoenix_live_view, "~> 1.0"}` if your app
doesn't already include it.

[Vix](https://hexdocs.pm/vix/) provides prebuilt binaries on supported platforms.
If you supply your own libvips build, enable JPEG, PNG, and WebP loading and
saving, plus libheif with an AV1 encoder if you serve AVIF output. WebP is the
default output, so its encoder is required for requests that omit `f`.

## Quick start

### 1. Mount the Plug

Add this route in `lib/my_app_web/router.ex`, **outside** any scope aliased
to `MyAppWeb`. The path matches the component's default.

```elixir
get "/images/optimize", PhoenixImage.Plug, origin: "http://localhost:4000"
```

Place a JPEG at `priv/static/images/landscape.jpg`. Start your app with
`mix phx.server` and open `/images/landscape.jpg` to check that it's served.
Then request a WebP up to 400 pixels wide:

```sh
curl -f 'http://localhost:4000/images/optimize?src=/images/landscape.jpg&w=400' -o landscape.webp
```

Set `:origin` to an HTTP(S) origin your application can reach. In production
this can be an internal address selected by your application. Root-relative
sources always use that configured origin, regardless of the incoming request
or proxy headers. If you only need the HTTP endpoint, you're ready to use it.

### 2. Import the component

In `lib/my_app_web.ex`, add the import inside the existing `html_helpers/0`
quote, alongside your other component imports:

```elixir
defp html_helpers do
  quote do
    # Keep your existing imports and helpers here.
    import PhoenixImage.Component, only: [image: 1]
  end
end
```

For a single template module, put the same import directly in that module.

### 3. Render an image

```heex
<.image src="/images/landscape.jpg" alt="Mountain ridge" width={600} height={400} />
```

Use dimensions matching the source aspect ratio. The optimizer fits the image
inside the box without cropping or enlarging it by default. For a layout sized
entirely by CSS, use `fill={true}` instead of both dimensions.

## Before deploying

- **Resource protection:** Use [`:protected` in production](guides/resource-protection.md#recommended-production-configuration)
  for per-node input and memory budgets, bounded queues and fetch deadlines.
  Static mode remains the default. Check that your sources are single-image
  JPEG, PNG or WebP before switching; AVIF is output only in protected mode.
  Check that responsive candidates and fallback dimensions fit your output limit.
- **Remote images:** [Allow the CDN's exact origin in the Plug and its host in the component](guides/remote-images.md).
  The Plug denies sources by default and all modes reject upstream redirects.
  If upgrading from Plug `:allowed_hosts`,
  see the [migration guide](guides/remote-images.md#migrate-plug-configuration).
  When configuring Plug options in `config/runtime.exs`, see
  [runtime configuration in Phoenix releases](guides/remote-images.md#runtime-configuration-in-phoenix-releases).
- **Caching:** Successful responses default to `public, max-age=31536000, immutable`.
  Use versioned URLs for changing assets. Browsers and CDNs cache the result;
  you can also opt into server-side caching via `PhoenixImage.Cache` (including
  the built-in `PhoenixImage.Cache.File` adapter). See the
  [caching guide](guides/caching.md).

## Documentation

- [Responsive images](guides/responsive-images.md) — match `sizes` to your layout and prioritize a hero image.
- [Remote images](guides/remote-images.md) — configure a CDN and encode nested URLs.
- [Resource protection](guides/resource-protection.md) and [telemetry](guides/telemetry.md) — tune and monitor processing.
- [Published API reference](https://hexdocs.pm/phx_image/api-reference.html) — component attributes, HTTP parameters and direct Elixir calls.
- [Changelog](CHANGELOG.md) — check which features are in your release.

Try the [demo app](https://github.com/clschnei/phoenix_image/tree/main/demo)
with its bundled image, or see [Contributing](https://github.com/clschnei/phoenix_image/blob/main/CONTRIBUTING.md)
for local checks and releases.

## License

Apache-2.0. See [LICENSE](LICENSE).
