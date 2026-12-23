# Contributing

Use the versions in `mise.toml` with `mise install` and an activated shell,
or prefix Mix commands with `mise exec --`.

```sh
mix deps.get
MIX_ENV=test mix compile --warnings-as-errors
mix precommit
MIX_ENV=test mix compile --no-optional-deps --warnings-as-errors
mix docs --warnings-as-errors
```

`mix precommit` checks formatting, runs ExUnit (including doctests) and runs
Dialyzer. Use local fixtures or Bandit for HTTP tests. See the [demo](demo/README.md)
for browser testing.

## Pull requests

When updating a PR branch, fetch and rebase it onto the latest tip of its
base branch (`main` for standalone PRs, or the parent branch for stacked
PRs). Do not merge the base branch into the PR branch. If the branch is
already published, coordinate with anyone sharing it and push the rebased
branch with `--force-with-lease` against the remote tip you verified.

## Compatibility

GitHub Actions compiles and runs the test suite with the checked-in lockfile on
Elixir 1.17.3 / OTP 27.3.4.21 and Elixir 1.20.4 / OTP 29.1.2. On the minimum
toolchain, `minimum_consumer` resolves dependencies in a fresh Mix project,
compiles, and starts `:phx_image`. The current toolchain also runs `latest_deps`,
which unlocks dependencies before resolving, compiling, and testing. The cache
keys include the CI image tag, which pins both Elixir and OTP.

The consumer floor is Elixir 1.17 because Image and Color require it. OTP 27
provides the Erlang `:json` module those dependencies expect; on older OTP
versions, the default dependency resolution can compile but fail at startup
because `json_polyfill` was not installed.

Use Vix's prebuilt binaries for the same codec coverage as CI. With a custom
libvips build, the suite needs JPEG, PNG, and WebP loaders and savers, plus
AVIF encoding through libheif with an AV1 encoder. The Plug format test and
`test/phoenix_image/image_regression_test.exs` exercise all four output encoders
(`webp`, `avif`, `jpg`, `png`). When an encoder is unavailable locally (for
example, AVIF without libheif/AV1), the regression test prints a codec-dependent
skip notice and verifies the `:encoder_unavailable` / HTTP 500 error path
instead.

### Test fixtures

Synthetic image regression fixtures live in `test/fixtures/images/` and are
generated locally with `mix run scripts/generate_test_fixtures.exs` (using
`Image`/libvips and minimal binary header manipulation, with no external assets):

- `exif_orientation_6.jpg`, `exif_orientation_3.jpg` — synthetic 40×20 split
  red/blue JPEGs with a minimal little-endian EXIF APP1 Orientation tag
  (`6` for 90° CW, `3` for 180°).
- `alpha_half.png`, `alpha_half.webp` — synthetic 40×20 RGBA images with an
  opaque left half and fully transparent right half.
- `wide_aspect.png` (400×4), `tall_aspect.png` (4×400) — extreme 100:1 / 1:100
  aspect-ratio inputs.
- `truncated.png`, `truncated.jpg`, `truncated.webp` — valid source images
  truncated at half their byte length.
- `malformed_header.bin` — non-image garbage bytes.
- `malformed_png_bitdepth.png` — PNG with an invalid IHDR bit depth (`0`).

Regenerate these fixtures with `mix run scripts/generate_test_fixtures.exs` if
fixture coverage changes.

## Documentation

Keep setup in the README, contracts and specs beside public functions, and
longer explanations in `guides/`. Register new guides in `mix.exs`. Use
doctests for deterministic examples and integration tests for image requests.
Check `doc/index.html` locally. [GitHub Pages](https://clschnei.github.io/phoenix_image/)
tracks successful CI runs on `main`; HexDocs tracks published releases.
If a Pages deployment fails and its artifact has expired, rerun all jobs
from the original Actions run to rebuild the artifact.

Record user-visible changes under Unreleased in `CHANGELOG.md`. Before
tagging, update the version in `mix.exs`, installation snippet, release notes
and any unreleased feature labels. Check the generated source links against
the release tag.

## Resource workload

```sh
mix test --only resource_workload test/resource_workload_test.exs
```

CI runs this separately on a 2-vCPU, 8 GiB Linux runner with a 32 MiB
retained-input limit and 130 MiB processing budget. It checks all three input
formats, queue demand and reservation bounds and prints samples and peaks.
Unsupported platforms exercise the one-job fallback.

To check detection in a cgroup v2 container limited to one CPU and 1 GiB,
run the command with `EXPECTED_CPU_CAPACITY=1 MAX_HEADROOM_MIB=1024`.
These variables assert limits; they don't set them. Repeat with representative
images under deployment quotas before tuning.

## Releasing

CI checks the package and docs with `mix hex.publish --dry-run --yes` on
pull requests, pushes to `main`, and tags. For a branch without a pull
request, run **CI** manually from the Actions tab. A protected
`vMAJOR.MINOR.PATCH` tag on `main` matching `mix.exs` publishes both to Hex
after checks pass. CI then creates a GitHub Release from the matching
`CHANGELOG.md` section.

One-time GitHub setup:

1. Apply tag rulesets to `v*` tags: restrict creation to release maintainers
   and block updates and deletion.
2. Restrict the `hex` environment to `v*` tags and add `HEX_API_KEY` as an
   environment secret. Give the key only `api:read` and `publish:phx_image`
   permissions and set an expiration.
3. Select GitHub Actions as the Pages source and restrict the `github-pages`
   environment to `main`.

After merging the version bump, run this on the up-to-date default branch:

```sh
mix release.publish --no-publish
```

This runs checks and pushes the release tag. `--no-publish` leaves publishing
to CI. If [staged publishing](https://hex.pm/docs/publish#staged-publishing)
is enabled, approve the staged release in Hex after the publish job succeeds.
Check the publish log for docs upload errors even if the job succeeds. If the
package was published but its docs upload failed, check out the release tag
and run `mix hex.publish docs` to publish just the docs.
