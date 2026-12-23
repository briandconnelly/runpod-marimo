#!/usr/bin/env bash
# Seed a persistent uv cache (typically on a Runpod network volume) from the
# image's prewarmed uv cache so first notebook opens install marimo and its
# dependencies from local wheels instead of re-downloading them.
#
# Usage: seed_uv_cache.sh SRC_CACHE DEST_CACHE MARKER
#
# Only package and interpreter buckets are copied, never cached tool or script
# environments. A cache makes nothing importable: a sandbox installs exactly
# what the notebook's PEP 723 header declares, wherever the wheels come from.
# Wheel entries are relative symlinks into archive-v0, so placing archive-v0
# first keeps the copy self-contained.
#
# Staging inside DEST_CACHE ensures every rename(2) is same-filesystem and
# atomic, so an interrupted boot or another pod sharing the cache never sees a
# partial entry. An exclusive flock on DEST_CACHE/.runpod-marimo-seed-lock
# serializes concurrent seeders sharing a volume so an older seeder cannot pass
# an mtime check and later overwrite a newer seeder's simple-v* snapshot.
# (Independent online `uv` runs do not take this lock, though their mtime is
# current wall-clock time > image build time and rename(2) keeps reads atomic.)
#
# Immutable entries (archive-v0, wheels, sdists, interpreters) are never
# replaced. PyPI simple-index snapshots (`simple-v*`) share one path per package
# across versions:
#   - On a cache upgraded from the legacy seeder (which did not preserve
#     timestamps, identified by an existing `.runpod-marimo-seeded-*` marker
#     without `.runpod-marimo-seed-format-v2`), existing simple-v* snapshots are
#     refreshed once atomically so boot-time mtimes from an older image cannot
#     block upgrading to a newer image built earlier than that boot.
#   - Otherwise, a staged simple-v* snapshot replaces an existing cached one
#     atomically via rename(2) only when strictly newer (-nt).

set -euo pipefail

if [[ $# -ne 3 ]]; then
    echo "usage: $0 SRC_CACHE DEST_CACHE MARKER" >&2
    exit 2
fi

src=$1
cache=$2
marker=$3

# Serialize concurrent seeders sharing a persistent cache volume. Named with a
# hyphen so it never matches the `.runpod-marimo-seed.*` staging-dir sweep.
exec 9>"$cache/.runpod-marimo-seed-lock"
flock 9

# Another pod sharing this cache may have completed seeding while we waited.
if [[ -e "$marker" ]]; then
    exit 0
fi

# Detect caches populated by the legacy seeder (which ran `cp -R` without
# preserving build timestamps): an older image booted after a newer image was
# built would otherwise have a newer mtime on stale simple-v* snapshots.
format_marker="$cache/.runpod-marimo-seed-format-v2"
legacy_cache=false
if [[ ! -e "$format_marker" ]] && compgen -G "$cache/.runpod-marimo-seeded-*" >/dev/null; then
    legacy_cache=true
fi

# Sweep staging dirs abandoned by an interrupted boot after an hour.
find "$cache" -mindepth 1 -maxdepth 1 -type d -name '.runpod-marimo-seed.*' -mmin +60 \
    -exec rm -rf -- {} + 2>/dev/null || true

staging=$(mktemp -d "$cache/.runpod-marimo-seed.XXXXXX")
trap 'cd / && rm -rf -- "$staging" "$staging.list"' EXIT

# Preserve timestamps so simple-v* mtimes reflect the image build time rather
# than the seed time; omit ownership/mode preservation so seeding never needs
# chown even if SRC_CACHE is owned by a different UID.
for bucket in "$src"/{archive-v0,wheels-v*,simple-v*,sdists-v*,interpreter-v*}; do
    [[ -d "$bucket" ]] || continue
    cp -R --preserve=timestamps -- "$bucket" "$staging/"
done

cd -- "$staging"

# Move an entry into place unless one exists. `mv -n` renames with
# RENAME_NOREPLACE, so an entry another pod's uv publishes after the existence
# check is kept rather than overwritten (coreutils falls back to
# check-then-rename only on filesystems without RENAME_NOREPLACE). A skipped
# move exits nonzero; it is a success when the destination now exists.
_place() {
    [[ -e "$cache/$1" || -L "$cache/$1" ]] && return 0
    mkdir -p -- "$cache/$(dirname -- "$1")" || return 1
    mv -n -T -- "$1" "$cache/$1" 2>/dev/null || [[ -e "$cache/$1" || -L "$cache/$1" ]]
}

# Atomically replace a simple-index snapshot when upgrading from the legacy
# seeder or when the staged copy is strictly newer than the cached one.
# Same-filesystem rename(2) guarantees concurrent readers keep their open inode
# or see the complete new file.
_place_simple() {
    if [[ -e "$cache/$1" || -L "$cache/$1" ]]; then
        if [[ "$legacy_cache" == true || "$1" -nt "$cache/$1" ]]; then
            mv -f -T -- "$1" "$cache/$1"
            return $?
        fi
        return 0
    fi
    _place "$1"
}

# archive-v0 first, so no wheel symlink is ever moved in ahead of its target.
# Its entries are immutable, content-addressed directories: move each whole.
for entry in archive-v0/*; do
    [[ -e "$entry" ]] || continue
    _place "$entry"
done

find . -path ./archive-v0 -prune -o \( -type f -o -type l \) -print0 > "$staging.list"
while IFS= read -r -d '' path; do
    rel="${path#./}"
    case "$rel" in
        simple-v*/*) _place_simple "$rel" ;;
        *)           _place "$rel" ;;
    esac
done < "$staging.list"

touch -- "$format_marker"
touch -- "$marker"
