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

## Documentation

Keep setup in the README, contracts and specs beside public functions, and
longer explanations in `guides/`. Register new guides in `mix.exs`. Use
doctests for deterministic examples and integration tests for image requests.
Check `doc/index.html` locally. GitLab Pages tracks the default branch;
HexDocs tracks published releases.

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
branches, merge requests and tags. A protected `vMAJOR.MINOR.PATCH` tag
matching `mix.exs` publishes both to Hex after checks pass.

One-time GitLab setup:

1. Protect `v*` tags and restrict tag creation to release maintainers.
2. Add `HEX_API_KEY` as a masked, hidden, protected CI/CD variable, ideally
   scoped to the `hex` environment. Give the key only `api:read` and
   `publish:phx_image` permissions and set an expiration.

After merging the version bump, run this on the up-to-date default branch:

```sh
mix release.publish --no-publish
```

This runs checks and pushes the release tag. `--no-publish` leaves publishing
to CI. If [staged publishing](https://hex.pm/docs/publish#staged-publishing)
is enabled, approve the staged release in Hex after the publish job succeeds.
