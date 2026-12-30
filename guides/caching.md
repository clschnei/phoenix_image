# Caching

`PhoenixImage.CacheKey` defines the cache identity and key format used to
uniquely identify optimized image variants, and `PhoenixImage.Cache` defines
the optional adapter behaviour integrated into `PhoenixImage.Plug` and
`PhoenixImage.Optimizer`. Caching is disabled by default and requires no
external storage dependencies.

## Enabling the cache

Pass `:cache` to `PhoenixImage.Plug` or `PhoenixImage.Optimizer.process/2`:

```elixir
# Disabled (default)
get "/images/optimize", PhoenixImage.Plug, origin: "https://www.example.com"

# Enabled with a custom adapter module
get "/images/optimize", PhoenixImage.Plug,
  origin: "https://www.example.com",
  cache: {MyApp.ImageCache, namespace: "web", version: "1", ttl: :timer.hours(24)}
```

Direct calls accept the same option:

```elixir
PhoenixImage.Optimizer.process(
  "https://cdn.example.com/photo.jpg",
  width: 800,
  format: :webp,
  cache: {MyApp.ImageCache, ttl: :timer.hours(1)}
)
```

Options accepted in `{module, opts}`:

- `:namespace` — passed to `PhoenixImage.CacheKey.build/3` to isolate entries
  across applications, tenants, or environments.
- `:version` — passed to `PhoenixImage.CacheKey.build/3` to invalidate entries
  when transform or encoder behaviour changes.
- `:ttl` — positive integer (milliseconds) or `:infinity`, forwarded to the
  adapter in `opts` alongside any other adapter options (used by `put/3`).
- Any other keyword options are forwarded unchanged to both `get/2` and `put/3`
  (only `:namespace` and `:version` are stripped before invoking the adapter).

Passing `cache: MyApp.ImageCache` is equivalent to `{MyApp.ImageCache, []}`.
Passing `cache: nil` or `cache: false` disables caching.

## Adapter behaviour

Implement `PhoenixImage.Cache` using whatever backing store your application
already runs (ETS, Redis, object storage, etc.):

```elixir
defmodule MyApp.ImageCache do
  @behaviour PhoenixImage.Cache

  @impl true
  def get(key, opts) do
    case MyStore.fetch(key, opts) do
      {:ok, entry} -> {:ok, entry}
      :not_found -> :miss
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def put(key, entry, opts) do
    ttl = Keyword.get(opts, :ttl, :infinity)
    MyStore.store(key, entry, ttl: ttl)
  end
end
```

### Contracts

- **Lookup (`get/2`)** returns `{:ok, entry}` on a hit, `:miss` when absent or
  expired, or `{:error, reason}` when the store cannot be read.
- **Store (`put/3`)** is called **only** for successful optimization results
  with `%{binary: binary(), mime_type: String.t(), metadata: %{upscale_skipped: boolean()}}`.
  Errors (404, invalid image, limits, timeouts, queue rejections) are never cached.
- **Metadata preservation:** Hits return the stored `:binary`, `:mime_type`,
  and `:metadata`, so `PhoenixImage.Plug` preserves `Content-Type` and
  `x-phoenix-image-upscale: skipped` identically to an uncached response.
- **Safe failure handling:** `{:error, reason}`, malformed entries, and raised
  exceptions, throws, or exits degrade safely. A failed lookup behaves as
  `:miss` (fetching and optimizing from the origin). A failed store is ignored
  so the valid response is still returned.
- **Key-build fallback:** When `PhoenixImage.CacheKey.build/3` returns
  `{:error, _reason}` (for example, a direct
  `PhoenixImage.Optimizer.process/2` call with an out-of-range `:quality`,
  unknown `:format`, or a source URL containing userinfo), caching is bypassed
  and the pipeline runs directly without calling the adapter.
- **Policy changes:** `PhoenixImage.Plug` applies its current authorization,
  variant allowlists, signing verification, and `:cache_control` header on
  every request—including cache hits. Tightening an allowlist, removing an
  origin, enabling signing, or bumping `:version` / `:namespace` takes effect
  immediately without serving stale policy-violating responses.

## Cache key format

Every key returned by `PhoenixImage.CacheKey.build/3` has the form:

