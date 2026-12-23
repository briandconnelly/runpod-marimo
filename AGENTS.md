# Runpod Marimo Templates

## Project purpose

This repo produces Docker images that run [marimo](https://marimo.io) as a notebook server on Runpod GPU and CPU pods.
A single Dockerfile produces both variants: the `VARIANT` build argument (`gpu` or `cpu`) selects a `base-gpu` (`nvidia/cuda:${CUDA_BASE_TAG}`) or `base-cpu` (`ubuntu:${UBUNTU_BASE_TAG}`) stage.
It is used internally by Runpod's team and published publicly as a general-purpose Runpod template, so changes are visible to external users.

## Core design principle: reproducibility

Every decision in this image should serve the goal of making notebooks fully reproducible.
Marimo runs with `--sandbox` so each notebook executes in an isolated `uv` environment built from its inline [PEP 723](https://peps.python.org/pep-0723/) script metadata.

**No domain packages should ever be pre-installed** (pandas, polars, torch, scipy, etc.).
Pre-installing packages lets users write imports that work in the pod but have no record in the notebook, silently breaking reproducibility.
This applies even when a package seems universally useful — users install what they need through marimo's package manager, which writes it into the notebook header.

The boundary is "nothing may become importable from a notebook's sandbox."
Standalone CLIs and isolated `uv tool install`s (huggingface_hub, ty) are allowed because a notebook cannot import them.
Never add a Python package to marimo's `uvx` environment beyond `marimo[mcp,lsp]`, and keep that requirement set identical between the Dockerfile prewarm and `start_marimo.sh`, or first boot stops being a cache hit.

## Security stance

Token authentication stays on by default; Runpod's web proxy authenticates nothing, and a notebook server is arbitrary code execution.
The resolved token never goes on a command line (it travels via `--token-password-file`).
The `runpod` user is hygiene, not a security boundary: its `sudo apt-get` grant is root-equivalent, and the pod is single-tenant.
Do not describe it as a sandbox.

## Adding a pinned tool

Every downloaded binary follows one pattern; `scripts/sync-checksums.sh` and Renovate both depend on it:

- A `# renovate: datasource=… depName=…` comment directly above `ARG <TOOL>_VERSION=…`.
- A sibling `ARG <TOOL>_SHA256=…` verified with `sha256sum -c` in the same `RUN`. Put any placeholder value in it; CI computes the real one.
  This holds only when the matching `_VERSION` differs from `main`. A new `_SHA256` pin (a new `<TOOL>_LICENSE_SHA256`, say) for a tool whose `_VERSION` is unchanged from `main` is refused by the `--base` interlock, in CI and locally, because a placeholder looks the same as upstream mutating a released tag. Compute it once with `scripts/sync-checksums.sh` (no `--base`), confirm `git diff` touches only the new ARG line, then confirm `scripts/sync-checksums.sh --check --base origin/main` exits 0.
- The tool's LICENSE under `/usr/share/licenses/<tool>/`. If the release tarball has none, fetch it from the same tag as a second pinned download named `<TOOL>_LICENSE_SHA256`.
- Smoke checks in `tests/common.sh` that execute the binary (`--version`) as both `root` and `runpod`.

Do not bump by hand the pins that `renovate.json` constrains: Python stays on 3.13.x, and `nvidia/cuda` stays on 13.0.x until fleet driver coverage for a newer minor is checked.

## Pod-template READMEs

`README-gpu.md` and `README-cpu.md` are pasted into Runpod's pod-template description field, which is capped at **5000 characters**.
Keep both under it — after editing either one, run:

```sh
scripts/check-readme-length.sh
```

CI's `lint` job runs the same check on every pull request.
It measures bytes rather than characters, which is the conservative bound: a UTF-8 byte count is never below the character count.
`README.md` is the long-form documentation and has no limit; when trimming a variant README, move the detail there (or confirm it is already there) and link to the repository rather than deleting it.
The script prints each file's remaining budget; read it before adding text to either README, and offset any addition that would exceed it with a cut.

## Releases

Releases are published by promoting explicitly approved, immutable candidate digests built once by `.github/workflows/release-candidate.yml` (via `.github/workflows/docker-publish.yml`, `workflow_dispatch`), never by rebuilding on release.
Agents never push tags or trigger release workflows.

A release is a `chore(release): X.Y.Z` pull request that moves `[Unreleased]` into a dated section, backfills version lines that Renovate PRs skipped, and refreshes the tag examples in `README.md`, `README-gpu.md`, and `README-cpu.md`.

### Pre-release checklist

CI only smoke-tests the CPU variant (GitHub has no GPU runners), yet bare version tags resolve to the GPU variant — so the GPU image must be validated manually against a live pod before every release:

1. After merging `chore(release): X.Y.Z` to `main`, run the **Build Release Candidate** workflow (`.github/workflows/release-candidate.yml`) on `main` with `version=X.Y.Z`. It builds and smoke-tests the CPU candidate, builds the GPU candidate, pushes both under run-unique `rc-<sha7>-run<id>-{cpu,gpu}` tags, and prints both immutable digests.
2. Launch a Runpod GPU pod from the printed GPU candidate digest (`ghcr.io/briandconnelly/runpod-marimo@sha256:...`).
3. Confirm in the Runpod console that the pod's port 2971 reaches **Ready** and the marimo UI is reachable through the web proxy with the resolved access token. (Token auth once broke the proxy's readiness probe — see the 0.5.2 changelog entry — so this must be re-verified through the real proxy, not just with local curl.)
4. Open and run a notebook in the browser (to verify the live WebSocket/kernel path through the proxy), then run `tests/run-remote.sh <ssh-target> gpu`. The headless sandbox-isolation and ctypes CUDA probes run automatically even without an open notebook; for a pre-release run, also confirm that the live sandbox-venv checks (`Sandbox isolation` and `live sandbox:` CUDA checks) ran rather than skipping, and read the printed summary for zero failures.
5. Tag that same commit `vX.Y.Z` and push the tag, then promote the exact validated CPU and GPU digests via `gh workflow run docker-publish.yml -f tag=vX.Y.Z -f cpu_digest=<cpu-digest> -f gpu_digest=<gpu-digest>` (which verifies both digests before updating any public tag).
6. Run `scripts/release.sh --gpu-digest <gpu-digest> X.Y.Z` to verify the promoted tags match the validated GPU digest and publish the GitHub release.
7. Update the `runpod-marimo-gpu` and `runpod-marimo-cpu` Runpod pod templates: set each image to the new `X.Y.Z-gpu` or `X.Y.Z-cpu` tag, and paste `README-gpu.md` or `README-cpu.md` from the release tag into its README field. The Runpod MCP server's `update-template` tool sets the image but has no README field, so paste the READMEs in the console.

## Validation

No local Docker build is required for pull-request work; report the actual CI result, or say it is pending.
CI builds both variants and smoke-tests only the CPU image. Most suites use ephemeral caches, and CI also covers an offline cold boot on an empty default persistent cache, persistent-cache upgrades and interrupted-seed recovery, and denied-chown cache volumes; it still does not cover GPU, the Runpod proxy, or a real Runpod network volume.
Docs-only PRs (`*.md`, `.gitignore`, `.claude/`, `renovate.json`) skip the build entirely; a green check there says nothing about the image.
The `main` ruleset does not require status checks, so CI reports but does not block.

Cheap checks to run before pushing:

```sh
shellcheck -x -P SCRIPTDIR start_marimo.sh seed_uv_cache.sh scripts/*.sh tests/*.sh
hadolint Dockerfile
```

`tests/ci-suites.sh <image>` is the local equivalent of CI's smoke-test job: build the CPU image (`docker build --build-arg VARIANT=cpu -t runpod-marimo:smoke-test .`), then run it against that tag.
It covers every startup branch CI does (token sources, caches and volumes, path validation, hooks, SSH, version override, clean stop), and exits non-zero on any failure.

When validating the GPU image on a live pod before a release, also confirm that PID 1 is tini (`ps -o comm= -p 1`). Runpod can start containers with Docker's `--init`, which shows PID 1 as `docker-init`; that is tini when `/proc/1/exe --version` prints `tini version`.

Do not hand-edit the `_SHA256` ARGs in the Dockerfile when bumping a tool's version.
Change the `_VERSION` ARG only; CI's `checksums` job recomputes the hash and commits it to the branch.
Run `scripts/sync-checksums.sh --base origin/main` locally if you want the same fix before pushing; `--base` is the tag-mutation interlock, so always pass it when rewriting pins.
If that job fails rather than fixing the pin, do not paste in the hash it printed — it refuses to auto-update a checksum whose version did not change, which means upstream altered an already-released tag.

On same-repository PRs, CI pushes a `chore: sync pinned download checksums` commit to the branch, so run `git pull --rebase` before pushing again.
Fork PRs only get a check, not a repair.

## Git workflow

Always work on a feature branch.
Never push directly to `main`.

## Commits

Use [Conventional Commits](https://www.conventionalcommits.org/).
Common types: `feat`, `fix`, `chore`, `ci`, `docs`, `refactor`.

## Changelog

Follow [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) strictly.
Bug fixes go in `Fixed` only; do not put fixes in `Changed`.
Every PR with a user-visible change (image contents, startup behavior, CI behavior, READMEs) adds an entry under `[Unreleased]` in the same PR; Renovate's own PRs do not, and the release PR backfills them.
Version bumps are one `Changed` line each (`Updated <tool> to <version>.`, with "(major version)" where it applies).
Entries describe user-visible behavior and explain why.
