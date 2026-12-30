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
| `ArgumentError` while rendering | The component enforces the same parameter rules as the Plug (`width`/`height` in `1..8192`, `quality` in `1..100`, `format` in `webp`/`avif`/`jpg`/`png`, `fit` in `fit`/`crop`, boolean `upscale`, valid `:device_sizes`/`:image_sizes` in `1..8192`, valid `src` syntax without userinfo or scheme-relative `//`). It also requires every absolute URL's host in `:allowed_hosts`, even for your app's own host. A per-image `allowed_hosts` replaces the configured list. |
| HTTP 400 | Use an absolute HTTP(S) URL with a valid host and port and no userinfo, or a root-relative path starting with a single `/`. Scheme-relative references such as `//cdn.example.com/photo.jpg` are rejected. |
| HTTP 403 fetching the image | For root-relative paths, set `:origin`. For absolute URLs, match `:origin` or an entry in `:allowed_origins`. Component settings cannot grant fetch access. |
| HTTP 403 for a disallowed variant | Route allowlists (`:allowed_widths`, `:allowed_heights`, `:allowed_qualities`, `:allowed_formats`, `:allowed_fits`) are enforced independently by the Plug and are not read by the component. Make sure they include the fallback dimensions, candidate widths, quality, format, and fit strategy emitted by your components. |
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

## Route-specific restrictions

`PhoenixImage.Component` and `PhoenixImage.Plug` share the same parameter rules
for dimensions (`1..8192`), quality (`1..100`, default `80`), format (`webp`,
`avif`, `jpg`, `png`, default `webp`), `fit` (`fit`, `crop`, default `fit`),
`upscale` (boolean, default `false`), and
source URL syntax. However, authorization and route-specific restrictions remain
separate:

- **Origins vs hosts:** The component checks only the hostname of absolute URLs
  against `:allowed_hosts` (and allows root-relative paths). The Plug checks the
  full scheme, host, and port against `:origin` and `:allowed_origins`.
- **Variant allowlists:** `:allowed_widths`, `:allowed_heights`,
  `:allowed_qualities`, `:allowed_formats`, and `:allowed_fits` are configured
  per Plug route.
  The component validates that configured `:device_sizes` and `:image_sizes` are
  in `1..8192`, but does not check whether a given route allows them.
- **Unoptimized images:** `unoptimized: true` skips optimizer URL generation and
  `srcset` while still running the shared parameter and `:allowed_hosts` checks.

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

## Require signed optimizer URLs

Enable signing on a route to accept only optimizer URLs issued by your
application. The Plug checks the signature before validating the source and
transformations, admitting optimization work, or fetching an image. The
route's existing source and transformation restrictions still apply.

Configure a zero-arity key provider that returns at least 32 bytes. Generate
a dedicated, random key and load it from your deployment's secret store at
runtime. For example, store a Base64-encoded key in the environment:

```elixir
# config/runtime.exs
config :my_app, :image_signing_key,
  System.fetch_env!("IMAGE_SIGNING_KEY") |> Base.decode64!()
```

```elixir
defmodule MyApp.ImageKeys do
  def signing_key, do: Application.fetch_env!(:my_app, :image_signing_key)
end
```

```elixir
# router.ex
get "/images/optimize", PhoenixImage.Plug,
  allowed_origins: ["https://cdn.example.com"],
  signing: {MyApp.ImageKeys, :signing_key}
```

The route stores only the provider reference. Use the same key on all nodes
that sign or verify these URLs. Replacing the key invalidates previously
issued URLs.

For manual URLs, use the server-side helper:

```elixir
PhoenixImage.Signing.sign_url(
  "/images/optimize",
  %{src: "https://cdn.example.com/photo.jpg?album=summer&v=2", w: 400},
  key_provider: {MyApp.ImageKeys, :signing_key},
  expires_at: System.system_time(:second) + 300
)
```

For HEEx, configure the component to sign both the fallback `src` and every
`srcset` entry:

```elixir
# config/config.exs
config :phx_image, :image_component,
  optimize_path: "/images/optimize",
  allowed_hosts: ["cdn.example.com"],
  signing: {MyApp.ImageKeys, :signing_key},
  signature_ttl: 300
```

