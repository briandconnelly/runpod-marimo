#!/usr/bin/env bash
# Unit tests for seed_uv_cache.sh: previous-release cache upgrades (including
# legacy non-timestamp-preserving caches whose stale snapshot has a later
# mtime), newer-index preservation across mixed image versions, concurrent
# seeders, and interrupted-seed recovery.
#
# Run inside the built image (as runpod or root):
#     bash /tests/test-seed-uv-cache.sh

set -euo pipefail

SEED_SCRIPT="${SEED_SCRIPT:-/usr/local/lib/runpod-marimo/seed_uv_cache.sh}"
if [[ ! -x "$SEED_SCRIPT" ]]; then
    echo "error: seed script not executable at '$SEED_SCRIPT'" >&2
    exit 1
fi

# Run the entire test as runpod if invoked as root (matching start_marimo.sh).
if [[ "$(id -u)" -eq 0 ]] && id runpod >/dev/null 2>&1; then
    exec su -l runpod -c "$(printf '%q ' bash "$0")"
fi

TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT

PYTHON=$(uv python find)

# Build two real uv caches against an ephemeral local simple index:
#   c_old: built when only demopkg==1.0.0 existed on the index (backdated mtime)
#   c_new: built after demopkg==2.0.0 was added to the index
# Using a local synthetic index keeps the test deterministic and offline-safe.
INDEX_URL=$("$PYTHON" - "$TMP" <<'PY'
import http.server, os, socketserver, subprocess, sys, threading, zipfile

tmp = sys.argv[1]
wdir = os.path.join(tmp, "wheels")
os.makedirs(wdir, exist_ok=True)

def make_wheel(name, version):
    fname = f"{name}-{version}-py3-none-any.whl"
    fpath = os.path.join(wdir, fname)
    with zipfile.ZipFile(fpath, "w") as z:
        z.writestr(f"{name}/__init__.py", f"__version__ = '{version}'\n")
        z.writestr(
            f"{name}-{version}.dist-info/METADATA",
            f"Metadata-Version: 2.1\nName: {name}\nVersion: {version}\n",
        )
        z.writestr(
            f"{name}-{version}.dist-info/WHEEL",
            "Wheel-Version: 1.0\nGenerator: test\nRoot-Is-Purelib: true\nTag: py3-none-any\n",
        )
        z.writestr(f"{name}-{version}.dist-info/RECORD", "")
    return fname

w1 = make_wheel("demopkg", "1.0.0")
w2 = make_wheel("demopkg", "2.0.0")
visible = [w1]

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def _serve(self, head_only):
        if self.path in ("/simple/demopkg/", "/simple/demopkg"):
            links = "".join(f'<a href="/files/{w}">{w}</a><br>' for w in visible)
            body = f"<html><body>{links}</body></html>".encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if not head_only:
                self.wfile.write(body)
        elif self.path.startswith("/files/"):
            fn = self.path[len("/files/"):]
            fp = os.path.join(wdir, fn)
            if not os.path.isfile(fp):
                self.send_response(404)
                self.end_headers()
                return
            data = open(fp, "rb").read()
            self.send_response(200)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            if not head_only:
                self.wfile.write(data)
        else:
            self.send_response(404)
            self.end_headers()

    def do_GET(self):
        self._serve(False)

    def do_HEAD(self):
        self._serve(True)

httpd = socketserver.TCPServer(("127.0.0.1", 0), Handler)
port = httpd.server_address[1]
threading.Thread(target=httpd.serve_forever, daemon=True).start()

idx = f"http://127.0.0.1:{port}/simple/"
nb1 = os.path.join(tmp, "nb1.py")
nb2 = os.path.join(tmp, "nb2.py")
with open(nb1, "w") as f:
    f.write('# /// script\n# dependencies = ["demopkg==1.0.0"]\n# ///\n')
with open(nb2, "w") as f:
    f.write('# /// script\n# dependencies = ["demopkg==2.0.0"]\n# ///\n')

c_old = os.path.join(tmp, "c_old")
c_new = os.path.join(tmp, "c_new")
subprocess.run(
    ["uv", "sync", "--cache-dir", c_old, "--default-index", idx, "--script", nb1],
    check=True,
    stdout=subprocess.DEVNULL,
    stderr=subprocess.DEVNULL,
)
visible.append(w2)
subprocess.run(
    ["uv", "sync", "--cache-dir", c_new, "--default-index", idx, "--script", nb2],
    check=True,
    stdout=subprocess.DEVNULL,
    stderr=subprocess.DEVNULL,
)
httpd.shutdown()
print(idx)
PY
)

