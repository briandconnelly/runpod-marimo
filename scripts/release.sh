#!/usr/bin/env bash
# Publish a GitHub release for an already-pushed version tag.
#
# The release is titled with the tag (e.g. v0.10.2) and its notes are that
# version's section of CHANGELOG.md, read from the tagged commit rather than
# the working tree, so they always match what was released.
#
# Run as yourself (not an agent bot identity): it creates a public release.
#
#   scripts/release.sh [--dry-run] [--skip-image-check] [VERSION]
#
#   VERSION             e.g. 0.10.2 or v0.10.2; defaults to the newest
#                       version section in the local CHANGELOG.md
#   --dry-run           run every check and print the notes; publish nothing
#   --skip-image-check  don't require the GHCR images to be published first

set -euo pipefail

readonly REPO=briandconnelly/runpod-marimo
readonly IMAGE=briandconnelly/runpod-marimo

die() { echo "error: $*" >&2; exit 1; }

dry_run=false
check_images=true
version=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) dry_run=true ;;
        --skip-image-check) check_images=false ;;
        -h|--help) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) die "unknown option '$1' (see --help)" ;;
        *) [[ -z "$version" ]] || die "only one VERSION allowed"; version="$1" ;;
    esac
    shift
done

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

if gh release view "$tag" --repo "$REPO" >/dev/null 2>&1; then
    die "a GitHub release for $tag already exists: https://github.com/$REPO/releases/tag/$tag"
fi

# Notes: the body of "## [X.Y.Z] - date" up to the next "## [" heading,
# with leading and trailing blank lines trimmed.
notes=$(git show "$tag:CHANGELOG.md" | awk -v v="$version" '
    index($0, "## [" v "]") == 1 { found = 1; next }
    found && /^## \[/ { exit }
    found { print }
' | sed -e '/./,$!d' | sed -e ':a' -e '/^\n*$/{$d;N;ba' -e '}')
[[ -n "$notes" ]] || die "CHANGELOG.md at $tag has no notes under '## [$version]'"
echo "  notes: $(printf '%s\n' "$notes" | wc -l | tr -d ' ') lines from CHANGELOG.md at $tag"

if $check_images; then
    token=$(curl -fsS "https://ghcr.io/token?scope=repository:$IMAGE:pull" \
        | python3 -c 'import json, sys; print(json.load(sys.stdin)["token"])') \
        || die "could not get a GHCR pull token"
    for t in "$version" "$version-gpu" "$version-cpu"; do
        code=$(curl -s -o /dev/null -w '%{http_code}' \
            -H "Authorization: Bearer $token" \
            -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json' \
            "https://ghcr.io/v2/$IMAGE/manifests/$t")
        [[ "$code" == 200 ]] || die "ghcr.io/$IMAGE:$t is not published yet (HTTP $code); wait for the tag's build, or pass --skip-image-check"
        echo "  image published: ghcr.io/$IMAGE:$t"
    done
fi

if $dry_run; then
    printf '\n--- release notes (dry run; nothing published) ---\n%s\n' "$notes"
    exit 0
fi

notes_file=$(mktemp)
trap 'rm -f "$notes_file"' EXIT
printf '%s\n' "$notes" > "$notes_file"
gh release create "$tag" --repo "$REPO" --verify-tag --title "$tag" --notes-file "$notes_file"
