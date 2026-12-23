# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Fixed

- Promoting a release now also moves the `latest` tag to the validated GPU image. 0.13.0's switch to digest promotion stopped updating it, so `latest` stayed on 0.12.0 until it was moved by hand.

## [0.13.0] - 2026-12-23

### Changed

- `.github/workflows/release-candidate.yml` now runs the full `tests/ci-suites.sh` smoke-test suite on the CPU candidate before pushing it, replacing the old release workflow's single ephemeral-cache container test, closing the gap between PR checks and release builds (which can re-resolve dependencies when cached layers are unavailable) and dumping container logs on failure. `.github/workflows/docker-publish.yml` only verifies and promotes the approved immutable digests; it does not rebuild or retest them.
- Smoke tests now execute `hf --version` and `ty --version` as both `root` and `runpod` (rather than only checking `uv tool list`) and verify that the running marimo binary reports the requested `MARIMO_VERSION` and resolves overrides from `$UV_CACHE_DIR` instead of the prewarmed cache.
- `huggingface_hub` and `ty` are now installed using a throwaway `UV_CACHE_DIR` removed in the same `RUN` layer, keeping them out of the prewarmed `/home/runpod/.cache/uv` cache seeded onto workspace volumes on first boot (~57 MB / 465 fewer entries copied on seed, ~84 MB smaller unpacked image).
- Moved the standalone CLI and `marimo-pair` installs in the Dockerfile below the Python, `uv` tool, and `marimo` prewarm layers, ordered by update frequency, so Renovate bumps to standalone CLIs reuse cached Python and marimo layers.
- Added `--retry 3 --retry-delay 2 --connect-timeout 30` to Dockerfile `curl` downloads so transient upstream errors do not fail image builds.
- `tests/test-gpu.sh` now runs the `ctypes` CUDA checks (`libcuda.so.1`, `libcudart`, `cuInit`, `cuDeviceGetCount`) headlessly via `uv run --offline --script` as `runpod` on every run instead of skipping them when no notebook is open; the live sandbox-venv checks still run as extra coverage when a notebook kernel is active.
- Release publishing (`.github/workflows/docker-publish.yml`) now promotes explicitly approved, immutable candidate digests built once by `.github/workflows/release-candidate.yml` (`rc-<sha7>-run<id>-{cpu,gpu}`) via `scripts/promote-image.sh` instead of rebuilding on tag push. Both CPU and GPU digests are verified (existence, git tag commit, version label, and variant) before any public tag is updated, so the GPU image users pull is byte-for-byte identical to the digest validated on a live Runpod GPU pod and a candidate rerun cannot silently substitute another build. `scripts/release.sh` now verifies that the bare and `-gpu` version tags resolve to the same digest and accepts `--gpu-digest` (rejecting `--gpu-digest` with `--skip-image-check`).
- Extracted uv cache seeding from `start_marimo.sh` into `/usr/local/lib/runpod-marimo/seed_uv_cache.sh`, serialized concurrent seeders with `flock`, and added unit and container smoke tests covering cache upgrades (including legacy non-timestamp-preserving caches), mixed-version volumes, concurrent seeders, and interrupted-seed recovery.
- Clarified in the READMEs that PEP 723 inline metadata makes notebooks portable across machines with `uv` rather than guaranteeing identical execution across different Python, OS, or CUDA environments.
- Updated opencode to v2.6.7.
- Updated pi to v1.11.0.

### Fixed

- Renovate's Ubuntu base-image constraint now uses the exact valid version `24.04` instead of the unsupported `<26.04` range, restoring dependency-update PRs while continuing to keep the CPU and GPU variants on the same Ubuntu release.
- Non-interactive direct SSH sessions (`ssh root@<pod> <cmd>`) now inherit `PATH` (including `/home/runpod/.local/bin`), `UV`, and `UV_PYTHON_INSTALL_DIR` via `/etc/environment`, so `hf`, `ty`, and `uv`'s installed Python work without a login or interactive shell.
- Setting `MARIMO_VERSION` to an empty string (for example from a blank Runpod template environment variable) now defaults to the image's prewarmed version and boots offline instead of failing startup with an opaque `uvx` PEP 508 error.
- Removing an SSH key from `PUBLIC_KEY` now revokes it across restarts when `/root/.ssh` persists. Template-managed keys are written atomically to `/root/.ssh/authorized_keys.runpod` (configured via `/etc/ssh/sshd_config.d/50-runpod-marimo.conf`) and removed when `PUBLIC_KEY` is unset, while manually installed keys in `/root/.ssh/authorized_keys` remain untouched. Pods upgraded from 0.12.0 or earlier with a persistent `/root/.ssh` should prune any previously appended `PUBLIC_KEY` entries from `/root/.ssh/authorized_keys` once.
- Upgrading the image against a persistent `UV_CACHE_DIR` now atomically replaces older cached `simple-v*` PyPI index snapshots when the image's prewarmed snapshot is newer (and performs a one-time refresh when upgrading from a legacy pre-v2 cache whose boot-time mtimes were not preserved), serialized across concurrent seeders via `flock`, so offline notebook sandboxes can resolve the upgraded marimo version instead of failing against a stale cached index.
- Smoke tests (`tests/common.sh`) now store temporary token comparisons and `marimo-pair` probe outputs inside a private `0700` `mktemp -d` directory (`/tmp/runpod-marimo-smoke.*`) under `umask 077` and clean them up on exit instead of leaving world-readable `/tmp/tok-*` files behind on live pods.
- `tests/run-remote.sh` now unpacks and runs inside a unique remote `mktemp -d` directory and removes only that directory on exit while preserving the test suite's exit status, instead of deleting a fixed `/tmp/tests` path.

## [0.12.0] - 2026-12-21

### Changed