# Backdate c_old's simple-v* snapshots so c_new strictly post-dates c_old.
find "$TMP/c_old"/simple-v* -type f -exec touch -d '2025-01-01 00:00:00 UTC' {} +
find "$TMP/c_new"/simple-v* -type f -exec touch -d '2025-06-01 00:00:00 UTC' {} +

# 1. Previous-release v2 cache reused by a newer image.
mkdir -p "$TMP/vol"
"$SEED_SCRIPT" "$TMP/c_old" "$TMP/vol" "$TMP/vol/.runpod-marimo-seeded-old"
test -f "$TMP/vol/.runpod-marimo-seeded-old"
test -f "$TMP/vol/.runpod-marimo-seed-format-v2"
uv sync --cache-dir "$TMP/vol" --default-index "$INDEX_URL" --offline --script "$TMP/nb1.py" >/dev/null 2>&1

"$SEED_SCRIPT" "$TMP/c_new" "$TMP/vol" "$TMP/vol/.runpod-marimo-seeded-new"
test -f "$TMP/vol/.runpod-marimo-seeded-new"
# Both the upgraded version (requires refreshed simple-v*) and the older version
# (requires preserved wheels/archives) must resolve offline.
uv sync --cache-dir "$TMP/vol" --default-index "$INDEX_URL" --offline --script "$TMP/nb2.py" >/dev/null 2>&1
uv sync --cache-dir "$TMP/vol" --default-index "$INDEX_URL" --offline --script "$TMP/nb1.py" >/dev/null 2>&1
if compgen -G "$TMP/vol/.runpod-marimo-seed.*" >/dev/null; then
    echo "error: leftover staging dir in $TMP/vol" >&2
    exit 1
fi

# 2. Older v2 image sharing a volume must not clobber a newer image's simple-v*.
"$SEED_SCRIPT" "$TMP/c_old" "$TMP/vol" "$TMP/vol/.runpod-marimo-seeded-old-again"
uv sync --cache-dir "$TMP/vol" --default-index "$INDEX_URL" --offline --script "$TMP/nb2.py" >/dev/null 2>&1

# 3. Legacy cache whose stale simple-v* has a LATER mtime than the upgraded
# image (legacy seeder copied without --preserve=timestamps, then touched its
# marker at the end of the same boot). Also verifies migration still runs when
# the version marker itself already exists (e.g. a bugfix release keeping the
# same marimo/uv versions) because .runpod-marimo-seed-format-v2 is absent.
mkdir -p "$TMP/vol_legacy"
for b in "$TMP/c_old"/{archive-v0,wheels-v*,simple-v*,sdists-v*,interpreter-v*}; do
    [[ -d "$b" ]] || continue
    cp -R -- "$b" "$TMP/vol_legacy/"
done
find "$TMP/vol_legacy"/simple-v* -type f -exec touch -d '2026-01-01 00:00:00 UTC' {} +
touch -d '2026-01-01 00:00:05 UTC' "$TMP/vol_legacy/.runpod-marimo-seeded-samever"
# Same version marker already exists, but no .runpod-marimo-seed-format-v2 ->
# must still migrate and refresh the legacy snapshot.
"$SEED_SCRIPT" "$TMP/c_new" "$TMP/vol_legacy" "$TMP/vol_legacy/.runpod-marimo-seeded-samever"
test -f "$TMP/vol_legacy/.runpod-marimo-seed-format-v2"
uv sync --cache-dir "$TMP/vol_legacy" --default-index "$INDEX_URL" --offline --script "$TMP/nb2.py" >/dev/null 2>&1
uv sync --cache-dir "$TMP/vol_legacy" --default-index "$INDEX_URL" --offline --script "$TMP/nb1.py" >/dev/null 2>&1

