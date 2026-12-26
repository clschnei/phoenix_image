# Changelog

## Unreleased

## [0.6.0](https://github.com/clschnei/phoenix_image/releases/tag/v0.6.0) — 2026-12-26

### Upgrading from 0.5

- **Component `srcset` requires `intrinsic_width`.** `PhoenixImage.Component`
  no longer emits `srcset` or `sizes` when `intrinsic_width` is omitted; it
  renders the optimized fallback `src` directly so advertised descriptors match
  actual output widths. Pass `intrinsic_width` (and optionally
  `intrinsic_height`) to emit responsive candidates.
- **Check `:allowed_widths` for fixed-size images.** Fixed-size images with
  sufficient `intrinsic_width` now include a `2×` candidate in `srcset`. If you
  restrict `:allowed_widths`, include the `2×` widths you want allowed.

### Added

- **Explicit `:fit` and `:crop` strategies** (`fit="fit"` default, `fit="crop"`
  for center-cropped resizing) across `PhoenixImage.CacheKey`,
  `PhoenixImage.Signing`, `PhoenixImage.Plug`, `PhoenixImage.Optimizer`, and
  `PhoenixImage.Component`, with optional `:allowed_fits` allowlisting.
- **Container fill contract** for `fill={true}` images in
  `PhoenixImage.Component`, preserving CSS custom property casing and merging
  user styles cleanly.
- **Optional server-side caching** via the `PhoenixImage.Cache` behaviour,
  versioned `PhoenixImage.CacheKey` identity, and the bounded single-node
  `PhoenixImage.Cache.File` adapter.
- **Request coalescing** via `PhoenixImage.Coalescer` so concurrent identical
  optimizations share work per node without duplicate cache lookups.
- **Cache and coalescing telemetry** events documented in
  [guides/telemetry.md](guides/telemetry.md).
- **Shared parameter validation**, aligning `PhoenixImage.Component` with the
  `PhoenixImage.Plug` contract.
- **Image correctness regression fixtures and tests** covering EXIF orientation,
  alpha preservation, extreme aspect ratios, and malformed/truncated inputs.
- **Protected-mode input format documentation and rejection tests** for AVIF,
  GIF, and TIFF in [guides/resource-protection.md](guides/resource-protection.md).

### Release automation

- CI creates GitHub Releases from the matching `CHANGELOG.md` section after
  Hex publication.

## [0.5.0](https://github.com/clschnei/phoenix_image/releases/tag/v0.5.0) — 2026-12-22

### Upgrading from 0.4

- **Configure your route before upgrading.** A Plug without `:origin` or
  `:allowed_origins`, such as the previous quick-start route, now returns 403
  for every image. Root-relative sources require `:origin`.
- Request headers no longer grant source access, and the Plug no longer accepts
  `:allowed_hosts`. See the
  [source migration guide](guides/remote-images.md#migrate-plug-configuration).
  The component's `:allowed_hosts` setting is unchanged.
- All processing modes reject upstream redirects.
- In static mode, upstream failures that returned 500 now return 502, timeouts
  return 504 and unreadable images return 422. Error responses no longer include
  internal diagnostics.
- `PhoenixImage.Optimizer.process/2` returns reason atoms or tuples instead of
  error strings.
- Elixir 1.17 and Erlang/OTP 27 are now required, with Plug 1.20.5 or later. If
  you use LiveView, it must satisfy
  `~> 1.0.22 or ~> 1.1.36 or >= 1.2.17 and < 2.0.0`.

### Other changes

- The Plug halts after every handled response.
- Added opt-in per-route transformation allowlists and signed optimization URLs
  for manual and component-generated URLs.
- Added static-mode telemetry and a tested
  [protected configuration for production](guides/resource-protection.md).
  Static mode remains the default.
- Added a compatibility matrix and updated dependencies to address Hex
  advisories.
- The Hex package no longer includes the maintainer-only release Mix task.

## [0.4.0](https://github.com/clschnei/phoenix_image/releases/tag/v0.4.0) — 2026-12-13

- Added opt-in `:protected` and `:adaptive` modes with bounded downloads,
  input checks, separate queues, memory reservations and telemetry.
  Static concurrency remains the default.
- Added guides for responsive images, remote sources, resource protection
  and telemetry, plus public API typespecs and executable component examples.

## [0.3.0](https://github.com/clschnei/phoenix_image/releases/tag/v0.3.0) — 2026-12-12

- The Plug treats blank `w`, `h` and `q` values as omitted, so forms can
  leave optional fields empty.
- Added `allowed_hosts: :any` for the Plug. The development demo uses it
  to try remote images.

## [0.2.0](https://github.com/clschnei/phoenix_image/releases/tag/v0.2.0) — 2026-12-11

- Bounded concurrent optimizations per node and added a FIFO queue shared
  by Plug requests and direct calls. Overload can now return HTTP 503.
- Return controlled errors for non-image upstream responses.

## [0.1.1](https://github.com/clschnei/phoenix_image/releases/tag/v0.1.1) — 2026-09-24

- Updated dependencies to address security advisories.

## [0.1.0](https://github.com/clschnei/phoenix_image/releases/tag/v0.1.0) — 2026-05-21

- Initial Hex release with on-demand HTTP optimization, resizing, format
  conversion and a responsive HEEx component.