- Updated the GPU variant's CUDA base image to 13.0.3 (major version), matching Runpod's CUDA 13 host requirement. The GPU variant now requires an NVIDIA driver supporting CUDA 13.0 (Linux driver >= 580), or a 535/550/565/570/575-series driver via CUDA forward compatibility; on any other driver, including the 560 series that 12.9.2 accepted, the container refuses to start with `unsatisfied condition: cuda>=13.0`. The base stays on CUDA 13.0 rather than the newest 13.x because each minor raises that floor, and CUDA 13.0 is the oldest version the fleet now runs. Notebooks whose PEP 723 dependencies ship their own CUDA libraries (such as PyTorch or JAX wheels) are unaffected. A notebook that uses the image's CUDA runtime instead, by loading `libcudart.so.12` directly or through an extension linked against it, no longer finds it: the image now provides `libcudart.so.13`, so such a notebook must declare its own CUDA 12 runtime (for example `nvidia-cuda-runtime-cu12`) or move to CUDA 13.
- Updated marimo to 0.26.1. marimo 0.26 refuses an editor WebSocket whose origin is not the server's own, and through Runpod's proxy it never is, so the editor loaded but its kernel never connected. On Runpod, startup now passes the pod's proxy URL (`https://<pod-id>-2971.proxy.runpod.net`) to `--allow-origins`; other origins are still refused, and the token is still required.
- Updated uv to 0.14.0.
- Updated huggingface_hub to 2.8.0.
- Updated ty to 1.5.0 (major version).
- Updated GitHub CLI to v2.108.0.
- Updated DuckDB CLI to v2.0.1.
- Updated runpodctl to v3.2.0.
- Updated Node.js to v26.15.1.
- Updated pi to v1.10.0.
- Updated opencode to v2.6.6.
- Updated marimo-pair to v0.1.0.

## [0.11.0] - 2026-11-14

### Security

- The image no longer ships SSH host private keys. Every image through 0.10.2 carried the host keys openssh-server generated at build time, so all pods running the same public tag shared them, and anyone could pull the image and impersonate a pod's SSH server. Keys are now generated at startup when `PUBLIC_KEY` is set and no key exists yet. They live in the container filesystem, so they survive a restart of the same container but are regenerated whenever the container is recreated; on Runpod that includes every pod stop/start, because the Container Disk is reset. Each regeneration makes SSH clients that saved the previous key report that the host key changed, so expect that warning after every such start, not just once after upgrading.
- The marimo access token no longer appears on `jq`'s command line while startup URL-encodes it for the proxy link in the pod logs; it reaches `jq` on stdin, so it is never visible in `ps` or `/proc/<pid>/cmdline`.

### Added

- `gh`, DuckDB and `runpodctl` now ship their upstream LICENSE under `/usr/share/licenses/<tool>/`, as the image is published publicly; the DuckDB and `runpodctl` licenses are pinned, checksum-verified downloads from the same tag as the tool. The smoke tests now execute all three (`--version`) as both `root` and `runpod` instead of only checking they are on `PATH`.
- `tests/ci-suites.sh <image>` runs CI's whole smoke-test job against a local image. It adds suites for SSH (`PUBLIC_KEY` with two keys, then a real `ssh` login), the `/pre_start.sh` and `/post_start.sh` hooks, `MARIMO_WORKSPACE` path validation, a `MARIMO_VERSION` override, and a clean `docker stop`. Every suite now also checks that a notebook sandbox declaring only marimo cannot import `huggingface_hub`, `pandas`, `polars`, `torch`, `matplotlib` or `scipy`, or see a uv tool environment.
- `README.md` documents the `/pre_start.sh` and `/post_start.sh` startup hooks, `PUBLIC_KEY` SSH setup, and the `MARIMO_VERSION` override, which the image already supported but never described: when each step runs, as which user, and whether a failure aborts startup.
- An MIT `LICENSE` file. The repository previously stated no license, so the Dockerfile and scripts had no explicit terms for reuse.

### Removed

- The `MARIMO_DISABLE_AUTH` opt-out. Token authentication is now always on, because Runpod's web proxy authenticates nothing and an unauthenticated marimo editor gives anyone with the pod's proxy URL arbitrary code execution. A pod that sets `MARIMO_DISABLE_AUTH` to anything other than `false` (the old documented default, still present in existing templates) now stops at startup with an error rather than silently ignoring it; unset it, and set `MARIMO_TOKEN_PASSWORD` for a fixed password.

### Changed

- Version `ARG`s in the Dockerfile are declared just before their first use instead of at the top, so a marimo, Python, `huggingface_hub` or `ty` bump no longer invalidates the apt and tool-download layers before it. Faster rebuilds; image contents are unchanged.
- The token file is now created as the `runpod` user instead of by root with `install -o runpod`, so startup no longer needs `CAP_CHOWN` to enable auth. CI's denied-chown suites now run with auth on; a new suite checks that `MARIMO_DISABLE_AUTH=true` refuses to start and that `MARIMO_DISABLE_AUTH=false` boots normally.
- The release workflow now pushes the CPU image it smoke-tested, built in the same job on the same builder, instead of an independent rebuild on another runner that could pick up different upstream packages. The GPU image is built and pushed only after the CPU job passes.
- GitHub Actions in every workflow are pinned to full commit SHAs (with the tag in a comment) instead of movable version tags, so a retagged or compromised action cannot change what runs, including in the job that can push images. Renovate keeps the pins current.
- CI runs on a pull request now cancel any earlier run for the same PR, cache-warm runs on `main` cancel superseded ones, and release runs queue rather than cancel so a release never publishes only some variant tags. Every job now has a timeout, so a hung build fails instead of holding a runner for six hours.
- Updated uv to 0.13.8.
- Updated ty to 0.0.104.
- Updated GitHub CLI to v2.104.0.
- Updated runpodctl to v3.1.1.
- Updated Node.js to v26.13.1.
- Updated pi to v1.5.2.
- Updated opencode to v2.3.0.

### Fixed

