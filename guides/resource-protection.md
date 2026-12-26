# Resource protection

Choose a mode based on what you know about your source images and deployment.
The same limits apply to `PhoenixImage.Plug` and `PhoenixImage.Optimizer`.

| Mode | Use when | What it limits |
| --- | --- | --- |
| Static (default) | You control input sizes | Concurrent jobs and queue length |
| `:protected` | You need explicit input and processing limits | Source size, downloads, queues and estimated processing memory |
| `:adaptive` | Your Linux container shares resources with other work | Protected limits plus dynamic processing concurrency and memory budget |

**Since v0.4.0:** `:protected` and `:adaptive` are opt-in modes with
[telemetry](telemetry.md). Static concurrency remains the default.

## Recommended production configuration

Start with `:protected` in production. It sets fixed limits per BEAM node
for inputs, retained downloads and processing. The example uses short queues
and a 5 MiB limit per source; tune the values for your sources and node size.

```elixir
# config/runtime.exs
import Config

config :phx_image,
  mode: :protected,
  input_limits: [
    max_bytes: 5_242_880,
    max_pixels: 6_000_000,
    max_dimension: 4096,
    max_output_dimension: 2048,
    probe_bytes: 262_144,
    fetch_timeout: 3_000
  ],
  fetch: [
    max_concurrent: 2,
    max_queued: 8,
    queue_timeout: 750,
    retained_bytes: 16_777_216
  ],
  processing: [
    max_concurrent: 2,
    max_queued: 4,
    queue_timeout: 1_250,
    memory_budget: 268_435_456
  ]

config :phx_image, :image_component,
  device_sizes: [640, 750, 828, 1080, 1200, 1920, 2048]
```

This reserves up to 16 MiB for source payloads and 256 MiB for **estimated**
processing memory on each node. Leave headroom for the BEAM, native libvips
allocations, responses and other work. The processing budget is an admission
limit, not a cap on peak resident memory. In this example, the two queue
waits and fetch deadline add up to five seconds; configure your reverse
proxy and any other request timeouts to allow that plus expected processing
and response time. Active processing has no deadline.

The `device_sizes` override keeps `fill` and nonempty `sizes` candidates
within the 2048-pixel output limit by dropping the default `3840w`
candidate. The standard `image_sizes` already fit this limit, but fixed-size
images (without `sizes` or `fill`) include `image_sizes` up to `2× width`
along with both their explicit `width` and `2× width` as candidates (capped
at `8192` and the source's intrinsic width limit). For example, with
`max_output_dimension: 2048`, a fixed-size image with `width: 1200` emits a
`2400w` candidate that triggers HTTP `413` (`:output_limit`), so keep
fixed-size `width` within half your output limit (or pass an explicit
`sizes` attribute). If you customize either width list, keep its entries
within your output limit. Keep both explicit fallback dimensions within the
limit as well.

Each `srcset` request specifies only a width. Protected mode also checks the
height derived from the source aspect ratio before resizing, so a portrait
image may need smaller candidate widths even when the requested width is
within the limit. A `fill` fallback URL has no dimensions and requests the
original size; both source dimensions must fit the output limit for that URL.
Check the widths and fallback URLs against the aspect ratios and sizes you serve.

Configure the Plug separately in your router, outside an aliased scope.
Replace these example origins with exact destinations the app can reach,
and omit `:allowed_origins` if you don't fetch from a separate CDN:

```elixir
get "/images/optimize", PhoenixImage.Plug,
  origin: "https://assets.example.com",
  allowed_origins: ["https://cdn.example.com"]
```

Root-relative paths resolve against `:origin` even behind a reverse proxy.
Neither the incoming host nor forwarded headers choose the fetch target.
Use HTTPS for production fetches over untrusted networks with a hostname and
certificate the app can validate. Client-facing TLS termination at a proxy
doesn't secure the separate fetch from the app to the origin. Choose a source
service serving public assets directly; every mode rejects upstream redirects,
including HTTP-to-HTTPS redirects. See [remote images](remote-images.md) for
origin matching and proxy deployments.

Before rolling out, check that sources are single-image JPEG, PNG or WebP.
AVIF is available as an output if supported by your libvips build, but is not a
protected or adaptive input. Restart a canary node with the new configuration
and try a supported image (200), an oversized source (413) and an unsupported
input (415) through the Plug. Request a generated responsive candidate URL
(for example, `2048w` for a landscape image) and its fallback `src`; confirm
both return 200. Include portrait or `fill` images if you serve them.
Check [telemetry](telemetry.md) and the node's memory under representative
load before restarting the remaining nodes.
To roll back, remove `mode` or set `mode: :static` and restart the affected nodes.
Keep the configured origins in place.

For rollout checks, bypass the CDN cache or use uncached optimizer URLs so
requests exercise the new settings. Successful responses are public and
immutable for a year by default. Use versioned sources and keep the full query
string in the CDN cache key, including the source URL and transform parameters.
Use a shorter `:cache_control` lifetime for mutable public assets and avoid
caching optimizer error responses at the proxy.

## Static concurrency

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

## Request coalescing

Before entering admission, `PhoenixImage.Optimizer.process/2` coalesces
concurrent identical requests per BEAM node via `PhoenixImage.Coalescer`,
keyed by `PhoenixImage.CacheKey`.

- **Admission budget preservation:** Only the first caller (the leader)
  acquires an admission permit and fetches the source. Concurrent callers for
  the same authorized key wait on the coalescer without occupying additional
  admission slots or issuing duplicate upstream fetches.
- **Bounded waiting and timeouts:** Each in-flight key has a FIFO waiter queue
  bounded by the active mode's queue settings (`max_queued_jobs` and
  `queue_timeout` in `:static`; `fetch.max_queued` and `fetch.queue_timeout`
  in `:protected` and `:adaptive`). A zero queue cap disables follower waiting
  and returns `{:error, :busy}` immediately. A follower whose deadline expires
  returns `{:error, :queue_timeout}`. Both map to HTTP 503 in the Plug.
