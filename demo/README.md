# Demo

Phoenix app for testing `PhoenixImage.Plug` in-browser.

## Run

```bash
mix deps.get
mix phx.server
```

Then visit [`http://localhost:4000`](http://localhost:4000).

## Try it

Enter `/images/sunburst-logo.png` in the source field, or use
`http://localhost:4000/images/sunburst-logo.png`. Set the width to 120,
leave the height blank and select WebP. Inspect the response in the browser's
Network tab to check the content type and cache headers.

In development `config/dev.exs` sets `:optimizer_origin` to
`http://localhost:4000`. If you change the local port, update the origin
accordingly. To try a remote URL, set `:optimizer_allowed_origins` to a list
of [trusted origins](../guides/remote-images.md) in the demo config.

## Production

Before compiling or building a release, set `:optimizer_origin` in
`config/prod.exs` to the trusted HTTP(S) origin where the optimizer can fetch
the demo's bundled static image. For example:

```elixir
config :demo, :optimizer_origin, "https://demo.example.com"
```

Replace the example with your deployment's scheme, host and port (if
non-default). The router reads this setting at compile time, so rebuild after
changing it. Without it, the optimizer returns HTTP 403 for the bundled
root-relative source (`/images/sunburst-logo.png`).

## Notes

- Uses local dependency: `{:phx_image, path: ".."}`.
- Optimizer endpoint is mounted at `/images/optimize`.
- Default `src` points to a bundled static image to avoid external dependencies.
