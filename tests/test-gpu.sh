#!/usr/bin/env bash
# Smoke tests for a running runpod-marimo GPU pod.
#
# Run inside the pod as root:
#     bash tests/test-gpu.sh
#
# Or from a workstation:
#     scp -r tests <pod>:/tmp/ && ssh <pod> bash /tmp/tests/test-gpu.sh
#
# Tests that require image rebuilds or pod restarts (hook behavior, image
# labels) are not covered here — those belong in CI or manual release
# validation.

set -u

# Keep in sync with the major version in CUDA_BASE_TAG (Dockerfile).
EXPECTED_CUDA_MAJOR=13

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

echo "variant: gpu"
shared_tests

section "GPU variant"
check "nvtop present"                 command -v nvtop
check "libcuda present"               output_has 'libcuda\.so' ldconfig -p
check "libcudart present"             output_has 'libcudart\.so' ldconfig -p
check "libcudart major v$EXPECTED_CUDA_MAJOR" output_has -E "libcudart\\.so\\.${EXPECTED_CUDA_MAJOR}(\\.|\$| )" ldconfig -p

section "GPU device nodes"
check "/dev/nvidia[N] present"  glob_exists '/dev/nvidia[0-9]*'
check "/dev/nvidiactl present"  test -c /dev/nvidiactl
check "/dev/nvidia-uvm present" test -c /dev/nvidia-uvm

section "GPU container env (from PID 1)"
check "CUDA_VERSION set"               grep -qz '^CUDA_VERSION=' /proc/1/environ
check "NVIDIA_VISIBLE_DEVICES set"     grep -qz '^NVIDIA_VISIBLE_DEVICES=' /proc/1/environ
check "NVIDIA_DRIVER_CAPABILITIES set" grep -qz '^NVIDIA_DRIVER_CAPABILITIES=' /proc/1/environ

# Run a Python snippet in a headless PEP 723 sandbox as `runpod` offline.
# `ctypes` is in the standard library, so `dependencies = []` needs no
# packages or open notebook while exercising the same uv-managed Python
# interpreter and library search path a notebook sandbox sees. Point uv at
# a throwaway cache inside $tmp so repeated runs do not leave orphan script
# environments in the pod's persistent UV_CACHE_DIR.
_headless_cuda_probe_as_runpod() {
    local code_q
    code_q=$(printf '%q' "$1")
    su -l runpod -c "bash -s -- $code_q" <<'PROBE'
set -euo pipefail
code=$1
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
printf '# /// script\n# dependencies = []\n# ///\n%s\n' "$code" > "$tmp/probe.py"
uv run --offline --cache-dir "$tmp/uv-cache" --script "$tmp/probe.py"
PROBE
}

# Use explicit sys.exit(1) checks instead of `assert`, since a pod can
# forward PYTHONOPTIMIZE=1 into the login shell and strip assertions.
CUDA_PROBE_LIBCUDA='import ctypes; ctypes.CDLL("libcuda.so.1")'
CUDA_PROBE_LIBCUDART='import ctypes, ctypes.util, sys; n=ctypes.util.find_library("cudart"); sys.exit(1) if not n else ctypes.CDLL(n)'
CUDA_PROBE_CUINIT='import ctypes, sys; cuda=ctypes.CDLL("libcuda.so.1"); rc=cuda.cuInit(0); sys.exit(0 if rc==0 else f"cuInit failed: {rc}")'
CUDA_PROBE_DEVCOUNT='import ctypes, sys; cuda=ctypes.CDLL("libcuda.so.1"); rc=cuda.cuInit(0); n=ctypes.c_int(); rc2=cuda.cuDeviceGetCount(ctypes.byref(n)) if rc==0 else rc; sys.exit(0 if (rc==0 and rc2==0 and n.value>=1) else f"cuDeviceGetCount failed: rc={rc},{rc2} count={n.value}")'

section "GPU functional"
check "nvidia-smi runs"             nvidia-smi -L
check "nvidia-smi lists a GPU"      output_has '^GPU ' nvidia-smi -L
check "runpod user can nvidia-smi"  output_has '^GPU ' as_runpod 'nvidia-smi -L'

check "libcuda.so.1 loadable via ctypes" _headless_cuda_probe_as_runpod "$CUDA_PROBE_LIBCUDA"
check "libcudart loadable via ctypes"    _headless_cuda_probe_as_runpod "$CUDA_PROBE_LIBCUDART"
check "cuInit(0) succeeds"               _headless_cuda_probe_as_runpod "$CUDA_PROBE_CUINIT"
check "cuDeviceGetCount >= 1"            _headless_cuda_probe_as_runpod "$CUDA_PROBE_DEVCOUNT"

SBX_VENV=$(sandbox_venv)
if [[ -n "$SBX_VENV" ]]; then
    PY="$SBX_VENV/bin/python"
    check "live sandbox: libcuda.so.1 loadable via ctypes" "$PY" -c "$CUDA_PROBE_LIBCUDA"
    check "live sandbox: libcudart loadable via ctypes"    "$PY" -c "$CUDA_PROBE_LIBCUDART"
    check "live sandbox: cuInit(0) succeeds"               "$PY" -c "$CUDA_PROBE_CUINIT"
    check "live sandbox: cuDeviceGetCount >= 1"            "$PY" -c "$CUDA_PROBE_DEVCOUNT"
else
    echo "  (live sandbox ctypes CUDA checks skipped — no notebook kernel running; headless probes above already ran)"
fi

summary
