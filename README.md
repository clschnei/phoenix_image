# PhoenixImage

An on-demand image optimization library for Phoenix applications.
`phx_image` provides a Plug that fetches source images, resizes/transcodes
them, and serves them with caching headers. It also provides a Next.js-like
`<.image />` function component for Phoenix templates.

## Features

- **On-Demand Optimization:** Fetch, resize, and convert images on the fly via HTTP.
- **Aspect-Preserving Resizing:** Keep original aspect ratio while fitting requested dimensions.
- **Multiple Formats:** Supports outputting as `webp`, `avif`, `jpg`, and `png`.
- **High Performance:** Powered by `libvips` via the `image` library for extremely fast processing.
- **Built-in Caching Headers:** Automatically sets `Cache-Control` headers for long-term browser caching.

## Installation

The package can be installed by adding `phx_image` to your list of dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:phx_image, "~> 0.3.0"}
  ]
end
```

`PhoenixImage.Component` depends on `:phoenix_live_view`. Add it explicitly if
you use the component:

```elixir
def deps do
  [
    {:phx_image, "~> 0.3.0"},
    {:phoenix_live_view, "~> 1.0"}
  ]
end
```

## Usage

### Demo App

This repo includes a Phoenix demo app in `demo/` for manual testing.

```bash
cd demo
mix deps.get
mix phx.server
```

Open `http://localhost:4000` and use the form to test `/images/optimize`.

### As a Plug

You can mount the `PhoenixImage.Plug` in your Phoenix router or as part of a standalone Plug pipeline:

```elixir
# In your router.ex
scope "/images" do
  pipe_through :browser
  get "/optimize", PhoenixImage.Plug, []
end
```

### As a Component (`<.image />`)

Add to your Phoenix components module:

```elixir
defmodule MyAppWeb.CoreComponents do
  use Phoenix.Component
  import PhoenixImage.Component, only: [image: 1]
end
```

Use in HEEx:

```heex
<.image
  src="https://example.com/photo.jpg"
  alt="Scenic view"
  width={1200}
  height={800}
  sizes="100vw"
/>
```

Required sizing rule:

- `fill={true}` OR both `width` and `height`.

Configure component defaults:

```elixir
config :phx_image, :image_component,
  optimize_path: "/images/optimize",
  device_sizes: [640, 750, 828, 1080, 1200, 1920, 2048, 3840],
  image_sizes: [16, 32, 48, 64, 96, 128, 256, 384],
  allowed_hosts: ["example.com", "cdn.example.com"]
```

### Plug Options

`PhoenixImage.Plug` supports:

- `:cache_control` (default: `public, max-age=31536000, immutable`)
- `:allowed_hosts` (default: `[]`): extra hosts allowed for absolute `src`
  URLs in addition to the request host. Set to `:any` to allow any HTTP(S)
  source host.

### Query Parameters

- `src` (required): source image location.
  - Absolute `http://` or `https://` URL, or
  - Root-relative path like `/images/logo.png` (resolved against request host).
- `w` (optional): positive integer width, max `8192`.
- `h` (optional): positive integer height, max `8192`.
- `q` (optional): quality from `1` to `100`.
- `f` (optional): output format `webp|avif|jpg|png`. Default: `webp`.
- `upscale` (optional): `true|false`. Default: `false`.

Blank `w`, `h`, and `q` values are treated as omitted.

### Resize Behavior

- `w` only: scales to width, preserves aspect ratio.
- `h` only: scales to height, preserves aspect ratio.
- `w` + `h`: fits inside the box while preserving aspect ratio
  (does not crop to exact dimensions).
- By default, requests that would enlarge the image are clamped to source size.
- With `upscale=true`, enlarge is allowed up to `2x` source size.

### Example

Requesting a 400px wide WebP version of an external image:

```text
GET /images/optimize?src=https://example.com/large-photo.jpg&w=400&f=webp
```

The response will include:
- The processed image binary.
- `Content-Type: image/webp`.
- `Cache-Control: public, max-age=31536000, immutable`.
- `x-phoenix-image-upscale: skipped` when a requested enlargement was clamped.

