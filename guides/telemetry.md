# Telemetry

All [admission modes](resource-protection.md) emit events under
`[:phoenix_image, event]` for work submitted through the Plug or the optimizer.

## Record rejected jobs

Define a handler that identifies the stage and reason for each rejection:

```elixir
defmodule MyApp.ImageMetrics do
  require Logger

  def handle_event([:phoenix_image, :reject], %{count: count}, meta, _config) do
    Logger.warning("Image jobs rejected: #{count}, stage=#{meta.stage}, reason=#{meta.reason}")
  end
end
```

Attach it once in your application's `start/2`, before starting the supervisor:

```elixir
:ok = :telemetry.attach(
  "phoenix-image-rejections",
  [:phoenix_image, :reject],
  &MyApp.ImageMetrics.handle_event/4,
  nil
)
```

Handlers run synchronously in the emitting process. Keep them short. For
high traffic, count rejections by stage and reason instead of logging each one.

## Event reference

| Event | Measurements | Metadata |
| --- | --- | --- |
| `:state` (protected and adaptive) | `fetch_active`, `fetch_waiting`, `processing_active`, `processing_waiting`, `retained_bytes` (including fetch reservations), `reserved_bytes`, `target` | None |
| `:admit` | `wait_ms` (milliseconds from joining the stage to admission), `estimated_bytes` (bytes, or 0 when no estimate is used) | `stage` |
| `:complete` | `duration_ms` (milliseconds of successful work after admission) | `stage` |
| `:reject` | `count` (1 per rejection or failed job) | `stage`, `reason` |
| `:cache` | `count` (1 per adapter operation), `duration_ms` (monotonic ms spent in the adapter call) | `operation`, `outcome`, optional `reason` |
| `:coalesce` | `count` (1 per caller), `duration_ms` (leader execution ms) or `wait_ms` (follower wait ms) | `role`, `outcome`, optional `reason` |
| `:resources` (adaptive) | `at` (monotonic ms), `capacity`, `usage_us`, `headroom` (bytes), `free_ratio`, `rss` (bytes); empty on failure | `reason` on failure |
| `:policy` (adaptive) | `target`, `budget` (bytes), `completions` since last update | `reason`, e.g. `:increase`, `:pressure`, `:critical`, `:stale`, `:unsupported_platform` |

### Cache events

`[:phoenix_image, :cache]` is emitted by `PhoenixImage.Cache` for each enabled
adapter lookup and store. When caching is disabled (`cache: nil` or
`cache: false`, the default), no `:cache` events are emitted. Direct calls whose
`PhoenixImage.CacheKey.build/3` fails also bypass the cache without emitting
`:cache` events.

| `operation` | `outcome` | `reason` (only on `:error`) | Meaning |
| --- | --- | --- | --- |
| `:lookup` | `:hit` | — | Adapter returned a valid cached entry; admission and origin fetch are skipped. |
| `:lookup` | `:miss` | — | Adapter returned `:miss` (absent or expired). |
| `:lookup` | `:error` | `:adapter_error` | Adapter returned `{:error, _reason}` (degraded to `:miss`). |
| `:lookup` | `:error` | `:malformed_entry` | Adapter returned an invalid entry or unexpected value (degraded to `:miss`). |
| `:lookup` | `:error` | `:exception`, `:exit`, `:throw` | Adapter raised, exited, or threw (degraded to `:miss`). |
| `:store` | `:ok` | — | Adapter returned `:ok` after storing a successful result. |
| `:store` | `:error` | `:adapter_error` | Adapter returned `{:error, _reason}` (ignored). |
| `:store` | `:error` | `:unexpected_result` | Adapter returned a value other than `:ok` or `{:error, _reason}` (ignored). |
| `:store` | `:error` | `:exception`, `:exit`, `:throw` | Adapter raised, exited, or threw (ignored). |

### Coalescing events

`[:phoenix_image, :coalesce]` is emitted in each caller's process by
`PhoenixImage.Coalescer` when a coalesced request completes or is rejected.
Coalescing runs even when response caching is disabled.

| `role` | `outcome` | Timing measurement | `reason` | Meaning |
| --- | --- | --- | --- | --- |
| `:leader` | `:completed` | `duration_ms` | — | Caller executed the shared work and returned normally, including `{:error, reason}` tuples such as upstream failures (and promoted waiters that took over after a leader crash). |
| `:leader` | `:error` | `duration_ms` | `:exception`, `:exit`, `:throw` | Leader raised, exited, or threw; waiting followers received `{:error, :unavailable}` and the exception was re-raised. |
| `:follower` | `:shared` | `wait_ms` | — | Caller waited for the leader and reused its result (including `{:error, reason}` tuples) without acquiring an extra admission permit or fetching upstream. |
| `:follower` | `:rejected` | `wait_ms` | `:busy`, `:queue_timeout`, `:unavailable` | Caller could not join or finish waiting on the in-flight job. |

### Stages

- **Static:** `:admit`, `:complete`, and `:reject` use `stage: :pipeline` and
  `mode: :static`. One permit covers fetching, decoding, resizing, and encoding.
  `wait_ms` includes the controller's mailbox and queue time. `duration_ms`
  measures the pipeline in the worker, including fetch and excluding admission
  wait. Static mode reports `estimated_bytes: 0` because it does not estimate
  memory. A full queue (`:busy`) or expired wait (`:queue_timeout`) emits only
  `:reject`. An admitted job emits `:complete` on success or `:reject` on
  failure. If the admission controller is unavailable, it cannot report the
  outcome.
- **Protected and adaptive:** `:admit` and `:reject` use `stage: :fetch` or
  `stage: :processing`. `:complete` uses `stage: :processing`; its duration
  excludes fetch and queue waits. These modes do not attach a `:mode` key.

PhoenixImage uses bounded reason atoms for rejection, cache, and coalescing
metadata. Non-atom errors and static worker exceptions are reported as
`:processing_failed`. Telemetry does not include cache keys, source URLs,
credentials, request parameters, or raw error details.

## Tune a deployment

Start with small limits and representative images. Compare process RSS and
container memory usage against reservations before raising the budget.

- Rising fetch waits with low processing waits suggest checking upstream latency.
- Compare processing waits with `duration_ms` and `target` to distinguish
  slow work from reduced capacity.
- If the adaptive target stays at one, check policy reasons and resource
  sampling failures before increasing `processing.max_concurrent`.
