# Telemetry

The [protected and adaptive modes](resource-protection.md) emit events under
`[:phoenix_image, event]`. These modes are unreleased since v0.3.0. Static
mode doesn't emit these events.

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
| `:state` | `fetch_active`, `fetch_waiting`, `processing_active`, `processing_waiting`, `retained_bytes` (including fetch reservations), `reserved_bytes`, `target` | None |
| `:admit` | `wait_ms`, `estimated_bytes` | `stage` (`:fetch` or `:processing`) |
| `:complete` | `duration_ms` for successful processing, excluding fetch and waits | `stage` (`:processing`) |
| `:reject` | `count` | `stage`, `reason` (non-atom errors become `:processing_failed`) |
| `:resources` (adaptive) | `at` (monotonic ms), `capacity`, `usage_us`, `headroom` (bytes), `free_ratio`, `rss` (bytes); empty on failure | `reason` on failure |
| `:policy` (adaptive) | `target`, `budget` (bytes), `completions` since last update | `reason`, e.g. `:increase`, `:pressure`, `:critical`, `:stale`, `:unsupported_platform` |

## Tune a deployment

Start with small limits and representative images. Compare process RSS and
container memory usage against reservations before raising the budget.

- Rising fetch waits with low processing waits suggest checking upstream latency.
- Compare processing waits with `duration_ms` and `target` to distinguish
  slow work from reduced capacity.
- If the adaptive target stays at one, check policy reasons and resource
  sampling failures before increasing `processing.max_concurrent`.
