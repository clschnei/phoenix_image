# Remote images

## Choose a base origin

The Plug resolves `/images/logo.png` against the configured `:origin`.
It uses HTTP(S) to fetch the image and doesn't forward the browser's session.
The incoming scheme, host, port and proxy headers do not affect resolution
or authorization. Use an address the application can reach from its own
network, including behind a reverse proxy. For local development this can be
`http://localhost:4000`; in production it can be an application-selected
internal static asset service.

The Plug also allows absolute source URLs at `:origin`. If you only serve
absolute URLs from other origins, omit `:origin` and set `:allowed_origins`.
Without either option, the Plug denies all sources.

## Allow a CDN

Set the exact origin for server-side fetches in the Plug. If you use the
component, add the CDN's host to its rendering check separately.

```elixir
# config/config.exs
config :phx_image, :image_component, allowed_hosts: ["cdn.example.com"]
```

```elixir
# router.ex — replace the quick-start route
get "/images/optimize", PhoenixImage.Plug,
  origin: "http://localhost:4000",
  allowed_origins: ["https://cdn.example.com"]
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
| HTTP 400 | Use an absolute HTTP(S) URL with a valid host and port and no userinfo, or a root-relative path starting with a single `/`. Scheme-relative references such as `//cdn.example.com/photo.jpg` are rejected. |
| HTTP 403 fetching the image | For root-relative paths, set `:origin`. For absolute URLs, match `:origin` or an entry in `:allowed_origins`. Component settings cannot grant fetch access. |
| HTTP 404 | Check the source URL directly from the server. |
| HTTP 502 from a redirecting source | Use the final image URL and configure its origin for the Plug. |

An HTTP(S) URL needs an ASCII hostname, an IPv4 address or a bracketed IPv6
address. Use the Punycode form for internationalized hostnames.
Omit the port to use the scheme's default (`80` for HTTP, `443` for HTTPS).
An explicit port must contain only decimal digits and be in `1..65535`. The
Plug rejects malformed authorities and userinfo (such as `user:password@`)
before starting optimization or making an upstream request.

Each configured origin is a scheme, host and optional port, with an optional
trailing slash. Paths, queries, fragments and userinfo aren't allowed in origin
settings. Scheme and host case do not matter, equivalent IPv6 address spellings
match, and an explicit default port matches an omitted port. Other schemes,
hosts and ports are distinct. For example, `https://cdn.example.com` does not
allow `http://cdn.example.com`, `https://cdn.example.com:8443` or a subdomain.

Private and loopback destinations follow the same exact-origin policy.
Only configure services you intend the Plug to reach
with user-selected paths. You are responsible for trusting the DNS resolution
of configured names; the Plug matches origin names and does not verify or pin
the resolved addresses.

Static, protected and adaptive modes all reject upstream redirects (HTTP 301,
302, 303, 307 and 308), even to the same origin or URL. The Plug returns HTTP
502, and direct optimizer calls return `{:error, :fetch_failed}`. Use a source
URL that serves the image directly.

When calling `PhoenixImage.Optimizer.process/2` directly, supply a trusted
absolute source URL. The Plug's origin policy and the component's rendering
check do not apply to direct calls.

## Migrate Plug configuration

The Plug raises during initialization if `:allowed_hosts` is present, even
when the list is empty. Set `:origin` to replace the old request-host behavior
for local assets. Replace each legacy host entry with the intended HTTP(S)
scheme, hostname and port in `:allowed_origins` (for example, transform
`"cdn.example.com"` to `"https://cdn.example.com"`). List multiple origins
explicitly if you intend to allow multiple schemes or ports.

There is no replacement for `allowed_hosts: :any`. Enumerate trusted origins,
or handle application-validated sources through trusted direct calls. Keep
using `:allowed_hosts` for `PhoenixImage.Component` absolute URL rendering.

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
  allowed_origins: ["https://cdn.example.com"],
  cache_control: "public, max-age=300"
```

Use a suitable private cache policy for restricted content. Source URLs are
visible in the generated HTML and optimizer requests.
