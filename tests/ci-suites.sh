#!/usr/bin/env bash
# Run every CI smoke-test suite against a local image.
#
#     tests/ci-suites.sh runpod-marimo:smoke-test
#
# This is CI's smoke-test job, runnable on any machine with Docker. Each
# suite starts a container with different startup inputs and runs
# tests/test-cpu.sh inside it; the refusal suites assert that startup stops
# with the documented error. Exits non-zero if any check fails.

set -u

if [[ $# -ne 1 ]]; then
    echo "usage: $0 <image>" >&2
    exit 2
fi
IMAGE=$1

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

TMP=$(mktemp -d)
SSH_VOL="marimo-ci-ssh-$$"
CACHE_VOL="marimo-ci-cache-$$"
trap 'docker rm -f marimo-ci >/dev/null 2>&1; docker volume rm -f "$SSH_VOL" "$CACHE_VOL" >/dev/null 2>&1; rm -rf -- "$TMP"' EXIT

group()    { if [[ -n "${GITHUB_ACTIONS:-}" ]]; then echo "::group::$*"; else section "$*"; fi; }
endgroup() { if [[ -n "${GITHUB_ACTIONS:-}" ]]; then echo "::endgroup::"; fi; }

# run_suite_raw NAME DOCKER-RUN-ARGS... — start a container, run the
# in-container suite, then the host-side checks the EXPECT_* variables ask
# for. run_suite adds the ephemeral-cache override most suites use.
run_suite_raw() {
    local name="$1"; shift
    group "smoke: $name"
    docker rm -f marimo-ci >/dev/null 2>&1
    docker run -d --name marimo-ci "$@" \
        -v "$SCRIPT_DIR:/tests:ro" \
        "$IMAGE" >/dev/null
    # A suite that dies with the container (exit 137) otherwise
    # leaves no trace of why marimo stopped.
    docker exec marimo-ci bash /tests/test-cpu.sh || {
        docker inspect --format 'container: running={{.State.Running}} exit={{.State.ExitCode}} oomkilled={{.State.OOMKilled}}' marimo-ci
        echo "--- docker logs marimo-ci ---"; docker logs marimo-ci 2>&1 | tail -n 100
        exit 1
    }
    check "smoke test leaves no scratch, token, or probe files in /tmp" \
        docker exec marimo-ci bash -c '! compgen -G "/tmp/runpod-marimo-smoke.*" >/dev/null && ! compgen -G "/tmp/tok-*" >/dev/null && ! compgen -G "/tmp/marimo-pair-probe*" >/dev/null'
    docker logs marimo-ci > "$TMP/suite.log" 2>&1
    if [[ "${EXPECT_CHOWN_WARNINGS:-false}" == true ]]; then
        for dir in /workspace /workspace/.cache /workspace/.cache/uv /workspace/.cache/huggingface; do
            check "denied chown warns for $dir" \
                grep -qF "Warning: could not chown '$dir' to runpod;" "$TMP/suite.log"
        done
    fi
    if [[ "${EXPECT_CHMOD_FALLBACK:-false}" == true ]]; then
        for dir in /workspace/.cache /workspace/.cache/uv /workspace/.cache/huggingface; do
            check "denied chown falls back to chmod for $dir" \
                grep -qF "Warning: could not chown '$dir' to runpod; made it world-writable (mode 1777) instead." "$TMP/suite.log"
            check "$dir is mode 1777" eq "$(docker exec marimo-ci stat -c %a "$dir")" 1777
        done
    fi
    if [[ -n "${EXPECT_LOG_LINE:-}" ]]; then
        check "logs contain line: $EXPECT_LOG_LINE" grep -qxF -- "$EXPECT_LOG_LINE" "$TMP/suite.log"
    fi
    if [[ -n "${EXPECT_LOG_TEXT:-}" ]]; then
        check "logs contain: $EXPECT_LOG_TEXT" grep -qF -- "$EXPECT_LOG_TEXT" "$TMP/suite.log"
    fi
    if [[ -n "${EXPECT_EXEC:-}" ]]; then
        check "docker exec: $EXPECT_EXEC" docker exec marimo-ci bash -c "$EXPECT_EXEC"
    fi
    if [[ "${EXPECT_CLEAN_STOP:-false}" == true ]]; then
        # SIGTERM must reach marimo through PID 1. 137 means Docker gave up
        # waiting and sent SIGKILL.
        docker stop -t 30 marimo-ci >/dev/null
        check "container stops without SIGKILL" \
            not eq "$(docker inspect -f '{{.State.ExitCode}}' marimo-ci)" 137
    fi
    docker rm -f marimo-ci >/dev/null
    endgroup
}
run_suite() {
    local name="$1"; shift
    run_suite_raw "$name" -e MARIMO_CACHE_DIR=/home/runpod/.cache "$@"
}

# exit_code_within SECONDS — print the marimo-ci container's exit code once
#   it has stopped, or nothing if it is still running at the deadline.
#   Polls `docker inspect` rather than wrapping `docker wait` in GNU
#   `timeout`, which stock macOS does not ship.
exit_code_within() {
    local deadline=$(( $(date +%s) + $1 ))
    while [[ $(date +%s) -lt $deadline ]]; do
        if [[ "$(docker inspect -f '{{.State.Running}}' marimo-ci 2>/dev/null)" == false ]]; then
            docker inspect -f '{{.State.ExitCode}}' marimo-ci
            return 0
        fi
        sleep 1
    done
}

# expect_refusal NAME EXPECTED-TEXT DOCKER-RUN-ARGS... — startup must exit 1
# and log EXPECTED-TEXT.
expect_refusal() {
    local name="$1" text="$2"; shift 2
    group "refusal: $name"
    docker rm -f marimo-ci >/dev/null 2>&1
    docker run -d --name marimo-ci "$@" "$IMAGE" >/dev/null
    check "$name: exits 1" eq "$(exit_code_within 60)" 1
    docker logs marimo-ci > "$TMP/refusal.log" 2>&1
    check "$name: reports why" grep -qF -- "$text" "$TMP/refusal.log"
    docker rm -f marimo-ci >/dev/null
    endgroup
}

# ── Token resolution ─────────────────────────────────────────────────────────
# One suite run per auth mode: the smoke tests assert different things
# depending on MARIMO_TOKEN_PASSWORD / JUPYTER_PASSWORD, so each branch of
# the startup script's token resolution gets exercised against a real
# container. The default suite also checks that a stop reaches marimo.
EXPECT_CLEAN_STOP=true run_suite "default (generated token)"
# Also pins the URL-encoded proxy link printed to the pod logs.
EXPECT_LOG_LINE='Access marimo at: https://testpod-2971.proxy.runpod.net/?access_token=sp3c%21al%20ch%40rs%26%3F' \
    run_suite "explicit password wins over JUPYTER_PASSWORD" \
    -e 'MARIMO_TOKEN_PASSWORD=sp3c!al ch@rs&?' -e JUPYTER_PASSWORD=from-jupyter \
    -e RUNPOD_POD_ID=testpod
run_suite "JUPYTER_PASSWORD fallback" -e JUPYTER_PASSWORD=from-jupyter
# An inbound MARIMO_TOKEN must never survive into the shell
# environment, where it would shadow the resolved token.
run_suite "inbound MARIMO_TOKEN does not shadow the resolved one" \
    -e MARIMO_TOKEN=poisoned-inbound-value
# Existing templates still carry the old documented default
# MARIMO_DISABLE_AUTH=false; it must boot normally with auth on.
run_suite "legacy MARIMO_DISABLE_AUTH=false keeps auth on" \
    -e MARIMO_DISABLE_AUTH=false
# Running without a token is not possible: the removed opt-out
# must stop the pod rather than start marimo unauthenticated.
expect_refusal "MARIMO_DISABLE_AUTH=true" "Error: MARIMO_DISABLE_AUTH is no longer supported" \
    -e MARIMO_DISABLE_AUTH=true -e MARIMO_CACHE_DIR=/home/runpod/.cache

# ── Caches and volumes ───────────────────────────────────────────────────────
# #50: the default cache root is <workspace>/.cache, so an empty
# /workspace stands in for a freshly attached network volume. With
# no network at all, marimo must still start from the image's
# prewarmed cache. #116: the suite also requires a seed marker and
# builds a notebook sandbox offline from the persistent cache.
# #155: the prewarmed image cache must exclude huggingface_hub and ty
# (checked here on a fresh container rather than in common.sh, because a
# live pod with MARIMO_CACHE_DIR=/home/runpod/.cache can legitimately
# cache those packages for a notebook), while both tools still execute.
EXPECT_EXEC='! compgen -G "/home/runpod/.cache/uv/wheels-v*/pypi/huggingface-hub" >/dev/null && ! compgen -G "/home/runpod/.cache/uv/wheels-v*/pypi/ty" >/dev/null && su -l runpod -c "hf --version && ty --version"' \
    run_suite_raw "first boot on an empty persistent cache, no network" \
    --network none
# Unit tests for seed_uv_cache.sh: upgrade from an older simple-v* snapshot,
# preservation of a newer snapshot when an older image shares the volume, and
# recovery from an interrupted seed with an abandoned staging directory.
group "unit: seed_uv_cache.sh"
check "seed_uv_cache.sh upgrade and recovery unit tests" \
    docker run --rm --network none --entrypoint "" \
        -v "$SCRIPT_DIR:/tests:ro" \
        "$IMAGE" bash /tests/test-seed-uv-cache.sh
endgroup
# Simulate upgrading an image onto a persistent volume that already holds a
# legacy seed marker (no .runpod-marimo-seed-format-v2), an abandoned staging
# dir (>60m old), and a stale simple-v*/pypi/marimo.rkyv whose mtime is LATER
# than the new image's build time (as produced by the legacy non-timestamp-
# preserving seeder): startup must refresh the simple index and still build a
# notebook sandbox offline.
docker volume rm -f "$CACHE_VOL" >/dev/null 2>&1
docker volume create "$CACHE_VOL" >/dev/null
docker run --rm --network none --entrypoint "" -v "$CACHE_VOL:/workspace" "$IMAGE" bash -c '
    set -euo pipefail
    simple_bucket=$(basename -- "$(ls -d /home/runpod/.cache/uv/simple-v* | head -n 1)")
    mkdir -p "/workspace/.cache/uv/${simple_bucket}/pypi" \
             "/workspace/.cache/uv/.runpod-marimo-seed.abandoned"
    touch -d "tomorrow" "/workspace/.cache/uv/${simple_bucket}/pypi/marimo.rkyv"
    touch -d "2 hours ago" "/workspace/.cache/uv/.runpod-marimo-seed.abandoned"
    touch -d "tomorrow" "/workspace/.cache/uv/.runpod-marimo-seeded-0.0.0-uv0.0.0"
    chown -R runpod:runpod /workspace
'
EXPECT_EXEC='test -f /workspace/.cache/uv/.runpod-marimo-seed-format-v2 && test ! -e /workspace/.cache/uv/.runpod-marimo-seed.abandoned && ! compgen -G "/workspace/.cache/uv/.runpod-marimo-seed.*" >/dev/null' \
    run_suite_raw "persistent cache upgrade refreshes stale legacy simple-v* offline" \
    --network none -v "$CACHE_VOL:/workspace"
docker volume rm -f "$CACHE_VOL" >/dev/null 2>&1
# #115: dropping CHOWN produces real EPERM errors. umask 000
# leaves new root-owned dirs usable by runpod. Supplementary
# runpod membership lets root install the root:runpod env file
# without CHOWN; the token file is created as runpod, so auth
# stays on.
EXPECT_CHOWN_WARNINGS=true run_suite_raw "denied chown, writable caches" \
    --cap-drop CHOWN --group-add runpod --tmpfs /workspace:mode=1777 \
    --entrypoint /tests/start-no-chown.sh
# With the normal umask, new directories come out root-owned 0755,
# as on Runpod's NFS pod volumes. Startup must chmod them 1777 so
# marimo still starts on the first boot.
EXPECT_CHOWN_WARNINGS=true EXPECT_CHMOD_FALLBACK=true \
    run_suite_raw "denied chown, umask 022 (NFS-like) caches" \
    --cap-drop CHOWN --group-add runpod --tmpfs /workspace:mode=1777 \
    --entrypoint /tests/start-no-chown.sh -e TEST_UMASK=022
# A pre-existing cache directory runpod cannot write is left alone,
# so it must reach the probe's clear error on the first boot rather
# than dying at the chown, which is what made each restart create
# one more directory.
expect_refusal "unwritable cache" \
    "Error: UV_CACHE_DIR '/workspace/.cache/uv' is not writable by the runpod user." \
    --cap-drop CHOWN --tmpfs /workspace:mode=1777 --entrypoint /tests/start-no-chown.sh \
    -e TEST_UMASK=022 -e TEST_PRECREATE_UNWRITABLE=/workspace/.cache/uv \
    -v "$SCRIPT_DIR:/tests:ro"
check "unwritable cache: chown denial is not itself fatal" \
    not grep -qF "Error: failed to chown" "$TMP/refusal.log"

# ── Path validation ──────────────────────────────────────────────────────────
expect_refusal "MARIMO_WORKSPACE under /etc" "refuses to take ownership" \
    -e MARIMO_WORKSPACE=/etc/foo -e MARIMO_CACHE_DIR=/home/runpod/.cache
expect_refusal "relative MARIMO_WORKSPACE" "must be a non-empty absolute path" \
    -e MARIMO_WORKSPACE=relative/path -e MARIMO_CACHE_DIR=/home/runpod/.cache
run_suite "MARIMO_WORKSPACE=/data/notebooks" -e MARIMO_WORKSPACE=/data/notebooks

# ── Startup hooks ────────────────────────────────────────────────────────────
printf '#!/bin/bash\ntouch /tmp/pre-start-ran\n' > "$TMP/pre_ok.sh"
printf '#!/bin/bash\nexit 1\n' > "$TMP/fail.sh"
chmod 755 "$TMP"/*.sh
EXPECT_LOG_TEXT="Warning: /post_start.sh failed" EXPECT_EXEC="test -f /tmp/pre-start-ran" \
    run_suite "pre_start runs; failing post_start only warns" \
    -v "$TMP/pre_ok.sh:/pre_start.sh:ro" -v "$TMP/fail.sh:/post_start.sh:ro"
expect_refusal "failing pre_start" "Error: /pre_start.sh failed; aborting startup." \
    -v "$TMP/fail.sh:/pre_start.sh:ro" -e MARIMO_CACHE_DIR=/home/runpod/.cache

# ── SSH ──────────────────────────────────────────────────────────────────────
# Exercise multi-key setup, deduplication, key removal across restarts with a
# persistent /root/.ssh, and preservation of manually added authorized_keys.
ssh-keygen -q -t ed25519 -N '' -f "$TMP/id_a"
ssh-keygen -q -t ed25519 -N '' -f "$TMP/id_b"
ssh-keygen -q -t ed25519 -N '' -f "$TMP/id_c"
chmod 644 "$TMP/id_a" "$TMP/id_b" "$TMP/id_c"   # mounted read-only; copied to 0600 root-owned files for ssh
docker volume rm -f "$SSH_VOL" >/dev/null 2>&1
docker volume create "$SSH_VOL" >/dev/null
# Seed a manually installed key C in /root/.ssh/authorized_keys before first boot.
docker run --rm --entrypoint "" -v "$SSH_VOL:/root/.ssh" -v "$TMP/id_c.pub:/kc.pub:ro" "$IMAGE" bash -c '
    set -euo pipefail
    chmod 700 /root/.ssh
    install -m 600 /kc.pub /root/.ssh/authorized_keys
'
# Boot 1: PUBLIC_KEY has key B, key A, and duplicate key B. All three (A, B, manual C) work.
# Use a per-container known_hosts file so Boot 2's freshly generated host keys
# do not collide with Boot 1's entry inside the shared /root/.ssh volume.
EXPECT_EXEC="install -m 600 /ka /tmp/ka && install -m 600 /kb /tmp/kb && install -m 600 /kc /tmp/kc && \
    test \"\$(wc -l < /root/.ssh/authorized_keys.runpod | tr -d ' ')\" -eq 2 && \
    ssh -o BatchMode=yes -o UserKnownHostsFile=/tmp/kh -o StrictHostKeyChecking=accept-new -i /tmp/ka root@localhost 'hf --version && ty --version && uv python list --only-installed | grep -q \"3\\.13\" && test \"\$UV\" = /usr/local/bin/uv && test \"\$UV_PYTHON_INSTALL_DIR\" = /opt/uv-python' && \
    ssh -o BatchMode=yes -o UserKnownHostsFile=/tmp/kh -o StrictHostKeyChecking=accept-new -i /tmp/kb root@localhost true && \
    ssh -o BatchMode=yes -o UserKnownHostsFile=/tmp/kh -o StrictHostKeyChecking=accept-new -i /tmp/kc root@localhost true" \
    run_suite "PUBLIC_KEY starts sshd, deduplicates keys, and preserves manual authorized_keys" \
    -e "PUBLIC_KEY=$(cat "$TMP/id_b.pub")"$'\n'"$(cat "$TMP/id_a.pub")"$'\n'"$(cat "$TMP/id_b.pub")" \
    -v "$SSH_VOL:/root/.ssh" \
    -v "$TMP/id_a:/ka:ro" -v "$TMP/id_b:/kb:ro" -v "$TMP/id_c:/kc:ro"
# Boot 2 (reusing persistent /root/.ssh): key A removed from PUBLIC_KEY.
# Key A must be rejected; key B and manual key C must still work.
EXPECT_EXEC="install -m 600 /ka /tmp/ka && install -m 600 /kb /tmp/kb && install -m 600 /kc /tmp/kc && \
    test \"\$(wc -l < /root/.ssh/authorized_keys.runpod | tr -d ' ')\" -eq 1 && \
    ! ssh -o BatchMode=yes -o UserKnownHostsFile=/tmp/kh -o StrictHostKeyChecking=accept-new -i /tmp/ka root@localhost true && \
    ssh -o BatchMode=yes -o UserKnownHostsFile=/tmp/kh -o StrictHostKeyChecking=accept-new -i /tmp/kb root@localhost true && \
    ssh -o BatchMode=yes -o UserKnownHostsFile=/tmp/kh -o StrictHostKeyChecking=accept-new -i /tmp/kc root@localhost true" \
    run_suite "SSH key removal revokes removed PUBLIC_KEY while keeping manual keys" \
    -e "PUBLIC_KEY=$(cat "$TMP/id_b.pub")" \
    -v "$SSH_VOL:/root/.ssh" \
    -v "$TMP/id_a:/ka:ro" -v "$TMP/id_b:/kb:ro" -v "$TMP/id_c:/kc:ro"
# Boot 3 (reusing persistent /root/.ssh): PUBLIC_KEY unset.
# Managed file is removed, sshd does not run, manual authorized_keys stays intact.
EXPECT_EXEC="test ! -e /root/.ssh/authorized_keys.runpod && test -s /root/.ssh/authorized_keys && ! pgrep -x sshd" \
    run_suite "empty PUBLIC_KEY clears managed keys and preserves manual authorized_keys" \
    -v "$SSH_VOL:/root/.ssh"
docker volume rm -f "$SSH_VOL" >/dev/null 2>&1

# ── Version override ─────────────────────────────────────────────────────────
# An empty MARIMO_VERSION (easy to leave behind in Runpod's template env UI)
# defaults to the prewarmed version and boots offline rather than passing
# `marimo[mcp,lsp]==` to uvx.
EXPECT_LOG_TEXT="MARIMO_VERSION is empty; defaulting to the prewarmed version" \
    run_suite "empty MARIMO_VERSION defaults to prewarmed" \
    --network none -e MARIMO_VERSION=
# A runtime MARIMO_VERSION other than the prewarmed one downloads (network
# on, default persistent cache) and still passes the full suite.
EXPECT_LOG_TEXT="differs from the prewarmed" \
    run_suite_raw "MARIMO_VERSION override" -e MARIMO_VERSION=0.25.1

summary
