# Demo

Phoenix app for testing `PhoenixImage.Plug` in-browser.

## Run

```bash
mix deps.get
mix phx.server
```

Then visit [`http://localhost:4000`](http://localhost:4000).

## Try it

Enter `http://localhost:4000/images/sunburst-logo.png` in the URL field.
The browser's URL validation requires an absolute URL in the form even
though the endpoint accepts relative paths. Set the width to 120, leave the
height blank and select WebP. Inspect the response in the browser's Network
tab to check the content type and cache headers.

In development `config/dev.exs` sets `:optimizer_allowed_hosts` to `:any`
so you can try remote URLs. Keep this demo local. For a deployed app,
[configure specific hosts](../guides/remote-images.md).

## Notes

- Uses local dependency: `{:phx_image, path: ".."}`.
- Optimizer endpoint is mounted at `/images/optimize`.
- Default `src` points to same-host static image to avoid external dependencies.