### Relative `src` Example

```text
GET /images/optimize?src=/images/logo.png&w=320
```

### Error Semantics

- `400 Bad Request`: missing/invalid parameters.
- `403 Forbidden`: `src` host is not same-host and not in `:allowed_hosts`.
- `404 Not Found`: upstream source returned 404.
- `500 Internal Server Error`: upstream/image-processing failures.
- `503 Service Unavailable`: `Image optimization queue full`,
  `Image optimization queue wait expired`, or `Image optimization unavailable`.
  These responses include `Retry-After: 1` and `Cache-Control: no-store`.

### Concurrent Optimization (default: `:static`)

```elixir
config :phx_image,
  max_concurrent_jobs: 2,
  max_queued_jobs: 20,
  queue_timeout: 5_000
```

The values shown are the startup defaults. `max_concurrent_jobs` and
`queue_timeout` (milliseconds) must be positive integers. `max_queued_jobs` must
be a non-negative integer; zero disables waiting. Invalid values prevent startup.
The `:phx_image` application starts the controller automatically, with
no consumer supervision changes or LiveView dependency. If your runtime
disables automatic application startup, call
`Application.ensure_all_started(:phx_image)` before using the optimizer.

Plug requests and direct `PhoenixImage.Optimizer.process/2` calls share the same
per-BEAM-node limit. A permit covers the pipeline from before the upstream fetch
through encoding. When all permits are in use, requests wait synchronously in
FIFO admission order without fetching their sources. A full queue returns
`{:error, :busy}` immediately. If admission takes too long, the optimizer
returns `{:error, :queue_timeout}`; this deadline covers waiting, including time
in the controller's mailbox, and does not apply to active work. If admission is
unavailable, the optimizer returns `{:error, :unavailable}`. The Plug maps all
three errors to 503. The queue absorbs short bursts without increasing throughput.
Keep the queue wait below your deployment's HTTP request timeout.

Each admitted job runs in a supervised task. The controller monitors callers
to remove abandoned waiters and reclaim active permits after their workers stop.
If the controller crashes, its supervisor shuts down the old job processes
before restarting admission. Waiting calls and calls interrupted by this shutdown
return `{:error, :unavailable}`. The limit
bounds concurrent pipelines; individual images can still use substantial memory
and libvips manages its own native threads. Native work already underway may take
time to stop.

### Opt-in resource protection

Start with `:protected` for fixed stage limits. Change `mode` to `:adaptive`
to also tune processing concurrency. Both use these startup defaults:

```elixir
config :phx_image,
  mode: :protected,
  input_limits: [
    max_bytes: 10_485_760, max_pixels: 25_000_000, max_dimension: 8192,
    max_output_dimension: 4096, probe_bytes: 262_144, fetch_timeout: 5000
  ],
  fetch: [
    max_concurrent: 4, max_queued: 20, queue_timeout: 5000,
    retained_bytes: 67_108_864
  ],
  processing: [
    max_concurrent: 4, max_queued: 10, queue_timeout: 5000,
    memory_budget: 536_870_912
  ]
```

Omit any nested setting to use its default. The three sections are keyword
lists; unknown section entries and invalid values prevent startup. Use positive
integers (bytes, pixels, job counts and milliseconds). `max_queued` can be zero
to disable waiting. Timeouts cannot exceed 2,147,483,647 ms. `retained_bytes`
must cover at least one `max_bytes`. The static settings above apply only to
`:static`. To roll back, remove `mode` or set it to `:static` and restart.

**Limits are per BEAM node.** Budget for other applications, nodes and native
work sharing the container. Input and admission limits are enforced, but
memory costs are estimates. Even one image or an already-running native
operation can exceed its estimate. There is no guarantee against OOM or CPU
saturation. Neither mode changes global libvips thread settings.

#### Inputs and deadlines