- **Independent cancellation:** If a waiting follower exits or times out, only
  that follower is removed; the leader and other waiters continue unaffected.
- **Failure recovery and retries:** If the leader dies before completing, its
  admission worker is terminated as usual and the coalescer promotes the next
  live waiter to start a fresh attempt (or reclaims the key if no waiters
  remain). Because the promoted follower starts a fresh admission run with a new
  `queue_timeout`, its total pre-fetch wait can approach 2× `queue_timeout`;
  account for this when sizing HTTP request timeouts. If the leader raises,
  throws, or exits explicitly, waiting followers receive
  `{:error, :unavailable}`, the key is reclaimed, and the exception is re-raised
  in the leader. Failed results are shared only with callers waiting on that
  flight and are never cached, so subsequent requests retry cleanly.
- **Caching disabled:** Coalescing operates strictly on in-flight work in
  memory, so it protects bursts even when response caching is disabled.
- **Invalid inputs:** Requests whose source URL or options cannot produce a
  valid `PhoenixImage.CacheKey` bypass coalescing and go straight to admission,
  preserving existing error responses.

## Protected and adaptive configuration

To enable protection with defaults, add `config :phx_image, mode: :protected`
to your application configuration and restart. Check source compatibility first:
these modes accept single-image JPEG, PNG and WebP inputs.
For example, AVIF is still an output option but cannot be used as an input.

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

## Inputs and deadlines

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

## Input and output format matrix

Protected and adaptive modes only admit an input format when all four checks
can be enforced before decoding: **bounded metadata inspection** within
`probe_bytes`, reliable **single-page verification**, a bounded **memory
estimate**, and **decoder agreement** with the probed dimensions.

