# Caching

`PhoenixImage.CacheKey` defines the cache identity and key format used to
uniquely identify optimized image variants. It keeps storage names opaque so
raw source URLs and secret query parameters are never exposed.

> Note: `PhoenixImage.Plug` and `PhoenixImage.Optimizer` do not yet store
> entries in an internal cache automatically. Use `PhoenixImage.CacheKey` to
> establish stable identities before wiring cache adapters or CDN keys.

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
   `:quality`, `:format`, `:upscale`, and effective `:max_upscale_factor`.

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
- `:upscale` — boolean (default `false`).
- `:max_upscale_factor` — number greater than `1.0` (default `2.0`).

Equivalent option lists produce identical keys:

- Omitted options match explicit defaults (`[]` matches
  `[quality: 80, format: :webp, upscale: false]`).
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
   `:allowed_qualities`, `:allowed_formats`).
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