1. Each fetch reserves `max_bytes` before starting. A single streamed GET
   requests identity encoding, without HEAD, redirects or application retries.
   Oversized `Content-Length` is rejected at headers; each body chunk is
   counted before appending, regardless of the advertised length. The fetch
   deadline covers connection setup, download and probing together.
2. Only the first `probe_bytes` (or the entire body if shorter) are inspected
   for dimensions. Supported inputs are single-image JPEG (SOF0/1/2 through
   start of scan), PNG (through first IDAT header), and WebP (VP8/VP8L/VP8X).
   MPF JPEG, APNG, animated WebP, other formats and non-identity content
   encodings are rejected. Long metadata can exhaust the prefix. The decoder
   must agree with the probed dimensions and report one page.
3. Both source sides and their product are limited. The output side limit
   applies to requested dimensions, the inferred aspect-ratio box (rounded
   up before upscale clamping), and the actual result before encoding.
   With no resize, the source must fit the output cap too. Plug's 8192px
   parameter ceiling still applies. Direct `Optimizer.process/2` calls must
   supply positive integer dimensions or omit them; invalid types and
   non-positive dimensions return `{:error, {:bad_request, message}}`.
4. The worker keeps the binary in memory, releasing the fetch slot and
   reducing its input reservation to actual bytes through processing. No
   temporary files are used. The byte counter covers payloads, not socket
   buffers, allocator overhead, copies or encoded responses. The controller
   reserves **16 MiB + 16 bytes/source pixel + 16 bytes/output box pixel**
   (32 per output pixel for AVIF) before decoding. This is a starting
   allowance for decode, resize and encode, not a prediction of peak RSS.

Each stage has strict FIFO admission, its own queue capacity and a separate
waiting deadline including controller mailbox time. A large job can hold up
smaller jobs. An estimate above the configured budget fails immediately;
temporary shortages wait subject to queue limits. Set the HTTP timeout above
both waits **plus** fetch and expected processing/response time. There is no
processing deadline. On caller loss, workers are stopped; capacity is reclaimed
after worker exit. Controller restart drains the old workers before reopening.

| HTTP | Optimizer error reason in protected modes |
| --- | --- |
| 400 / 403 | Existing Plug parameter / host checks |
| 404 | `:not_found` |
| 413 | `:source_limit`, `:output_limit`, `:memory_limit` |
| 415 | `:unsupported_input` |
| 422 | `:invalid_metadata` (inconclusive recognized header or decoder mismatch) |
| 500 | Image processing error string |
| 502 | `:fetch_failed` (other upstream errors, including redirects) |
| 503 | `:busy`, `:queue_timeout`, `:unavailable`; same retry and no-store headers as static |
| 504 | `:fetch_timeout` |

#### Adaptive mode

Processing starts at one. Linux sampling runs once per second using unified
cgroup v2 at `/sys/fs/cgroup` and `/proc/self/cgroup`. CPU capacity is the
minimum of `cpuset.cpus.effective` count, process `Cpus_allowed_list` count
and visible `cpu.max` quota/period. Ancestor checks include the mount root
when its limit files exist, including a container namespace root. The worker ceiling is that capacity
rounded up, capped by `processing.max_concurrent`. CPU load uses the change
in `cpu.stat` `usage_usec` divided by elapsed time and capacity.

Available bytes and free fraction use the tightest of host `MemAvailable`
relative to `MemTotal` and finite `memory.max` minus `memory.current` relative
to that limit across sampled groups. The controller allows total outstanding
estimates up to the smaller of half available bytes and `memory_budget`.
This deliberately counts reservations even when usage already reflects some
allocations. `/proc/self/status` `VmRSS` includes native resident allocations
and is reported for monitoring, not subtracted again.

- Below 5% free or 32 MiB available, pause new processing immediately.
  Running jobs finish and queued deadlines continue.
- Below 15% free or at least 95% CPU for two successive samples, reduce the
  target by one, down to one outside a pause. A lower CPU ceiling applies
  immediately (`:cpu_ceiling`) and restarts the increase cooldown. No tuning
  decision cancels active jobs.
