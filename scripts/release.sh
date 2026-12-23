#!/usr/bin/env bash
# Publish a GitHub release for an already-pushed version tag.
#
# The release is titled with the tag (e.g. v0.10.2) and its notes are that
# version's section of CHANGELOG.md, read from the tagged commit rather than
# the working tree, so they always match what was released.
#
# Run as yourself (not an agent bot identity): it creates a public release.
#
#   scripts/release.sh [--dry-run] [--skip-image-check] [--gpu-digest DIGEST] [VERSION]
#
#   VERSION              e.g. 0.10.2 or v0.10.2; defaults to the newest
#                        version section in the local CHANGELOG.md
#   --gpu-digest DIGEST  require the published bare and -gpu tags to resolve to
#                        this exact sha256:... digest (the validated GPU RC)
#   --dry-run            run every check and print the notes; publish nothing
#   --skip-image-check   don't require the GHCR images to be published first

set -euo pipefail

readonly REPO=briandconnelly/runpod-marimo
readonly IMAGE=briandconnelly/runpod-marimo

die() { echo "error: $*" >&2; exit 1; }

dry_run=false
check_images=true
expect_gpu_digest=""
version=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) dry_run=true ;;
        --skip-image-check) check_images=false ;;
        --gpu-digest)
            [[ $# -ge 2 ]] || die "--gpu-digest requires a sha256:... argument"
            expect_gpu_digest="$2"
            [[ "$expect_gpu_digest" =~ ^sha256:[0-9a-f]{64}$ ]] \
                || die "--gpu-digest must look like sha256:<64 hex chars>; got '$expect_gpu_digest'"
            shift
            ;;
        -h|--help) sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) die "unknown option '$1' (see --help)" ;;
        *) [[ -z "$version" ]] || die "only one VERSION allowed"; version="$1" ;;
    esac
    shift
done

if [[ -n "$expect_gpu_digest" ]] && ! $check_images; then
    die "--gpu-digest cannot be combined with --skip-image-check"
fi

cd "$(git rev-parse --show-toplevel)"
for cmd in git gh curl python3; do
    command -v "$cmd" >/dev/null || die "missing required command: $cmd"
done

if [[ -z "$version" ]]; then
    version=$(sed -nE 's/^## \[([0-9]+\.[0-9]+\.[0-9]+)\].*/\1/p' CHANGELOG.md | head -n 1)
    [[ -n "$version" ]] || die "no version section found in CHANGELOG.md"
fi
version="${version#v}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "VERSION must look like 1.2.3; got '$version'"
tag="v$version"
echo "Release: $tag"

# Ensure origin points to the repository gh release create targets, so a fork
# clone cannot verify a tag against one repository and publish to another.
origin_url=$(git remote get-url origin 2>/dev/null) \
    || die "no 'origin' git remote configured"
origin_re="^(https://github\.com/|git@github\.com:|ssh://git@github\.com(:22)?/)${REPO}(\.git)?$"
if [[ ! "$origin_url" =~ $origin_re ]]; then
    die "origin ($origin_url) does not point to $REPO"
fi

# The tag must exist on GitHub, not just locally: the release attaches to it.
# Query origin before fetching: `git fetch origin refs/tags/$tag:refs/tags/$tag`
# refuses when a local tag of the same name points at a different object, which
# would otherwise misreport an existing remote tag as missing.
remote_refs=$(git ls-remote --tags origin "refs/tags/$tag" "refs/tags/$tag^{}") \
    || die "could not query origin for tag $tag"
[[ -n "$remote_refs" ]] \
    || die "tag $tag is not on origin; push it first (git push origin $tag)"