```text
phoenix_image:v1:<64 lowercase hex characters>
```

The digest is the SHA-256 hash of a length-prefixed UTF-8 preimage containing
five logical parts:

1. **Key schema version** (`PhoenixImage.CacheKey.schema_version/0`, currently
   `"v1"`). Prevents collisions if the key derivation format itself changes.
2. **Application namespace** (`:namespace`, default `"default"`). Isolates
   entries between applications, tenants, routes, or environments sharing a
   cache backend.
3. **Transformation and encoder version** (`:version`, default
   `PhoenixImage.CacheKey.transform_version/0`). Identifies the processing
   pipeline and encoder settings.
4. **Canonical source URL**. The normalized absolute HTTP(S) source URL.
5. **Effective transformation options**. Normalized `:width`, `:height`,
   `:quality`, `:format`, `:upscale`, effective `:max_upscale_factor`, and
   non-default `:fit` (`"crop"` is appended only when `fit: :crop` and both
   `:width` and `:height` are provided, preserving existing `v1` key hashes for
   the default `:fit` and no-op crop requests).

Each field name and value is framed as `<byte_size>:<value>;`. Length-prefixing
prevents delimiter ambiguity: values containing colons, semicolons, newlines,
or query characters cannot shift across adjacent fields.

## Canonical source identity

Resolve root-relative paths (such as `/images/logo.png`) against the trusted
origin before calling `PhoenixImage.CacheKey.build/3`. The module requires an
absolute HTTP(S) URL without userinfo.

| Component | Normalization |
| --- | --- |
| Scheme | Lowercased (`http` or `https`). Other schemes are rejected. |
| Host | ASCII-lowercased for hostnames (single trailing dot stripped); canonicalized with `:inet.ntoa/1` for IPv6 literals. |
| Port | Default ports (`80` for `http`, `443` for `https`) are omitted; leading zeros are stripped from non-default ports. |
| Path | Empty path becomes `"/"`. Path casing and percent-encoding are preserved. |
| Query | Empty query is omitted. Pairs are split on `&`, sorted lexicographically by raw `{key, value}`, and joined with `&`. Duplicate keys, percent-encoding, nested queries, and source version parameters are preserved. |
| Fragment | Removed (`#...` is never sent to the origin server). |
| Userinfo | Rejected (`user:pass@...` returns `{:error, :invalid_source}`). |

Different origins (scheme, host, or non-default port) and different path
casings produce distinct cache keys. Reordered query parameters such as
`?v=2&album=summer` and `?album=summer&v=2` share the same key, while distinct
version values such as `?v=1` and `?v=2` produce different keys.

```elixir
{:ok, key} =
  PhoenixImage.CacheKey.build(
    "https://cdn.example.com/photo.jpg?album=summer&v=2",
    width: 800,
    format: :webp
  )
```

## Effective transformation options

Keys reflect the effective options that affect output bytes, matching
`PhoenixImage.Optimizer.process/2`:

- `:width` and `:height` — positive integer or `nil` (default `nil`).
- `:quality` — integer in `1..100` (default `80`).
- `:format` — `:webp`, `:avif`, `:jpg`, or `:png` (default `:webp`).
- `:fit` — `:fit` or `:crop` (default `:fit`). Omitted from the preimage when
  `:fit` or when either `:width` or `:height` is `nil` so existing `v1` hashes
  remain stable and no-op crop requests share the same key; otherwise appends
  `{"fit", "crop"}`.
- `:upscale` — boolean (default `false`).
- `:max_upscale_factor` — number greater than `1.0` (default `2.0`).

Equivalent option lists produce identical keys:

- Omitted options match explicit defaults (`[]` matches
  `[quality: 80, format: :webp, fit: :fit, upscale: false]`).
- Option order does not matter.
- When `upscale: false`, `:max_upscale_factor` is still validated, but has no
  effect and is omitted from the effective key input.
- When `upscale: true`, integer and float representations of the same factor
  (such as `2` and `2.0`) normalize to the same value.

Unknown option keys or invalid values return `{:error, :invalid_options}` so
typos cannot silently collapse distinct variants into the same cache entry.

## Namespace isolation

Pass `:namespace` whenever multiple applications, tenants, or environments
share a cache store:

```elixir
PhoenixImage.CacheKey.build(source, [width: 400], namespace: "tenant-acme")
```

The namespace is hashed inside the preimage rather than embedded in plaintext.
Two namespaces with the same source and options always produce distinct keys,
and sensitive namespace identifiers are not exposed in storage names.

## Invalidation

Cache entries can be invalidated in four ways:

1. **Source versioning (recommended for immutable assets).** Include a
   content hash or version query parameter in the source URL (for example,
   `?v=2` or `?sha=9f3a...`). Updating the version produces a new cache key
   immediately while allowing long HTTP lifetimes.
2. **Transformation / encoder version bump.** Pass a new `:version` value when
   changing resize behavior, encoder defaults, or libvips versions. Existing
   entries remain isolated under the previous version until evicted or expired.
3. **Namespace rotation.** Change `:namespace` to cut over an entire
   application or environment cleanly without scanning a shared store.
4. **Targeted purge.** Recompute the exact key with `build/3` and delete it
   from the backing store.

## Expiry

Because cache keys are deterministic digests without embedded timestamps:

- **Versioned, immutable assets** can use long internal TTLs alongside the
  default `Cache-Control: public, max-age=31536000, immutable` response header.
- **Unversioned, mutable URLs** require shorter internal TTLs matching the
  route's `:cache_control` policy.
- **Signed URLs** carry an `exp` timestamp in the request query, not in the
  cache key. Do not rely on cache expiry to enforce URL expiration or access
  control.

## Authorization before lookup

Always authorize a request **before** looking up or serving a cached variant:

1. Verify any request signature (`PhoenixImage.Signing`) and expiration.
2. Resolve and check the source against `:origin` and `:allowed_origins`.
3. Check route variant allowlists (`:allowed_widths`, `:allowed_heights`,
   `:allowed_qualities`, `:allowed_formats`, `:allowed_fits`).
4. Only after authorization passes, compute the cache key and check the store.

Serving a cache hit before these checks would allow unauthorized callers to
probe or retrieve restricted images. Signed routes must continue to send
`Cache-Control: private, no-store` to clients and shared caches (see
[remote images](remote-images.md)).

## Secrets in storage names

Never use raw source URLs, `canonical_source/1`, or signed optimizer URLs as
filenames, Redis keys, object-store keys, or log fields. Upstream URLs may
contain bearer tokens, pre-signed query credentials, or private identifiers.
Use the opaque digest returned by `PhoenixImage.CacheKey.build/3` instead.

Note that `canonical_source/1` is provided for inspection and canonicalization
tests only; handle its return value with the same care as the original URL.

## Request coalescing

`PhoenixImage.Optimizer` (and therefore `PhoenixImage.Plug`) coalesces
concurrent identical optimizations per BEAM node using
`PhoenixImage.CacheKey.build/3` and `PhoenixImage.Coalescer`.

- Coalescing runs **after** Plug authorization (signature verification, origin
  checks, and variant allowlists). Unauthorized requests never join an
  in-flight job.
- Requests with equivalent canonical source URLs and normalized transform
  options share a single upstream fetch and processing job. Distinct variants
  (dimensions, quality, format, upscale settings, or source version parameters)
  have distinct keys and run independently.
- Coalescing applies in memory even when response caching is disabled (for
  example, signed routes returning `Cache-Control: private, no-store`).
  Results are shared only with callers waiting on the active flight and are
  discarded once the flight finishes.
