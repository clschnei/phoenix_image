# Remote images

For `/images/logo.png`, the Plug uses the request scheme, host and port to
build an HTTP URL. It doesn't read from disk or forward the browser's session.
Make sure your server can reach that URL, including behind a reverse proxy.

## Allow a CDN

Replace `cdn.example.com` with your image host in **both** places.

```elixir
# config/config.exs
config :phx_image, :image_component, allowed_hosts: ["cdn.example.com"]
```

```elixir
# router.ex — replace the quick-start route
get "/images/optimize", PhoenixImage.Plug, allowed_hosts: ["cdn.example.com"]
```

```heex
<.image
  src="https://cdn.example.com/products/boot-v2.jpg"
  alt="Brown hiking boot"
  width={600}
  height={400}
/>
```

The checks happen at different times:

| Symptom | What to check |
| --- | --- |
| `ArgumentError` while rendering | The component requires every absolute URL's host in its list, even for your app's own host. A per-image `allowed_hosts` replaces the configured list. |
| HTTP 400 | Check the source URL syntax, including its host, port and absence of userinfo. |
| HTTP 403 fetching the image | The Plug permits its request host plus hosts in its own list. Component settings cannot grant the endpoint access. |
| HTTP 404 | Check the source URL directly from the server. |

An HTTP(S) URL needs an ASCII hostname, an IPv4 address or a bracketed IPv6
address. Use the Punycode form for internationalized hostnames.
Omit the port to use the scheme's default (`80` for HTTP, `443` for HTTPS).
An explicit port must contain only decimal digits and be in `1..65535`. The
Plug rejects malformed authorities and userinfo (such as `user:password@`)
before starting optimization or making an upstream request.

Use exact hostnames without schemes, paths or ports. The Plug compares hosts,
not ports. Only accept trusted request hosts at your proxy or endpoint. Avoid
`allowed_hosts: :any` on public routes: it lets clients select arbitrary HTTP
destinations. Static mode can follow redirects, so trust the redirect behavior
of allowed hosts too. [Protected modes](resource-protection.md) reject redirects.

When calling `PhoenixImage.Optimizer.process/2` directly, validate the full
source URL yourself. Neither allowlist applies to that call.

## Preserve query parameters

Pass the original URL to `<.image>`; it handles encoding. When constructing
an optimizer URL yourself, encode the outer query once:

```elixir
source = "https://cdn.example.com/photo.jpg?album=summer&v=2"
url = "/images/optimize?" <> URI.encode_query(%{src: source, w: 400})
```

This keeps `v` inside the source URL. Changing that version also gives the
optimized image a new cache key. Configure your CDN to include the query
string in its cache key so widths and formats remain distinct.

## Choose a cache lifetime

The default public, immutable one-year cache policy suits versioned assets.
For a stable URL whose contents change, set a shorter lifetime on the route:

```elixir
get "/images/optimize", PhoenixImage.Plug,
  allowed_hosts: ["cdn.example.com"],
  cache_control: "public, max-age=300"
```

Use a suitable private cache policy for restricted content. Source URLs are
visible in the generated HTML and optimizer requests.