Use a canonical, URL-encoded, root-relative route path, including any router
prefix. It must match the request path seen by the Plug. Use only RFC 3986
path characters and well-formed percent escapes (for example, `%C3%A9` for
`é`), with no query, fragment, or `.` or `..` segments, even percent-encoded.
The helper and component emit the supplied path unchanged.

A signature binds that path and the exact decoded values of
`src`, `w`, `h`, `q`, `f`, `fit`, `upscale` and the optional expiry. Leave the nested
source query intact when signing. Query ordering and equivalent outer escaping
do not affect the signature; adding or removing a field or changing a decoded
value does. Duplicate, unknown and malformed query fields are rejected. The
encoded query, including the signature, is limited to 1,000,000 bytes.
When the request reaches `PhoenixImage.Plug`, missing, altered or expired
signatures return HTTP 403. Endpoint middleware or parsers can reject a
request before the Plug runs. Omit `expires_at` (manual) or `signature_ttl`
(component) to issue URLs without expiry. URLs with expiry stop working at the
specified second; keep node clocks in sync.

These URLs are bearer URLs: anyone who has one can replay it until it expires
or the signing key changes. Sign only sources and transformations that the
application has authorized. The key is never included in the URL, but the
source and signature are visible in HTML and requests. Treat signed URLs as
credentials when configuring access logs and other request logging.

## Choose a cache lifetime

Responses sent by `PhoenixImage.Plug` on signed routes use
`Cache-Control: private, no-store`, overriding `:cache_control`. This applies
when the image Plug handles the request; earlier endpoint or parser errors
may use a different header. Configure response middleware to preserve
`private, no-store` on signed routes and verify the header sent to the client.
Configure CDNs and other shared caches to bypass caching for these routes so
every request reaches the Plug for authorization. Purge any previously cached
entries when enabling signing on an existing route.

For unsigned routes, the default public, immutable one-year cache policy
suits versioned assets. For a stable URL whose contents change, set a shorter
lifetime on the route:

```elixir
get "/images/optimize", PhoenixImage.Plug,
  allowed_origins: ["https://cdn.example.com"],
  cache_control: "public, max-age=300"
```

Use a suitable private cache policy for restricted content. Source URLs are
visible in the generated HTML and optimizer requests.

## Runtime configuration in Phoenix releases

Phoenix defaults `:plug_init_mode` to `:compile` in production releases, so
options passed directly to `get "/images/optimize", PhoenixImage.Plug, ...` in
your router are evaluated at compile time—before `config/runtime.exs` runs.

`:signing` already accepts a runtime `{module, function}` key provider.
Other route options—such as `:origin`, `:allowed_origins`, variant allowlists,
`:cache_control`, and `:cache` (for example, `PhoenixImage.Cache.File`'s
`:dir`)—are fixed when `PhoenixImage.Plug`'s `init/1` runs. If you load any of
them from environment variables in `config/runtime.exs`, mount a thin wrapper
plug that initializes `PhoenixImage.Plug` once at runtime and caches the
normalized options in `:persistent_term`:

```elixir
# config/runtime.exs
import Config

config :my_app, :image_plug,
  origin: System.fetch_env!("IMAGE_ORIGIN"),
  allowed_origins: String.split(System.get_env("IMAGE_ALLOWED_ORIGINS", ""), ",", trim: true),
  cache: {PhoenixImage.Cache.File, dir: System.fetch_env!("IMAGE_CACHE_DIR")}
```

```elixir
# lib/my_app_web/image_plug.ex
defmodule MyAppWeb.ImagePlug do
  @behaviour Plug

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    plug_opts =
      case :persistent_term.get({__MODULE__, :opts}, nil) do
        nil ->
          opts =
            :my_app
            |> Application.fetch_env!(:image_plug)
            |> PhoenixImage.Plug.init()

          :persistent_term.put({__MODULE__, :opts}, opts)
          opts

        opts ->
          opts
      end

    PhoenixImage.Plug.call(conn, plug_opts)
  end
end
```

```elixir
# lib/my_app_web/router.ex — outside any scope aliased to MyAppWeb
get "/images/optimize", MyAppWeb.ImagePlug, []
```

Caching the result of `init/1` in `:persistent_term` avoids
re-running origin, allowlist, and cache validation and normalization on every
request. If you use `Application.get_env/3` for optional settings, supply
defaults before calling `PhoenixImage.Plug`'s `init/1`.