origin_ref=$(awk -v t="refs/tags/$tag" '$2 == t { print $1; exit }' <<< "$remote_refs")
origin_commit=$(awk -v t="refs/tags/$tag" '
    $2 == t "^{}" { peeled = $1 }
    $2 == t       { raw = $1 }
    END           { print (peeled != "" ? peeled : raw) }
' <<< "$remote_refs")
[[ -n "$origin_ref" && -n "$origin_commit" ]] \
    || die "could not parse origin ref for tag $tag"

if git rev-parse --verify --quiet "refs/tags/$tag" >/dev/null; then
    local_ref=$(git rev-parse "refs/tags/$tag")
    local_commit=$(git rev-parse --verify --quiet "refs/tags/$tag^{commit}") \
        || die "local tag $tag does not point to a commit"
    if [[ "$local_commit" != "$origin_commit" ]]; then
        die "local tag $tag (${local_commit:0:7}) points to a different commit than origin (${origin_commit:0:7}); reconcile before releasing (e.g. git fetch --force origin tag $tag)"
    fi
    if [[ "$local_ref" != "$origin_ref" ]]; then
        die "local tag $tag differs from origin (same commit ${local_commit:0:7}, different tag object: local ${local_ref:0:7} vs origin ${origin_ref:0:7}); reconcile with 'git fetch --force origin tag $tag'"
    fi
else
    git fetch --quiet origin "refs/tags/$tag:refs/tags/$tag" \
        || die "failed to fetch tag $tag from origin"
fi
commit=$(git rev-parse "refs/tags/$tag^{commit}")
echo "  tag on origin: $tag -> ${commit:0:7}"

release_err=""
if release_err=$(gh release view "$tag" --repo "$REPO" 2>&1 >/dev/null); then
    die "a GitHub release for $tag already exists: https://github.com/$REPO/releases/tag/$tag"
elif [[ "$release_err" != *"release not found"* && "$release_err" != *"HTTP 404"* ]]; then
    die "could not check existing GitHub releases for $tag: $release_err"
fi

# Notes: the body of "## [X.Y.Z] - date" up to the next "## [" heading,
# with leading and trailing blank lines trimmed. Drain stdin instead of
# exiting early in awk so git show never receives SIGPIPE under pipefail.
notes=$(git show "$commit:CHANGELOG.md" | awk -v v="$version" '
    done { next }
    index($0, "## [" v "]") == 1 { found = 1; next }
    found && /^## \[/ { found = 0; done = 1; next }
    found { print }
' | sed -e '/./,$!d' | sed -e ':a' -e '/^\n*$/{$d;N;ba' -e '}')
[[ -n "$notes" ]] || die "CHANGELOG.md at $tag has no notes under '## [$version]'"
echo "  notes: $(printf '%s\n' "$notes" | wc -l | tr -d ' ') lines from CHANGELOG.md at $tag"

if $check_images; then
    token=$(curl -fsS "https://ghcr.io/token?scope=repository:$IMAGE:pull" \
        | python3 -c 'import json, sys; print(json.load(sys.stdin)["token"])') \
        || die "could not get a GHCR pull token"
    accept='application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'
    bare_digest=""
    gpu_digest=""
    manifest_tmp=$(mktemp)
    trap 'rm -f "$manifest_tmp"' EXIT
    for t in "$version" "$version-gpu" "$version-cpu"; do
        curl -fsS -o "$manifest_tmp" \
            -H "Authorization: Bearer $token" \
            -H "Accept: $accept" \
            "https://ghcr.io/v2/$IMAGE/manifests/$t" \
            || die "ghcr.io/$IMAGE:$t is not published yet; wait for the tag's build, or pass --skip-image-check"
        tag_digest=$(python3 -c 'import hashlib, sys; print("sha256:" + hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$manifest_tmp")
        # Follow an OCI index / manifest list to the linux/amd64 image manifest,
        # then read org.opencontainers.image.revision from its config blob.
        config_digest=$(python3 -c '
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
' "$manifest_tmp") || die "could not parse manifest for ghcr.io/$IMAGE:$t"
        if [[ "$config_digest" == MANIFEST\ * ]]; then
            img_manifest=$(curl -fsS \
                -H "Authorization: Bearer $token" \
                -H "Accept: $accept" \
                "https://ghcr.io/v2/$IMAGE/manifests/${config_digest#MANIFEST }") \
                || die "could not fetch linux/amd64 manifest for ghcr.io/$IMAGE:$t"
            config_digest=$(python3 -c 'import json, sys; print("CONFIG " + json.load(sys.stdin)["config"]["digest"])' <<< "$img_manifest") \
                || die "could not parse linux/amd64 manifest for ghcr.io/$IMAGE:$t"
        fi
        img_rev=$(curl -fsSL \
            -H "Authorization: Bearer $token" \
            "https://ghcr.io/v2/$IMAGE/blobs/${config_digest#CONFIG }" \
            | python3 -c 'import json, sys; print(json.load(sys.stdin).get("config", {}).get("Labels", {}).get("org.opencontainers.image.revision", ""))') \
            || die "could not fetch image config for ghcr.io/$IMAGE:$t"
        if [[ "$img_rev" != "$commit" ]]; then
            die "ghcr.io/$IMAGE:$t was built from ${img_rev:-<unknown>}, not $tag ($commit); wait for the tag's build, or pass --skip-image-check"
        fi
        [[ "$t" == "$version" ]] && bare_digest="$tag_digest"
        [[ "$t" == "$version-gpu" ]] && gpu_digest="$tag_digest"
        echo "  image published: ghcr.io/$IMAGE:$t (${img_rev:0:7}, ${tag_digest:0:19}...)"
    done
    rm -f "$manifest_tmp"
    trap - EXIT
    if [[ "$bare_digest" != "$gpu_digest" ]]; then
        die "ghcr.io/$IMAGE:$version ($bare_digest) and ghcr.io/$IMAGE:$version-gpu ($gpu_digest) do not resolve to the same digest"
    fi
    if [[ -n "$expect_gpu_digest" && "$gpu_digest" != "$expect_gpu_digest" ]]; then
        die "ghcr.io/$IMAGE:$version-gpu digest ($gpu_digest) does not match expected --gpu-digest ($expect_gpu_digest)"
    fi
fi

if $dry_run; then
    printf '\n--- release notes (dry run; nothing published) ---\n%s\n' "$notes"
    exit 0
fi

notes_file=$(mktemp)
trap 'rm -f "$notes_file"' EXIT
printf '%s\n' "$notes" > "$notes_file"
gh release create "$tag" --repo "$REPO" --verify-tag --title "$tag" --notes-file "$notes_file"
