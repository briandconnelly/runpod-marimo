#!/usr/bin/env bash
# Verify and (unless --verify-only) promote an already-built, validated GHCR
# candidate image digest to release tags without rebuilding, verifying its OCI
# provenance labels and asserting that every promoted tag resolves to the exact
# candidate manifest digest.
#
# Usage:
#   GITHUB_ACTOR=... GITHUB_TOKEN=... scripts/promote-image.sh \
#       --image <owner/repo> \
#       --source-digest <sha256:...> \
#       --expect-revision <commit-sha> \
#       --expect-version <X.Y.Z> \
#       [--expect-description <substring>] \
#       [--verify-only] \
#       [<dest-tag>...]

set -euo pipefail

die() { echo "error: $*" >&2; exit 1; }

image=""
source_digest_arg=""
expect_revision=""
expect_version=""
expect_description=""
verify_only=false
dest_tags=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --image)              image="${2:-}"; shift 2 ;;
        --source-digest)      source_digest_arg="${2:-}"; shift 2 ;;
        --expect-revision)    expect_revision="${2:-}"; shift 2 ;;
        --expect-version)     expect_version="${2:-}"; shift 2 ;;
        --expect-description) expect_description="${2:-}"; shift 2 ;;
        --verify-only)        verify_only=true; shift ;;
        -h|--help)            sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*)                   die "unknown option '$1'" ;;
        *)                    dest_tags+=("$1"); shift ;;
    esac
done

[[ -n "$image" ]]             || die "--image is required"
[[ -n "$source_digest_arg" ]] || die "--source-digest is required"
[[ "$source_digest_arg" =~ ^sha256:[0-9a-f]{64}$ ]] \
    || die "--source-digest must look like sha256:<64 hex chars>; got '$source_digest_arg'"