- See [resource protection](resource-protection.md#request-coalescing) for
  wait limits, cancellation, timeout, and failure recovery semantics.

## Filesystem cache adapter

`PhoenixImage.Cache.File` is a built-in reference adapter implementing
`PhoenixImage.Cache` for **single-node** deployments on a local POSIX
filesystem. It requires no external services or extra dependencies and
persists entries across application restarts.

> **Single-node scope:** Do not share the cache directory across multiple
> nodes or over network filesystems (such as NFS). Cross-node locking,
> coherent capacity enforcement, and clock synchronization are outside the
> scope of this adapter. Use a shared cache store or object storage for
> multi-node deployments.

### Configuration

```elixir
get "/images/optimize", PhoenixImage.Plug,
  origin: "https://www.example.com",
  cache: {
    PhoenixImage.Cache.File,
    dir: "/var/cache/phoenix_image",
    namespace: "web",
    version: "1",
    ttl: :timer.hours(24),
    max_entries: 10_000,
    max_bytes: 512 * 1024 * 1024
  }
```

In a Phoenix `mix release` where `:dir` (or other Plug options) is set in
`config/runtime.exs`, mount `PhoenixImage.Plug` through a thin wrapper plug
so options are read at runtime rather than compile time. See
[runtime configuration in Phoenix releases](remote-images.md#runtime-configuration-in-phoenix-releases).

Entries are written atomically (unique temp file under `<dir>/.tmp/` +
sync + `File.rename/2`) to sharded digest-only paths:

```text
/var/cache/phoenix_image/<2-char hex>/<64-char sha256 hex>.pimg
```

Each file contains a single self-contained binary envelope with an explicit
expiry timestamp (Unix milliseconds), metadata flags, MIME type, exact body
length, and CRC32 checksum. Corrupt, truncated, partial, or expired files
return `:miss` on `get/2` and are removed best-effort. Unavailable or
unwritable storage returns `{:error, reason}` so requests fall back cleanly
to the origin.

### Directory permissions

Create the cache root directory owned by the application user with
restrictive permissions so other local users cannot read or tamper with
cached images:

```sh
sudo install -d -o myapp -g myapp -m 0700 /var/cache/phoenix_image
```

Run the application with `umask 0077` if you want newly created shard
subdirectories (`0700`) and cache files (`0600`) to remain private to the
service user. Avoid pointing `:dir` at a world-writable directory such as
`/tmp`.

### Cleanup and capacity bounds

When `:max_entries` or `:max_bytes` is configured, `put/3` runs a full
synchronous `PhoenixImage.Cache.File.cleanup/1` pass after storing an entry.
Because each pass scans every live entry across all shards (`lstat`, open,
27-byte header read, close), inline enforcement costs O(N) syscalls on every
cache-miss write; at large scales (such as `max_entries: 10_000`), consider
omitting bounds from the write path and scheduling `cleanup/1` periodically
instead. Concurrent writers running bounds checks at the same time may
temporarily overshoot or over-evict relative to the configured limit.

Eviction orders live entries by POSIX `mtime` (1-second integer resolution).
Entries written within the same second tie on `mtime` and are evicted in
SHA-256 entry path order rather than strictly oldest-first.

An encoded entry larger than `:max_bytes` is skipped
(`{:error, :entry_too_large}`) without evicting existing entries.

Note that `cleanup/1` validates only the 27-byte binary header and total file
size for performance; full CRC32 checksum and MIME UTF-8 validation run on
`get/2`, so a bit-flipped body with a valid header and matching length is
treated as live by `cleanup/1` and evicted when read by `get/2`.

You can also invoke `cleanup/1` directly to reclaim expired entries,
corrupt files, and orphaned temporary files (older than `:tmp_max_age`,
default 5 minutes):

```elixir
{:ok, stats} =
  PhoenixImage.Cache.File.cleanup(
    dir: "/var/cache/phoenix_image",
    max_entries: 10_000,
    max_bytes: 512 * 1024 * 1024
  )
# => %{
#   removed_expired: 12,
#   removed_corrupt: 0,
#   removed_evicted: 3,
#   removed_tmp: 1,
#   remaining_entries: 10_000,
#   remaining_bytes: 418_204_112
# }
```

To run cleanup periodically from a supervised `GenServer`:

```elixir
defmodule MyApp.ImageCacheCleanup do
  use GenServer

  @interval :timer.hours(1)

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    Process.send_after(self(), :cleanup, @interval)
    {:ok, opts}
  end

  @impl true
  def handle_info(:cleanup, opts) do
    _ = PhoenixImage.Cache.File.cleanup(opts)
    Process.send_after(self(), :cleanup, @interval)
    {:noreply, opts}
  end
end
```

Add `{MyApp.ImageCacheCleanup, dir: "/var/cache/phoenix_image", max_entries: 10_000, max_bytes: 512 * 1024 * 1024}` to your application supervision tree.
Because `cleanup/1` tolerates concurrent reads and writes on the same node,
it does not need to pause incoming image requests.