| Format | Static input | Protected / adaptive input | Output | Decision & rationale |
| --- | --- | --- | --- | --- |
| JPEG (`.jpg`, `.jpeg`) | Yes | Single-image (SOF0/1/2; rejects MPF) | Yes | **Supported.** Bounded prefix scan through SOS; decoder dimensions and `pages == 1` verified. |
| PNG (`.png`) | Yes | Single-image (rejects APNG `acTL`) | Yes | **Supported.** Bounded prefix scan through first `IDAT`; decoder dimensions and `pages == 1` verified. |
| WebP (`.webp`) | Yes | Single-image (VP8/VP8L/VP8X; rejects animated VP8X) | Yes | **Supported.** Bounded prefix scan; decoder dimensions and `pages == 1` verified. |
| AVIF (`.avif`) | If libvips decodes it | Rejected (`:unsupported_input`, HTTP 415) | Yes, if libvips exposes an in-memory AVIF encoder | **Deferred as input.** ISOBMFF `meta` boxes can appear after `mdat`; `ispe` extents do not reliably reflect derived items (`grid`/overlay), `clap` crops, or `irot` rotation; multi-page AVIF shares the same `ftyp` brands (`avif`/`mif1`/`miaf`) as single-image AVIF; libheif tile/auxiliary decode memory is not bounded by the current pixel estimate. |
| HEIC / HEIF (`.heic`, `.heif`) | If libvips decodes it | Rejected (`:unsupported_input`, HTTP 415) | No | **Deferred.** Same ISOBMFF/libheif container risks as AVIF, plus optional HEVC codec availability. |
| GIF (`.gif`) | If libvips decodes it | Rejected (`:unsupported_input`, HTTP 415) | No | **Deferred.** GIF headers carry no page count; confirming single-frame requires scanning all sub-blocks to the trailer (`0x3B`), which can exceed `probe_bytes`, and frame descriptors can disagree with the Logical Screen Descriptor. |
| TIFF (`.tif`, `.tiff`) | If libvips decodes it | Rejected (`:unsupported_input`, HTTP 415) | No | **Deferred.** IFDs can reside anywhere in the file (often after pixel data), so bounded prefix inspection cannot reliably read dimensions or page counts. |
| JPEG XL (`.jxl`) | If libvips decodes it | Rejected (`:unsupported_input`, HTTP 415) | No | **Deferred.** Not present in the baseline libvips build used for evaluation (`8.18.3`). |
| SVG (`.svg`) | If libvips decodes it | Rejected (`:unsupported_input`, HTTP 415) | No | **Deferred.** Vector XML format with no inherent raster bounds or page count and higher parser/resource-exhaustion risk; omitted from the baseline libvips build (`8.18.3`). |
| BMP (`.bmp`) | If libvips decodes it | Rejected (`:unsupported_input`, HTTP 415) | No | **Deferred.** Not present in the baseline libvips build used for evaluation (`8.18.3`). |

Revisit a deferred input format only with a bounded parser, explicit single-page
and decoder-agreement checks, codec-specific memory accounting, and regression
tests using valid, multi-page, and malformed fixtures.

> Note: On Vix 0.41.0 / libvips 8.18.3, `Vix.Vips.Foreign.find_save_buffer(".avif")`
> returns an error even when `libheif` can write `.avif` buffers via `Image.write/3`,
> so `PhoenixImage.Optimizer` currently reports `:encoder_unavailable` (HTTP 500)
> for `format: :avif` on builds with that registry layout.

Each stage has strict FIFO admission, its own queue capacity and a separate
waiting deadline including controller mailbox time. A large job can hold up
smaller jobs. An estimate above the configured budget fails immediately;
temporary shortages wait subject to queue limits. Set the HTTP timeout above
both waits **plus** fetch and expected processing/response time. There is no
processing deadline. On caller loss, workers are stopped; capacity is reclaimed
after worker exit. Controller restart drains the old workers before reopening.

## Troubleshooting

For a 413, check source dimensions and byte size first, then the requested
output box and memory estimate. A 503 indicates temporary capacity or
availability problems; increasing the queue only helps with short bursts.
Use [telemetry](telemetry.md) to identify the affected stage.

| HTTP | Error reason | Modes |
| --- | --- | --- |
| 400 / 403 | Parameter / host checks | All |
| 404 | `:not_found` | All |
| 413 | `:source_limit`, `:output_limit`, `:memory_limit` | Protected and adaptive |
| 415 | `:unsupported_input` | Protected and adaptive |
| 422 | `:invalid_image` (decoder could not open the image) | All |
| 422 | `:invalid_metadata` (inconclusive recognized header or decoder mismatch) | Protected and adaptive |
| 500 | `:encoder_unavailable`, `:processing_failed` | All |
| 502 | `:fetch_failed` (other upstream errors, including rejected redirects) | All |
| 503 | `:busy`, `:queue_timeout`, `:unavailable`; includes `Retry-After: 1` and `Cache-Control: no-store` | All |
| 504 | `:fetch_timeout` | All |

Direct callers upgrading from 0.4 should match on `{:error, reason}` using
the reason atoms above instead of parsing fetch or processing error strings.

## How adaptive mode adjusts concurrency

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