[[ -n "$expect_revision" ]]   || die "--expect-revision is required"
[[ -n "$expect_version" ]]    || die "--expect-version is required"
if ! $verify_only && [[ ${#dest_tags[@]} -eq 0 ]]; then
    die "at least one destination tag is required (or pass --verify-only)"
fi
[[ -n "${GITHUB_ACTOR:-}" && -n "${GITHUB_TOKEN:-}" ]] \
    || die "GITHUB_ACTOR and GITHUB_TOKEN must be set"

# GHCR repository names are lowercase.
image="${image,,}"

for cmd in curl python3 sha256sum; do
    command -v "$cmd" >/dev/null || die "missing required command: $cmd"
done

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

scope="repository:${image}:pull"
$verify_only || scope="repository:${image}:pull,push"

# Exchange GITHUB_TOKEN for a GHCR bearer token with the minimum required scope.
token=$(curl -fsS -u "${GITHUB_ACTOR}:${GITHUB_TOKEN}" \
    "https://ghcr.io/token?service=ghcr.io&scope=${scope}" \
    | python3 -c 'import json, sys; print(json.load(sys.stdin)["token"])') \
    || die "could not obtain GHCR token for ${image}"

accept='application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'

# Fetch the candidate manifest directly by immutable digest so a concurrent or
# later rerun of the candidate workflow can never substitute another build.
http_code=$(curl -sS -D "$tmp/get.headers" -o "$tmp/manifest.json" \
    -w '%{http_code}' \
    -H "Authorization: Bearer $token" \
    -H "Accept: $accept" \
    "https://ghcr.io/v2/${image}/manifests/${source_digest_arg}")
if [[ "$http_code" != "200" ]]; then
    die "candidate image ghcr.io/${image}@${source_digest_arg} not found (HTTP ${http_code}). Run the 'Build Release Candidate' workflow on commit ${expect_revision:0:7} for version ${expect_version} and pass the validated digests."
fi

header_val() {
    local file="$1" name="$2"
    awk -v k="${name,,}" '
        { sub(/\r$/, "") }
        {
            idx = index($0, ":")
            if (idx > 0 && tolower(substr($0, 1, idx - 1)) == k) {
                val = substr($0, idx + 1)
                sub(/^[[:space:]]+/, "", val)
                out = val
            }
        }
        END { print out }
    ' "$file"
}

content_type=$(header_val "$tmp/get.headers" "content-type")
[[ -n "$content_type" ]] || die "missing Content-Type on candidate manifest"

computed_digest="sha256:$(sha256sum "$tmp/manifest.json" | awk '{print $1}')"
if [[ "$computed_digest" != "$source_digest_arg" ]]; then
    die "fetched manifest digest (${computed_digest}) does not match requested --source-digest (${source_digest_arg})"
fi
header_digest=$(header_val "$tmp/get.headers" "docker-content-digest")
if [[ -n "$header_digest" && "$header_digest" != "$computed_digest" ]]; then
    die "candidate digest mismatch: header=${header_digest} vs computed=${computed_digest}"
fi
source_digest="$computed_digest"

# Resolve linux/amd64 image config blob to verify provenance labels.
config_ref=$(python3 - "$tmp/manifest.json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
if "config" in m:
    print("CONFIG " + m["config"]["digest"])
elif "manifests" in m:
    for item in m["manifests"]:
        p = item.get("platform", {})
        if p.get("os") == "linux" and p.get("architecture") == "amd64":
            print("MANIFEST " + item["digest"])
            sys.exit(0)
    sys.exit(1)
else:
    sys.exit(1)
PY
) || die "could not parse manifest for ghcr.io/${image}@${source_digest}"

if [[ "$config_ref" == MANIFEST\ * ]]; then
    img_manifest_digest="${config_ref#MANIFEST }"
    curl -fsS -o "$tmp/img-manifest.json" \
        -H "Authorization: Bearer $token" \
        -H "Accept: $accept" \
        "https://ghcr.io/v2/${image}/manifests/${img_manifest_digest}" \
        || die "could not fetch linux/amd64 manifest ${img_manifest_digest}"
    config_digest=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["config"]["digest"])' "$tmp/img-manifest.json") \
        || die "could not read config digest from linux/amd64 manifest"
else
    config_digest="${config_ref#CONFIG }"
fi

curl -fsSL -o "$tmp/config.json" \
    -H "Authorization: Bearer $token" \
    "https://ghcr.io/v2/${image}/blobs/${config_digest}" \
    || die "could not fetch image config blob ${config_digest}"

img_rev=$(python3 -c 'import json, sys; print((json.load(open(sys.argv[1])).get("config", {}).get("Labels", {}) or {}).get("org.opencontainers.image.revision", ""))' "$tmp/config.json")
img_ver=$(python3 -c 'import json, sys; print((json.load(open(sys.argv[1])).get("config", {}).get("Labels", {}) or {}).get("org.opencontainers.image.version", ""))' "$tmp/config.json")
img_desc=$(python3 -c 'import json, sys; print((json.load(open(sys.argv[1])).get("config", {}).get("Labels", {}) or {}).get("org.opencontainers.image.description", ""))' "$tmp/config.json")

if [[ "$img_rev" != "$expect_revision" ]]; then
    die "candidate ghcr.io/${image}@${source_digest} revision is '${img_rev:-<unset>}', expected '${expect_revision}'"
fi
if [[ "$img_ver" != "$expect_version" ]]; then
    die "candidate ghcr.io/${image}@${source_digest} version label is '${img_ver:-<unset>}', expected '${expect_version}'"
fi
if [[ -n "$expect_description" && "$img_desc" != *"$expect_description"* ]]; then
    die "candidate ghcr.io/${image}@${source_digest} description '${img_desc:-<unset>}' does not contain '${expect_description}' (check that CPU and GPU digests were not swapped)"
fi

echo "Verified candidate ghcr.io/${image}@${source_digest} (rev ${img_rev:0:7}, version ${img_ver}, desc '${img_desc}')"

if $verify_only; then
    exit 0
fi

# Copy the exact manifest bytes to every destination tag and verify digest equality.
for tag in "${dest_tags[@]}"; do
    put_code=$(curl -sS -X PUT -D "$tmp/put.headers" -o "$tmp/put.out" \
        -w '%{http_code}' \
        -H "Authorization: Bearer $token" \
        -H "Content-Type: $content_type" \
        --data-binary @"$tmp/manifest.json" \
        "https://ghcr.io/v2/${image}/manifests/${tag}")
    if [[ "$put_code" != "201" && "$put_code" != "200" ]]; then
        cat "$tmp/put.out" >&2 || true
        die "failed to promote ghcr.io/${image}:${tag} (HTTP ${put_code})"
    fi
    put_digest=$(header_val "$tmp/put.headers" "docker-content-digest")
    if [[ -n "$put_digest" && "$put_digest" != "$source_digest" ]]; then
        die "promoted ghcr.io/${image}:${tag} digest '${put_digest}' != candidate digest '${source_digest}'"
    fi
    echo "  promoted ghcr.io/${image}:${tag} -> ${source_digest}"
done

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    echo "digest=${source_digest}" >> "$GITHUB_OUTPUT"
fi
