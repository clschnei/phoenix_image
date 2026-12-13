# Changelog

## [0.4.0](https://gitlab.com/clschnei/phoenix_image/-/tags/v0.4.0) — 2026-12-13

- Added opt-in `:protected` and `:adaptive` modes with bounded downloads,
  input checks, separate queues, memory reservations and telemetry.
  Static concurrency remains the default.
- Added guides for responsive images, remote sources, resource protection
  and telemetry, plus public API typespecs and executable component examples.

## [0.3.0](https://gitlab.com/clschnei/phoenix_image/-/tags/v0.3.0) — 2026-12-12

- The Plug treats blank `w`, `h` and `q` values as omitted, so forms can
  leave optional fields empty.
- Added `allowed_hosts: :any` for the Plug. The development demo uses it
  to try remote images.

## [0.2.0](https://gitlab.com/clschnei/phoenix_image/-/tags/v0.2.0) — 2026-12-11

- Bounded concurrent optimizations per node and added a FIFO queue shared
  by Plug requests and direct calls. Overload can now return HTTP 503.
- Return controlled errors for non-image upstream responses.

## [0.1.1](https://gitlab.com/clschnei/phoenix_image/-/tags/v0.1.1) — 2026-09-24

- Updated dependencies to address security advisories.

## [0.1.0](https://gitlab.com/clschnei/phoenix_image/-/tags/v0.1.0) — 2026-05-21

- Initial Hex release with on-demand HTTP optimization, resizing, format
  conversion and a responsive HEEx component.