- At least 25% free and under 75% CPU for three successive samples with
  queued demand and a successful completion in the last three samples permits
  one more job. A pressure sample breaks this window. Wait five fresh samples
  after a change before increasing again. A pending read does not consume
  completions or count as a new sample.
  Recovery from zero uses the same headroom and cooldown without requiring
  demand or completions.
- Missing, failed or stale (>3 seconds) measurements, cgroup v1, unsupported
  mounts and non-Linux systems fall back to one processing job and the
  configured memory budget. Fetch limits and queues never scale.

#### Monitoring and rollout

Attach handlers to `[:phoenix_image, event]` in either opt-in mode:

| Event | Measurements and metadata |
| --- | --- |
| `:state` | `fetch_active`, `fetch_waiting`, `processing_active`, `processing_waiting`, `retained_bytes` (including fetch reservations), `reserved_bytes`, `target` |
| `:admit` | `wait_ms`, `estimated_bytes`; metadata `stage` |
| `:complete` | Successful processing `duration_ms` excluding fetch and waits; metadata `stage` |
| `:reject` | `count`; metadata `stage`, `reason` including deadline and overload errors |
| `:resources` | Adaptive `at` (monotonic ms), `capacity`, `usage_us`, `headroom`, `free_ratio`, `rss`, or failure metadata `reason` |
| `:policy` | Adaptive `target`, `budget`, `completions` since last update; metadata `reason` (e.g. `:increase`, `:pressure`, `:critical`, `:stale`, `:unsupported_platform`) |

Canary with small limits, compare RSS and container usage against reservations,
then monitor waits, processing time, rejects and fallback reasons before
raising ceilings. Run the workload separately:

```sh
mix test --only resource_workload test/resource_workload_test.exs
```

CI runs it on a 2-vCPU, 8 GiB Linux runner with a 32 MiB retained-input
limit and 130 MiB processing budget. The test checks all three input formats,
queue demand and reservation bounds. It prints resource samples and peak
reservations. On unsupported platforms it exercises the one-job fallback.
To check detection in a smaller cgroup v2 container, run the same command
with `EXPECTED_CPU_CAPACITY=1 MAX_HEADROOM_MIB=1024` inside a container
limited to one CPU and 1 GiB. These variables assert limits, not set them.
Repeat with representative images under your deployment quotas before tuning;
compressed size alone does not predict processing or output size.

## Requirements

- **libvips:** This library requires `libvips` to be installed on your system.
  - macOS: `brew install vips`
  - Linux: `apt install libvips-dev` (or equivalent for your distribution)

## Compatibility

- Elixir `~> 1.15`
- Plug `~> 1.19`
- Optional component dependency: `phoenix_live_view ~> 1.0`
- System dependency: `libvips` with desired output codecs (`webp`, `avif`, etc.)

## Security Notes

- Validate `src` inputs and restrict with `:allowed_hosts` for remote fetches.
- Avoid exposing unrestricted optimizer endpoints on untrusted networks.

## License

Apache-2.0. See [LICENSE](LICENSE).

Documentation can be generated locally with:

```bash
mix docs
```

Docs are published automatically to GitLab Pages from the default branch.

## Releasing

GitLab CI checks the Hex package and docs with `mix hex.publish --dry-run --yes`
on branches, merge requests, and tags. It publishes both to Hex after all checks
pass on a protected `vMAJOR.MINOR.PATCH` tag that matches `mix.exs`.

One-time GitLab setup:

1. Protect `v*` tags and restrict tag creation to release maintainers.
2. Add `HEX_API_KEY` as a masked, hidden, protected CI/CD variable, ideally
   scoped to the `hex` environment. Give the key only `api:read` and
   `publish:phx_image` permissions and set an expiration.

After merging the version bump, run the release task from the up-to-date default
branch to run local checks and create and push the release tag:

```bash
mix release.publish --no-publish
```

If [staged publishing](https://hex.pm/docs/publish#staged-publishing) is enabled,
approve the staged release in Hex after the publish job succeeds.