- A pull request whose checksums CI repaired now shows check results on its head commit. The repair commit is pushed with `[skip ci]`, so it used to carry no checks and needed a manual empty commit to retrigger CI; the run that pushed it now posts its lint, build and smoke-test results on that commit as statuses.
- `scripts/sync-checksums.sh --base` now exits with an error before downloading anything when the ref is not a commit containing a Dockerfile. A mistyped or unfetched ref used to disable the tag-mutation interlock silently and exit 0.
- `scripts/sync-checksums.sh` now prints `error: no download URL in Dockerfile referencing ...` when a pinned version has no matching download URL, instead of exiting 1 with no message.
- `hf` and `ty` now work in every shell, including `docker exec` and other non-login shells, because `/home/runpod/.local/bin` is on the container `PATH`. Interactive non-login shells (the Runpod web terminal, SSH, `docker exec -it`) now also load the pod environment, so `UV_CACHE_DIR`, `HF_HOME` and forwarded pod env vars point where marimo's do instead of to uv's and Hugging Face's defaults. A non-interactive `bash -c` still gets only the container environment.
- Orphaned processes are now reaped. `tini` runs as PID 1 (the start script re-execs itself under it), so processes left behind by terminals and coding agents no longer accumulate as zombies; before, PID 1 was `su`, which never reaps them. `docker stop` still reaches marimo through `tini`.
- `README.md` told users to log in to Hugging Face with `huggingface-cli login`; the bundled huggingface_hub 2.x CLI is `hf`, so it now says `hf auth login`.

## [0.10.2] - 2026-11-05

### Fixed