# 3b. Legacy cache where an online uv run refreshed simple-v* AFTER the legacy
# seed marker was written: migration must preserve the online-refreshed file.
mkdir -p "$TMP/vol_legacy_online"
for b in "$TMP/c_new"/{archive-v0,wheels-v*,simple-v*,sdists-v*,interpreter-v*}; do
    [[ -d "$b" ]] || continue
    cp -R -- "$b" "$TMP/vol_legacy_online/"
done
touch -d '2026-01-01 00:00:00 UTC' "$TMP/vol_legacy_online/.runpod-marimo-seeded-0.0.0-uv0.0.0"
find "$TMP/vol_legacy_online"/simple-v* -type f -exec touch -d '2026-01-02 00:00:00 UTC' {} +
"$SEED_SCRIPT" "$TMP/c_old" "$TMP/vol_legacy_online" "$TMP/vol_legacy_online/.runpod-marimo-seeded-old"
test -f "$TMP/vol_legacy_online/.runpod-marimo-seed-format-v2"
uv sync --cache-dir "$TMP/vol_legacy_online" --default-index "$INDEX_URL" --offline --script "$TMP/nb2.py" >/dev/null 2>&1

# 4. Volume populated online (no legacy .runpod-marimo-seeded-* marker) with a
# fresher simple-v* snapshot must NOT be downgraded by an older image.
mkdir -p "$TMP/vol_online"
for b in "$TMP/c_new"/{archive-v0,wheels-v*,simple-v*,sdists-v*,interpreter-v*}; do
    [[ -d "$b" ]] || continue
    cp -R -- "$b" "$TMP/vol_online/"
done
find "$TMP/vol_online"/simple-v* -type f -exec touch -d '2026-01-01 00:00:00 UTC' {} +
"$SEED_SCRIPT" "$TMP/c_old" "$TMP/vol_online" "$TMP/vol_online/.runpod-marimo-seeded-old"
uv sync --cache-dir "$TMP/vol_online" --default-index "$INDEX_URL" --offline --script "$TMP/nb2.py" >/dev/null 2>&1

# 5. Concurrent seeders (older + newer racing on a shared cache) serialize via
# flock and leave the newer snapshot intact.
mkdir -p "$TMP/vol_conc"
"$SEED_SCRIPT" "$TMP/c_old" "$TMP/vol_conc" "$TMP/vol_conc/.runpod-marimo-seeded-old" &
pid1=$!
"$SEED_SCRIPT" "$TMP/c_new" "$TMP/vol_conc" "$TMP/vol_conc/.runpod-marimo-seeded-new" &
pid2=$!
wait "$pid1"
wait "$pid2"
uv sync --cache-dir "$TMP/vol_conc" --default-index "$INDEX_URL" --offline --script "$TMP/nb2.py" >/dev/null 2>&1
uv sync --cache-dir "$TMP/vol_conc" --default-index "$INDEX_URL" --offline --script "$TMP/nb1.py" >/dev/null 2>&1

# 6. Interrupted seeding recovery: partial archive-v0, no marker, abandoned
# staging directory older than 60 minutes.
mkdir -p "$TMP/vol_int/archive-v0" "$TMP/vol_int/.runpod-marimo-seed.abandoned"
touch -d '2 hours ago' "$TMP/vol_int/.runpod-marimo-seed.abandoned"
for entry in "$TMP/c_new"/archive-v0/*; do
    [[ -e "$entry" ]] || continue
    cp -R -- "$entry" "$TMP/vol_int/archive-v0/"
    break
done
"$SEED_SCRIPT" "$TMP/c_new" "$TMP/vol_int" "$TMP/vol_int/.runpod-marimo-seeded-recovered"
test -f "$TMP/vol_int/.runpod-marimo-seeded-recovered"
test ! -e "$TMP/vol_int/.runpod-marimo-seed.abandoned"
if compgen -G "$TMP/vol_int/.runpod-marimo-seed.*" >/dev/null; then
    echo "error: leftover staging dir in $TMP/vol_int" >&2
    exit 1
fi
uv sync --cache-dir "$TMP/vol_int" --default-index "$INDEX_URL" --offline --script "$TMP/nb2.py" >/dev/null 2>&1

echo "seed_uv_cache.sh unit tests passed"
