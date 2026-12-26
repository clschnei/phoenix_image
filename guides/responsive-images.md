# Responsive images

`PhoenixImage.Component` builds the URLs. The browser chooses which one to
load using the available widths, the layout width and the screen's pixel density.
Mount `PhoenixImage.Plug` and import the component as shown in the [quick start](../README.md).

## Fixed-size image

```heex
<.image
  src="/images/avatar.jpg"
  alt="Maya Chen"
  width={96}
  height={96}
  intrinsic_width={192}
  intrinsic_height={192}
/>
```

Without `sizes` or `fill`, the component sets `sizes="96px"` so the browser
knows the rendered slot width while keeping HTML `width` and `height` at `96`.
It includes `image_sizes` up to `2×` the requested width along with the `1×`
(`96w`) and `2×` (`192w`) candidates—here 16, 32, 48, 64, 96, 128 and 192
pixels wide—so high-density screens can load a crisp `2×` image. When the source
is smaller than `192` pixels wide (or `2×` hits an output limit), candidates
are clamped and deduplicated. Use a source with the intended aspect ratio:
the optimizer preserves proportions, even for a square box.

## Intrinsic dimensions and fallback behavior

Because the component performs no network I/O during rendering, it only emits
`srcset` when you supply `intrinsic_width` (and optionally `intrinsic_height`):

- **Known dimensions**: Each candidate width is clamped to the maximum width
  the optimizer can actually return, respecting `upscale` (`1×` when `false`,
  `2×` when `true`), the default `8192` pixel output ceiling, and aspect-ratio
  height capping when `intrinsic_height` is provided. Duplicate widths produced
  by clamping are removed so every descriptor matches the decoded output width.
  Note that `8192` is the default parameter ceiling; protected modes may
  configure a smaller `max_output_dimension` and return HTTP `413`
  (`:output_limit`) for widths above that limit.
- **Unknown dimensions**: When `intrinsic_width` is omitted, both `srcset` and
  `sizes` are omitted and the browser loads the optimized fallback `src`
  directly. This avoids advertising widths that the optimizer would clamp down.

`intrinsic_height` requires `intrinsic_width`. Both must be integers in
`1..8192`.

## Flexible layout

```heex
<.image
  src="/images/ridge.jpg"
  alt="A trail along the ridge"
  width={1200}
  height={800}
  intrinsic_width={2400}
  intrinsic_height={1600}
  sizes="(max-width: 600px) 100vw, 600px"
  style="width: 100%; max-width: 600px; height: auto;"
/>
```

Here the image takes up the viewport width on small screens and stops at
600 CSS pixels. `sizes` describes that layout to the browser; CSS sets it.
A nonempty `sizes` switches the candidates to `device_sizes`, so a high-density
display can request a 1200-pixel image for a 600-pixel slot.

The fallback `src` includes both dimensions. With the default `fit="fit"`,
each `srcset` candidate asks only for a width. With `fit="crop"` and explicit
`width`/`height` (`fill={false}`), each `srcset` candidate pairs its width with
`h = max(1, round(w * height / width))` so the browser picks cropped variants
with the target aspect ratio, capping candidate widths so both `w` and `h` stay
within `8192` and within `intrinsic_width` / `intrinsic_height` (scaled by the
`upscale` factor). With `fit="crop"` and `fill={true}`, `srcset` candidates
remain width-only because the container aspect ratio is unknown at render time.
With `intrinsic_width` set, any candidate larger than the source (or `2×` the
source when `upscale={true}`) is clamped and deduplicated.

## Prioritize a hero image

```heex
<div style="position: relative; aspect-ratio: 3 / 1; overflow: hidden;">
  <.image
    src="/images/ridge.jpg"
    alt="Snow falling over the ridge"
    fill={true}
    intrinsic_width={2400}
    intrinsic_height={800}
    sizes="100vw"
    preload={true}
  />
</div>
```