- GPU pods whose volume denies ownership changes and creates directories with root's umask (Runpod's NFS-backed pod volumes, e.g. CA-MTL-1) start again (#115). 0.10.1 stopped them with `UV_CACHE_DIR '/workspace/.cache/uv' is not writable by the runpod user` on every boot, because the cache directories startup created were `root:root 0755`. When `chown` is denied on a directory startup just created, it now makes the directory world-writable (`1777`, sticky like `/tmp`) and warns. Pre-existing directories are still left alone, and the writability probes still run.

## [0.10.1] - 2026-11-05

### Changed

- CI's smoke-test step now prints the container's exit code, OOM-kill flag and last 100 log lines when a suite fails, so a suite that dies with its container (exit 137) shows why marimo stopped instead of only the exit code.

### Fixed

- marimo starts without network again when `MARIMO_VERSION` is the image's prewarmed version. The #50 launch from the prewarmed cache still let `uvx` revalidate its cached PyPI index responses, which go stale minutes after the image build, so with no network (or unreachable PyPI) the launch failed with a DNS error and the container exited. Startup now checks that the prewarmed cache resolves offline and, if so, launches `uvx --offline`; otherwise it launches as before.
- Notebook sandboxes on fresh persistent volumes now reuse the image's prewarmed marimo packages instead of downloading them again, avoiding slow kernel startup and network timeout failures (#116). Startup seeds the volume cache once per image marimo and uv version, placing each entry atomically so an interrupted boot or another pod sharing the cache never sees a partial one; existing entries are never replaced, and notebook dependency isolation is unchanged (a cache makes nothing importable).
- `README-cpu.md` now states that CPU pods have no Volume Disk, so without a Network Volume at `/workspace` every pod stop wipes notebooks and their `uv` and Hugging Face caches (which also consume Container Disk space) (#114). It previously said only that `/workspace` persists "when a volume is attached", without saying that a Network Volume is the only kind a CPU pod can attach. `README.md` gains a "CPU pods and Network Volumes" section with the details.
- Pods with volumes that deny ownership changes now start on the first boot when their workspace and cache directories are writable by `runpod` (#115). Failed ownership changes warn and defer to the permission probes, so unusable directories fail immediately with a clear error instead of causing repeated restarts as each cache directory is created.

## [0.10.0] - 2026-11-05

### Added

- The [pi](https://pi.dev) (v1.5.0) and [opencode](https://opencode.ai) (v2.2.5) coding-agent CLIs ship preinstalled, both MIT-licensed with their upstream LICENSE files under `/usr/share/licenses/`. Each is the project's standalone Linux x64 release build, pinned and checksum-verified like every other download in the image; the npm route was not viable because the `nodejs` apt package is Node 18 without npm while pi's package requires Node 22.19+, and both projects publish Bun-compiled binaries that need no Node at all. pi's binary loads themes, assets and a wasm module from beside itself, so its tree lives at `/opt/pi` behind a launcher at `/usr/local/bin/pi` (the same shape as pi's own installer); opencode is a single binary at `/usr/local/bin/opencode`. Both agents scan `~/.agents/skills`, so they discover the bundled marimo-pair skill without configuration. Nothing Python-importable is added. Neither release tarball carries a LICENSE, so each is fetched from the same pinned tag as a second checksum-verified download; `scripts/sync-checksums.sh` now understands a `<TOOL>_LICENSE_SHA256` ARG that shares the tool's `<TOOL>_VERSION`, and both projects are covered by the Renovate rule that explains the checksum-repair job.
- Smoke tests execute `pi --version` and `opencode --version` as both `root` and `runpod`, assert the launcher and runtime assets are in place, and check that both LICENSE files shipped.
- Smoke tests now assert the process tree marimo's shutdown path depends on: PID 1 is `su`, marimo's parent is `uv`, and no shell sits anywhere in marimo's ancestry (see the signal-forwarding fix below), and cover Node.js: `node` is the `/usr/local/bin` binary, runs as both users, is version 20 or newer, ships its LICENSE, and neither `npm` nor `npx` is present.
- `scripts/check-readme-length.sh`, run by CI's `lint` job, fails the build if `README-gpu.md` or `README-cpu.md` exceeds the 5000-character cap on Runpod's pod-template description field. Nothing in the image build reads those files, so an over-length README previously surfaced only when someone tried to publish the template. The check measures bytes rather than characters because a UTF-8 byte count is never below the character count, making it the conservative bound for text that uses em dashes freely.

### Changed

- The pod-template READMEs (`README-gpu.md`, `README-cpu.md`) now link to the issue tracker for bug reports and feature requests alongside the repository link (#42). To keep the GPU README under the 5000-character cap, the host-requirements sentence and the `MARIMO_DISABLE_AUTH` description were reworded more tersely; no facts were dropped.
- Condensed the pod-template READMEs (`README-gpu.md`, `README-cpu.md`) to fit Runpod's 5000-character template-description limit (GPU 7544 -> 4896, CPU 6805 -> 4502). No facts were dropped: sections were tightened, the GPU-package note folded into the reproducibility section, the shared-volume `HF_HOME` caveat reduced to one sentence, and a link to the repository README added for the full documentation. `README.md` keeps the long-form text. Tightened again to make room for the pi/opencode entries (GPU now 4978 bytes); the "bring your own agent CLI" wording is gone since two now ship in the image.
- Node.js now comes from the upstream release tarball (v26.13.0, the current LTS) instead of Ubuntu's `nodejs` package, which is Node 18 — end-of-life since April 2025 and no longer receiving security fixes. Node was never explained in the image and three comments described what it was *not* used for; it is in fact load-bearing: marimo's language-server bridge (`marimo/_lsp/index.cjs`) is JavaScript, every LSP backend marimo offers (ty, pylsp, basedpyright, pyrefly, Copilot) is launched as `node index.cjs`, and marimo refuses to start the LSP without `node` on PATH, so the ty LSP enabled in `marimo.toml` depends on it. Only the `node` binary is installed — no npm, npx or headers — pinned and checksum-verified like every other download, with the tarball's LICENSE under `/usr/share/licenses/node`. The binary links `libatomic.so.1`, which the Ubuntu base does not ship, so `libatomic1` joins the apt package list. Renovate tracks it through the `node-version` datasource.
- The Dockerfile and `README.md` now state plainly what the `runpod` user is and is not. marimo runs as `runpod`, but passwordless `sudo apt-get` is root-equivalent (maintainer scripts run as root, and `apt-get -o APT::Update::Pre-Invoke=<cmd>` runs any command as root in one line), so every notebook cell can become root at will. That matches the access the image already grants — it sets no `USER`, so the console, SSH and `docker exec` are root shells on a single-tenant pod — and the separate user is kept for unprivileged defaults (non-root file ownership, predictable per-user caches, a mistake in a cell cannot take out `/usr`). The previous comment described this as a scoped tradeoff; it is not a security boundary and the docs no longer imply one. The pod-template READMEs carry a one-sentence version.
- The smoke-test harness no longer `eval`s its checks. `check` now runs its command directly with argv, and small predicate helpers (`not`, `eq`, `has_substr`, `output_has`, `glob_exists`, `wait_for_health`, `version_major_ge`, `as_runpod`) replace quoted shell fragments. Interpolated values — paths, PIDs, the resolved token — arrive as arguments and can no longer be re-parsed as shell syntax, which removes the class of bug the suite had been defending against case by case (`printf %q` on paths, program output routed through files, tokens compared with `cmp` because the eval would mangle metacharacters). The same checks are asserted; only their mechanics changed.
- Renovate's checksum-repair note is now attached by datasource (`github-releases`, `github-tags`, `node-version`) instead of a hand-maintained `matchDepNames` list, which had already drifted — marimo-pair was missing from it. `scripts/sync-checksums.sh` discovers pinned downloads the same way, so the two cannot disagree.
- `.dockerignore` now excludes everything the Dockerfile does not `COPY`: `.github/`, `tests/`, `scripts/`, `.claude/`, every Markdown file, `.hadolint.yaml` and `renovate.json`. Only `start_marimo.sh` and `marimo.toml` enter the image, so the rest only inflated the build context.
- Updated marimo to 0.25.2.
- Updated Python to 3.13.18.
- Updated uv to 0.13.7.
- Updated huggingface_hub to 2.4.0 (major version).
- Updated ty to 0.0.98.
- Updated GitHub CLI to v2.103.3.
- Updated DuckDB CLI to v2.0.0 (major version). DuckDB 2.0 publishes the Linux CLI as `duckdb-cli-linux-amd64.tar.gz` instead of `duckdb_cli-linux-amd64.zip`, so the install step now extracts a tarball.
- Updated runpodctl to v3.0.1 (major version).

### Fixed

- The first boot on a fresh network volume no longer downloads marimo from PyPI (#50). The image prewarms marimo into `/home/runpod/.cache/uv`, but `UV_CACHE_DIR` defaults to the volume, so `uvx` missed the prewarmed environment and re-fetched marimo and its dependencies into the empty volume cache: one to two minutes on a healthy pod, and a crash loop on a pod without network access. The launcher now passes `uvx --cache-dir /home/runpod/.cache/uv`, which applies only to that invocation — uv does not rewrite `UV_CACHE_DIR` for the child — so marimo starts from the prewarmed environment while notebook sandboxes keep using the volume cache. Nothing is copied into the volume. A runtime `MARIMO_VERSION` override still downloads once into `UV_CACHE_DIR`, since the image holds only the build-time version. CI now runs the smoke suite against an empty default cache with `--network none`.
- A pod stop now reaches marimo. The start script execs `su -l runpod -c "cd … && uvx …"`, so `su` is PID 1 and forwards SIGTERM to its child — but that child was the `-c` shell, and a non-interactive bash receiving SIGTERM exits without forwarding it, orphaning marimo until Docker's SIGKILL deadline and skipping marimo's own shutdown (kernel teardown, autosave). The inner command now `exec`s `uvx`. uv itself does not exec the tool — its runner spawns marimo and waits — but it forwards SIGTERM to the child for exactly this PID-1 case, so the tree is `su(1) → uv → marimo` with every link forwarding and the shell, the one link that did not, removed.
- `README-gpu.md` stated the host driver requirement for CUDA 12.5 (driver >= 555), which was stale since the base image moved to CUDA 12.9.2. The requirement is now quoted from the base image's `NVIDIA_REQUIRE_CUDA`: a driver supporting CUDA 12.9 (Linux driver >= 575), or a 535/550/560/565/570-series driver through CUDA forward compatibility. `README.md` now carries the same statement.
- Renovate PRs for checksum-pinned tools (GitHub CLI, DuckDB, runpodctl) no longer freeze at the version they were opened with. CI's `checksums` job pushes a `github-actions[bot]` commit to each such branch to repair the `_SHA256` pin, and Renovate treated that unrecognised author as a human edit: it posted an "Edited/Blocked Notification" and stopped rebasing the PR onto newer releases, which is how the gh CLI and runpodctl PRs from July sat on stale versions until they were superseded by hand in 0.9.0. `gitIgnoredAuthors` in `renovate.json` now names that bot address, so Renovate keeps updating those PRs in place and the checksum job re-runs against each new version.

## [0.9.0] - 2026-09-22

### Added

- The [marimo-pair](https://github.com/marimo-team/marimo-pair) agent skill (v0.0.20, Apache-2.0) ships preinstalled, so a coding agent brought into the pod can drive the live notebook kernel instead of editing the `.py` file behind the running kernel's back. The payload lives at `/opt/agent-skills/marimo-pair` and is symlinked into `~/.claude/skills/` and `~/.agents/skills/` for **both** `root` and `runpod` — this image sets no `USER`, so `docker exec` and SSH give a root shell while marimo runs as `runpod`, and linking only one of them would leave the skill undiscoverable for half of the shells users actually get. Upstream's `npx skills add` install is not usable at build time (the `nodejs` apt package ships no npm/npx), so the tarball is pinned and checksum-verified like every other download in the image. Nothing Python-importable is added; the skill is markdown plus bash over the already-present `curl` and `jq`.

### Changed

- The resolved marimo access token is now exported as `MARIMO_TOKEN` into login shells (via `/etc/profile.d`) **and** interactive shells (via a `.bashrc` hook for both `root` and `runpod`), so marimo-pair and any other agent tooling can authenticate against `:2971` without setup. The `.bashrc` hook reads the token file at shell start rather than baking in a value, so it cannot go stale across a pod restart. Both paths are needed: the Runpod SSH proxy and `docker exec` exec bash directly without a login shell, so `/etc/profile.d` alone would have left the token unset in the shell users actually get — the same gap that made the MOTD removed in 0.6.0 never appear. A non-interactive `docker exec bash -c` sources neither startup file; the READMEs document reading the token file directly there. When `MARIMO_DISABLE_AUTH=true`, the token file is now removed at startup, so a pod that previously ran with auth cannot leave one behind for the hook to export. Previously the token reached only `--token-password-file`; the READMEs said it was not forwarded into shell environments, and that is no longer true. This does not widen who can read the token: both identities that get a shell (`root`, and `runpod` via marimo) could already read `/home/runpod/.config/marimo/token`, and the token is printed to the pod logs. An inbound `MARIMO_TOKEN` pod env var is now excluded from generic env forwarding so it cannot leave a stale token exported under `MARIMO_DISABLE_AUTH=true` or shadow the resolved value.
- Updated marimo to 0.24.2.
- Updated Python to 3.13.15.
- Updated uv to 0.12.17.
- Updated huggingface_hub to 1.32.0.
- Updated ty to 0.0.83.
- Updated GitHub CLI to v2.101.0.
- Updated runpodctl to v2.14.0.
- Updated `hadolint/hadolint-action` to 3.5.0, and rewrote the container `HEALTHCHECK` in JSON (exec) notation. The hadolint 2.15.1 that action ships flags the shell form as `DL3025`, and CI lints at `failure-threshold: info`. The probe still needs a shell for its `||`, so one is named explicitly; behaviour is unchanged apart from running under `/bin/sh` instead of the bash named by `SHELL`, which no part of the one-line probe depends on.
- The MCP smoke tests now assert the symbols marimo imports under mcp 2.x — `mcp.client.streamable_http.streamable_http_client`, `mcp.server.MCPServer`, and `mcp.Client` — in place of the mcp 1.x symbols (`streamablehttp_client`, `mcp.server.fastmcp.FastMCP`) that release removed.

### Fixed

- Overriding `MARIMO_VERSION` to marimo 0.24.1 or newer no longer kills the pod. The `uvx --with 'mcp<2'` cap added in 0.8.1 became unsatisfiable once marimo's `[mcp]` extra moved to `mcp>=2.0.0,<3` in 0.24.1, so the launcher's resolve failed and marimo never bound :2971. The cap is removed; marimo now supplies the upper bound that was missing when 0.8.1 had to add one ([marimo#10371](https://github.com/marimo-team/marimo/issues/10371)). Overriding `MARIMO_VERSION` *down* to a 0.23.x release now resolves mcp 2.x against a marimo that predates it, which leaves MCP unavailable exactly as it did before 0.8.1 — no static cap can serve both sides of marimo's API break.

## [0.8.1] - 2026-07-28

### Fixed

- Marimo's MCP integration no longer breaks on new pods. marimo's `[mcp]` extra declares an unbounded `mcp>=1.0.0`, and mcp 2.0.0 (released 2026-07-28) removed both symbols marimo 0.23.15 imports at runtime — `streamablehttp_client`, renamed with its deprecated alias dropped, and the `mcp.server.fastmcp` module, deleted outright. Pods resolving the marimo tool env after that release logged `Failed to connect to MCP server marimo ... cannot import name 'streamablehttp_client'` and came up with MCP unavailable. The launcher now caps the resolve with `uvx --with 'mcp<2'`; the cap can be dropped once marimo supports mcp 2.x ([marimo#10371](https://github.com/marimo-team/marimo/issues/10371)).
  Pinning `MARIMO_VERSION` did not prevent this: `uvx` re-resolves marimo's dependency closure against PyPI whenever the tool env is not already cached, which is every first boot on a pod whose `UV_CACHE_DIR` lives on a fresh network volume. The image pins marimo, not its transitive dependencies.
- Smoke tests now assert that both `mcp` symbols marimo imports are importable from the running marimo tool env. Neither the health probe nor the process checks caught this break: marimo starts normally and serves `/health`, and the failure appears only as an ImportError when the MCP client connects.

## [0.8.0] - 2026-07-28

### Security

- Marimo's token authentication is now **enabled by default**. The previous default (`--no-token`) rested on the assumption that Runpod's web proxy authenticates requests; it does not — anyone with the pod's proxy URL (`https://<pod-id>-2971.proxy.runpod.net`) could reach the marimo editor, which is arbitrary code execution. The password is resolved in order: `MARIMO_TOKEN_PASSWORD` if set, else `JUPYTER_PASSWORD` (Runpod auto-generates it for templates that declare it; its value is not shown in the console, but it stays stable across pod stop/start), else a random token generated at startup. The startup logs print a ready-to-use proxy access URL (`https://<pod-id>-2971.proxy.runpod.net/?access_token=...`), and the resolved token is stored at `/home/runpod/.config/marimo/token`. Pods that relied on the old unauthenticated default can restore it with `MARIMO_DISABLE_AUTH=true`.
- The token is now handed to marimo via `--token-password-file` instead of a `--token-password` command-line flag, so it no longer appears in `ps` output or `/proc/<pid>/cmdline`.

### Added

- `MARIMO_DISABLE_AUTH` environment variable: set to `true` to launch marimo with `--no-token` (the pre-0.8 default). Startup logs a warning when it is used.
- Lint gate in CI: `shellcheck` over every shell script and `hadolint` over the Dockerfile now run on each pull request.
- CI smoke tests now run once per authentication mode (generated token, explicit `MARIMO_TOKEN_PASSWORD` precedence, `JUPYTER_PASSWORD` fallback, and `MARIMO_DISABLE_AUTH=true`), and the suite verifies the auth boundary end-to-end: the API must reject unauthenticated requests and accept the resolved token.
- Pre-release checklist in `AGENTS.md` requiring the GPU variant — which CI cannot smoke-test but which bare version tags resolve to — to pass `tests/run-remote.sh <pod> gpu` against a live pod, and the marimo UI to be verified through the real Runpod proxy, before a release tag is cut.

### Changed

- Updated uv to 0.12.0.
- Release builds now start from a warm layer cache. A new `cache-warm` workflow builds both variants on pushes to `main` that touch image-relevant files, because GitHub's cache isolation hides PR-scoped caches from tag-triggered runs — the release workflow's existing `cache-from` lines had never actually hit, and the `validate` job (which had none) now restores the same cache.
- Container `HEALTHCHECK` now probes marimo's auth-exempt `/health` endpoint instead of `/`, and its `--start-period` is raised from 120s to 600s to match the observed first-boot warmup on an empty persistent cache (>6 minutes on a shared host under load, per the retry deadline the smoke tests already used).

### Fixed

- Docs-only pull requests can no longer hang forever on required status checks. The CI workflow's `paths-ignore` meant its checks were never created for such PRs — which branch protection parks at "Expected" indefinitely if they are required. The filter now lives at the job level: the checksums job classifies the PR's changed files, and the build and smoke-test jobs skip themselves, reporting a "skipped" conclusion that branch protection accepts.
- Pods whose `PUBLIC_KEY` contains multiple newline-separated keys no longer silently drop keys. The idempotency check treated the whole variable as one grep pattern set, so if *any* one key was already in `authorized_keys`, none of the remaining new keys were appended; keys are now deduplicated and appended individually.

## [0.7.0] - 2026-07-28

### Added

- CI now repairs the pinned `_SHA256` ARGs that dependency bumps leave stale. Renovate updates a tool's `_VERSION` ARG but has no way to recompute the checksum beside it — its regex manager only extracts dependency metadata, and `postUpgradeTasks` is self-hosted only — so every gh, DuckDB, and runpodctl bump used to arrive red and sit until someone recomputed the hash by hand. The `checksums` job recomputes it from the PR's version and commits the fix to the branch. Checksum pinning keeps its value because the hash is still computed once and committed, so later rebuilds remain locked to the bytes reviewed on the PR. The job deliberately refuses to auto-update a pin whose version did not change since the base branch: that means the bytes behind an already-released tag moved, which is a supply-chain event to investigate rather than a missed bump.

### Changed

- Updated marimo to 0.23.15.
- Updated Python to 3.13.14.
- Updated uv to 0.11.33.
- Updated huggingface_hub to 1.25.1.
- Updated ty to 0.0.64.
- Updated GitHub CLI to v2.96.0.
- Updated runpodctl to v2.7.2.
- Updated DuckDB to v1.5.5.
- Updated the GPU variant's CUDA base image to 12.9.2.

## [0.6.0] - 2026-05-06

### Added

- `MARIMO_TOKEN_PASSWORD` environment variable re-introduced.
  Set it to require a password before the marimo UI is accessible.
  This feature was removed in 0.5.1 because marimo's login redirect used the raw `Host` header, which Runpod's proxy sets to an internal overlay address, making the redirect URL unreachable in browsers.
  Both upstream issues are now fixed in marimo 0.23.5 ([#9249](https://github.com/marimo-team/marimo/issues/9249), [#9250](https://github.com/marimo-team/marimo/issues/9250)).
- CPU smoke tests now run in CI on every pull request and before every image publish, so a broken startup script can no longer be merged or released undetected.
- `UV_CACHE_DIR` and `HF_HOME`, when set explicitly as pod env vars, are now validated against system paths with the same logic already applied to `MARIMO_WORKSPACE` and `MARIMO_CACHE_DIR`.

### Changed

- Updated marimo to 0.23.5.
- Updated uv to 0.11.11.
- Updated huggingface_hub to 1.14.0.
- Updated ty to 0.0.34.
- Updated runpodctl to v2.2.0.
- GitHub CLI (`gh`) is now installed from a pinned release tarball with checksum verification (v2.92.0), consistent with how duckdb and runpodctl are installed. Previously it was pulled from GitHub's apt repository without a pinned version, so rebuilding the same image tag could silently pick up a newer `gh`.
- `start_marimo.sh` now uses `set -Eeuo pipefail` instead of `set -u`, so unexpected failures exit immediately rather than continuing in a partially-initialized state.

## [0.5.4] - 2026-04-20

### Fixed

- Files uploaded through marimo's web UI now land in `$MARIMO_WORKSPACE` (default `/workspace`) instead of `/home/runpod`. The launcher used `su -l runpod` to start marimo, which drops cwd into runpod's home; marimo's `--sandbox <path>` arg only sets the file-browser root, so uploads and notebook-relative paths were resolving against cwd and silently landing in ephemeral container state. The launcher now `cd`'s into the workspace before exec'ing marimo.
- Smoke test suite (`tests/common.sh`) no longer reports false-negative failures on healthy 0.5.3 pods. The `UV_CACHE_DIR` / `HF_HOME` checks read `/proc/$MARIMO_PID/environ` as root, which returns EPERM because Runpod containers do not grant `CAP_SYS_PTRACE`; the read is now performed as the `runpod` user (the process owner), matching how `/proc/$MARIMO_PID/cwd` is already read. The health-endpoint probe on `:2971` was a single-shot curl that raced the first-boot sandbox warmup on a freshly attached network volume (0.5.3's persistent `UV_CACHE_DIR=/workspace/.cache/uv` re-downloads marimo's deps into the empty volume cache before marimo binds the port); it now retries for up to ~10 minutes (first boot on a shared host under load has been observed to exceed 6 minutes).

## [0.5.3] - 2026-04-17

### Changed

- `MARIMO_WORKSPACE` now defaults to `/workspace` unconditionally instead of `/home/runpod/workspace`, matching the Runpod convention used by `runpod/base` and other official templates. When a network volume is attached to the pod, it's mounted at `/workspace`, so notebooks persist across pod stop/start by default. When no volume is attached, `/workspace` is a regular container directory (still ephemeral, but at a path users recognize). Users with scripts that hardcode the old path can set `MARIMO_WORKSPACE=/home/runpod/workspace` to restore the previous behavior.
- `uv`'s sandbox cache (`UV_CACHE_DIR`) and the Hugging Face hub cache (`HF_HOME`) now default to `$MARIMO_WORKSPACE/.cache/uv` and `$MARIMO_WORKSPACE/.cache/huggingface`, so downloaded notebook dependencies and model files persist on the network volume alongside the notebooks. Previously both caches were pinned to ephemeral container paths under `/home/runpod/.cache`, which meant every pod rebuild re-downloaded every notebook's deps from scratch. **First-boot cost:** the image's prewarmed `uvx marimo[mcp,lsp]` cache lives at `/home/runpod/.cache/uv`, so when a volume is attached, the first launch of marimo on that pod re-fetches the marimo install itself plus any per-notebook deps; subsequent boots on the same volume reuse them. Set `MARIMO_CACHE_DIR=/home/runpod/.cache` to keep caches ephemeral and avoid that first-boot cost entirely.

### Added

- `MARIMO_CACHE_DIR` environment variable as a single knob to relocate both the uv and Hugging Face caches (e.g., `MARIMO_CACHE_DIR=/home/runpod/.cache` to keep caches on ephemeral container storage even when a network volume is attached). `UV_CACHE_DIR` and `HF_HOME` can still be set individually to override either cache alone.

### Fixed

- New notebooks created through marimo's file browser now land on the network volume by default when one is attached, so they survive pod stop/start. Previously the workspace was hardcoded to `/home/runpod/workspace` (ephemeral container state), silently dropping notebooks whenever the pod was rebuilt.

### Removed

- `/home/runpod/workspace` is no longer pre-created in the image. The workspace directory is created at runtime by `start_marimo.sh` and tracks `$MARIMO_WORKSPACE` (default `/workspace`). Pods that relied on the old path can set `MARIMO_WORKSPACE=/home/runpod/workspace`.

## [0.5.2] - 2026-04-17

### Removed

- `MARIMO_TOKEN_PASSWORD` environment variable and the associated `--token-password` launch mode.
  Marimo builds its login-redirect `Location` header from the incoming request's `Host`, which Runpod's web proxy sets to an internal overlay address (e.g., `100.65.x.x:60830`) that browsers cannot reach.
  Pods launched with the variable set got stuck at "Initializing..." in the Runpod console because the proxy probe on `/` received a 303 to an unreachable URL.
  Marimo's `--proxy` flag does not affect redirect URL construction (and crashes at startup when passed a full URL).
  Access control reverts to Runpod's proxy gating; users who want a password layer can SSH in and port-forward 2971 locally.

### Fixed

- GPU and CPU pods launched with `MARIMO_TOKEN_PASSWORD` set no longer fail to become reachable through Runpod's web proxy.
  The feature was removed (see above); without it, marimo returns 200 on `/` and the proxy marks the port Ready.

## [0.5.1] - 2026-04-17

### Added

- `tests/run-remote.sh <ssh-target> [cpu|gpu]` helper for running the smoke-test suite against a live pod. Works around Runpod's SSH proxy rejecting `scp` and inline command exec by shipping `tests/` as a base64 tarball through a PTY.

### Changed

- GPU variant now builds on `nvidia/cuda:12.5.1-runtime-ubuntu24.04` (down from `13.2.0`). Runpod's fleet driver distribution meant 0.5.0's CUDA 13.2 baseline was supported by essentially 0% of hosts; 12.5.1 covers ~82% of the fleet while keeping the Ubuntu 24.04 OS baseline (NVIDIA does not publish `12.4` runtime images on Ubuntu 24.04). Notebooks that need a newer CUDA runtime pull it in via their PEP 723 headers and are unaffected.
- Renovate is pinned to the CUDA 12.x series (`allowedVersions: <13`) for `nvidia/cuda` updates, so future bumps to CUDA 13.x require an explicit fleet-coverage check before merging.
- GPU variant now removes the orphaned `/cuda-keyring_1.1-1_all.deb` installer left behind by the upstream `nvidia/cuda` base image.
- marimo's uvx tool environment is now pre-populated at build time, eliminating the ~1-2 minute first-boot wait while uvx downloaded and installed `marimo[mcp,lsp]`. The cache key is the exact spec string, so users who override `MARIMO_VERSION` at runtime still pay the install cost once for their version.
- `HEALTHCHECK --start-period` raised from 60s to 120s for extra headroom on slow cold starts.

### Fixed

- GPU pods on hosts with CUDA driver < 13.2 failed to start with `nvidia-container-cli: requirement error: unsatisfied condition: cuda>=13.2`. The CUDA base downgrade above restores compatibility with the overwhelming majority of Runpod's fleet.

### Removed

- ASCII-art MOTD and its `/etc/profile.d/motd.sh` hook. The Runpod SSH proxy execs bash directly into the container without going through `sshd` / PAM and without a login shell, so neither `pam_motd` nor `/etc/profile.d/*.sh` ever ran — the banner was never actually shown on the primary login path.

## [0.5.0] - 2026-04-17

### Added

- `MARIMO_TOKEN_PASSWORD` environment variable to require a password prompt before accessing the marimo server.
  When set, the image launches marimo with `--token-password` instead of the default `--no-token`; the value is excluded from env forwarding so it does not appear in SSH or notebook shells.
- ASCII-art MOTD shown on login, with grey separator lines and purple banner text (SSH via `pam_motd`; Runpod web terminal and other non-SSH login shells via `/etc/profile.d/motd.sh`).
- Smoke test scripts (`tests/test-cpu.sh`, `tests/test-gpu.sh`, `tests/common.sh`) for validating a running pod end-to-end (marimo reachable, sandbox isolation, env forwarding, CUDA availability on GPU). Run manually against a live pod; not executed in CI.
- Variant-specific pod-template READMEs (`README-gpu.md`, `README-cpu.md`) tailored for Runpod's pod template page.

### Changed

- GPU variant is now built on `nvidia/cuda:13.2.0-runtime-ubuntu24.04` (up from the `12.x` series). This advances the CUDA major version baked into the image; notebooks that pin a specific CUDA toolkit in their PEP 723 header are unaffected.
- Renovate is pinned to the Python 3.13 series (`>=3.13 <3.14`) for `PYTHON_VERSION` updates, so the image stays on 3.13 until a deliberate major bump.

## [0.4.0] - 2026-04-16

### Added

- `PYTHON_VERSION` build arg selects the CPython version that `uv` installs into the image (Renovate-tracked).
- `UV_VERSION` build arg pins the `uv` binary copied from `ghcr.io/astral-sh/uv` (Renovate-tracked).

### Changed

- GPU variant now builds on `nvidia/cuda:*-runtime-ubuntu24.04` instead of `runpod/base`, dropping roughly 4 GB from the image.
- CPU variant now builds on `ubuntu:24.04` instead of `runpod/base`, dropping roughly 670 MB from the image.
- Python is now installed and managed by `uv` rather than inherited from the base image; no system `python3` is present.
- `uv` is now copied from the official `ghcr.io/astral-sh/uv` image at a pinned version rather than inherited from `runpod/base`.
- Pod startup no longer delegates to the base image's `/start.sh`.
  SSH setup (via `PUBLIC_KEY`) and the `/pre_start.sh` / `/post_start.sh` user hooks are now handled directly in `start_marimo.sh`.

### Fixed

- Startup no longer has a 2-second race window between the backgrounded `/start.sh` and marimo launch; services are set up synchronously before marimo starts.
- A pod with `JUPYTER_PASSWORD` set will no longer silently start Jupyter on port 8888; this image is marimo-only.

## [0.3.1] - 2026-04-16

### Added

- Renovate configuration for automated dependency update PRs covering PyPI packages (marimo, huggingface_hub, ty), GitHub release binaries (DuckDB, runpodctl), and GitHub Actions

### Fixed

- Environment variables set by users when configuring a pod are now visible to the marimo notebook session.
  Previously, `su -l` discarded the container's environment when switching to the `runpod` user, making user-specified env vars invisible to notebooks.

## [0.3.0] - 2026-04-15

### Added

- CPU variant of the Docker image (`-cpu` tag suffix) using `runpod/base:1.0.3-ubuntu2404`
- CI now builds and validates both GPU and CPU variants

## [0.2.0] - 2026-04-15

### Added

- Marimo is now launched with `--sandbox`, which runs each notebook in an isolated `uv` environment built from its [PEP 723](https://peps.python.org/pep-0723/) inline script metadata, ensuring every notebook is fully reproducible
- `ty` is now used as the LSP backend for in-editor type checking, powered by Astral's type checker
- DuckDB CLI (`duckdb`) is now included as a system tool for querying files from the terminal
- SHA256 checksum verification for DuckDB and runpodctl binary downloads
- CI workflow that validates the Docker build on pull requests

### Changed

- Marimo, huggingface_hub, and ty are now pinned to explicit versions (`0.23.1`, `1.10.2`, `0.0.31`) for deterministic, reproducible builds
- `runpod` user sudo access is now scoped to `apt-get` and `apt` instead of unrestricted `NOPASSWD:ALL`

## [0.1.1] - 2026-04-15

### Added

- OCI image labels (`title`, `description`, `authors`) for registry discoverability and local build metadata
- `EXPOSE 2971` to document the marimo port
- `HEALTHCHECK` that polls marimo's HTTP endpoint to surface container health to orchestrators
- README documenting the image, its intentional package choices, and included tools

### Changed

- Marimo is now launched with `marimo[mcp,lsp]` instead of `marimo[recommended,mcp,lsp]`.
  The `recommended` extra bundles a large data science stack (polars, pandas, matplotlib, etc.) that users can import without declaring as dependencies, silently breaking notebook reproducibility.
  Users are expected to install packages explicitly via marimo's package manager so they are recorded in each notebook's header using [PEP 723](https://peps.python.org/pep-0723/) inline script metadata.
- Startup script simplified by removing the AVX2/polars-lts-cpu workaround, which was only required due to `marimo[recommended]`

## [0.1.0] - 2026-04-15

Initial release.
