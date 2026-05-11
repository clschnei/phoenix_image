# Demo

Phoenix app for testing `PhoenixImage.Plug` in-browser.

## Run

```bash
mix deps.get
mix phx.server
```

Then visit [`http://localhost:4000`](http://localhost:4000).

## Notes

- Uses local dependency: `{:phoenix_image, path: ".."}`.
- Optimizer endpoint is mounted at `/images/optimize`.
- Default `src` points to same-host static image to avoid external dependencies.