`fill` omits HTML dimensions, selects `device_sizes`, and applies default
inline fill styles so the image occupies the reserved container before and
after load. `preload` sets `loading="eager"` and `fetchpriority="high"` on the
image. Reserve this for important images visible on first load.

## Container fill contract

When `fill={true}`, ownership is split cleanly between the component and the
caller:

- **Component owns** positioning and default sizing/fit on the `<img>` via
  inline styles:
  `position: absolute; inset: 0; width: 100%; height: 100%; object-fit: cover;`.
  Because these styles are rendered inline, `fill` works without shipping a
  library stylesheet and prevents the image from collapsing or shifting layout
  while loading.
- **Caller owns** the parent container. It must establish a positioning context
  (`position: relative`, `absolute`, `fixed`, or `sticky`) and reserve a
  non-zero box (for example via `aspect-ratio`, explicit `width`/`height`, or
  flex/grid track sizing). Add `overflow: hidden` on the parent when clipping
  to rounded corners.
- **User `class` and `style` are preserved**: `class` attributes are forwarded
  untouched, and declarations in `style` are merged after the defaults,
  replacing matching property names case-insensitively. Because inline `style`
  has higher CSS specificity than class selectors, override fill defaults (such
  as `object-fit` or `object-position`) via the `style` attribute rather than
  utility classes:

```heex
<div style="position: relative; aspect-ratio: 16 / 9; overflow: hidden;" class="rounded-lg">
  <.image
    src="/images/diagram.png"
    alt="Architecture diagram"
    fill={true}
    intrinsic_width={1600}
    intrinsic_height={900}
    sizes="(max-width: 768px) 100vw, 768px"
    class="bg-slate-50"
    style="object-fit: contain; object-position: top center;"
  />
</div>
```

This keeps `position: absolute; inset: 0; width: 100%; height: 100%;`,
replaces `object-fit: cover` with `object-fit: contain`, appends
`object-position: top center;`, and preserves `class="bg-slate-50"`.

- **Conflicting dimensions are rejected**: passing `width` or `height` alongside
  `fill={true}` (either directly or via global attributes) raises
  `ArgumentError`.

## Customize candidate widths

These are the defaults in `config/config.exs`:

```elixir
config :phx_image, :image_component,
  optimize_path: "/images/optimize",
  device_sizes: [640, 750, 828, 1080, 1200, 1920, 2048, 3840],
  image_sizes: [16, 32, 48, 64, 96, 128, 256, 384],
  allowed_hosts: []
```

Use positive pixel widths within the Plug and deployment limits. Keep the
list short enough that common layouts reuse the same cached variants.
If you change `optimize_path`, mount the Plug at the new path too.

## Restrict variants on a route

Set Plug allowlists to limit the variants a route accepts:

```elixir
get "/images/optimize", PhoenixImage.Plug,
  origin: "http://localhost:4000",
  allowed_widths: [640, 1200],
  allowed_heights: [800],
  allowed_qualities: [80],
  allowed_formats: [:webp],
  allowed_fits: [:fit, :crop]
```

For example, pair this route with `device_sizes: [640, 1200]` for the flexible
layout above. The width list must cover both the fallback `src` width and the
widths the component puts in `srcset`. Because `PhoenixImage.Plug` checks the
requested `w` verbatim against `:allowed_widths`, any clamped width emitted
when `intrinsic_width` (or `intrinsic_height`) caps a candidate (for example,
`640` clamped to `500` or `200`) must also be allowlisted or the route will
return `403`. The fallback also requests `h=800`; `srcset` candidates omit `h`
for `fit="fit"` (and `fill={true}`), while `fit="crop"` with fixed dimensions
includes derived `h` values that must also be in `:allowed_heights`.

Omitting `q` (or leaving it blank) uses quality 80. Omitting `f` uses WebP;
omitting `fit` uses `fit`. Blank `f` and `fit` are invalid. Include these
defaults in the route's allowlists if your URLs rely on them. An omitted
allowlist does not restrict that parameter. A valid request outside the route's
allowlists gets a `403` before the source is fetched.
