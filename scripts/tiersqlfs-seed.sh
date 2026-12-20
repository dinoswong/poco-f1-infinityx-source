#!/usr/bin/env bash
set -euo pipefail

# Stream an Android ROM source tree into TierSQLFS plaintext Solid Zstd packs
# uploaded directly to a GitHub Release via tiersqlfs-http-blobd.
#
# Required env:
#   GITHUB_TOKEN       GitHub token with contents:write
#   GITHUB_REPO        e.g. dinoswong/poco-f1-infinityx-builder
#   SNAPSHOT_TAG       e.g. src-<manifest-hash>
#   SRC_DIR            e.g. /build/rom
# Optional env:
#   WORK_DIR           default /build/seed-work
#   TOOLS_DIR          default /usr/local/bin
#   ZSTD_LEVEL         default 3
#   LISTEN_PORT        default 18080

: "${GITHUB_TOKEN:?GITHUB_TOKEN is required}"
: "${GITHUB_REPO:?GITHUB_REPO is required}"
: "${SNAPSHOT_TAG:?SNAPSHOT_TAG is required}"
: "${SRC_DIR:?SRC_DIR is required}"

WORK_DIR="${WORK_DIR:-/build/seed-work}"
TOOLS_DIR="${TOOLS_DIR:-/usr/local/bin}"
ZSTD_LEVEL="${ZSTD_LEVEL:-3}"
PACK_SIZE_MB="${PACK_SIZE_MB:-512}"
LISTEN_PORT="${LISTEN_PORT:-18080}"

mkdir -p "$WORK_DIR/spool" "$WORK_DIR/local-packs" "$WORK_DIR/verify-mnt" "$WORK_DIR/verify-cache" "$WORK_DIR/verify-t3"

GW_PID=""
TOKEN_FILE=""
cleanup() {
  sudo fusermount3 -u "$WORK_DIR/verify-mnt" 2>/dev/null || true
  if [ -n "$GW_PID" ]; then
    kill "$GW_PID" 2>/dev/null || true
    wait "$GW_PID" 2>/dev/null || true
  fi
  if [ -n "$TOKEN_FILE" ]; then
    rm -f "$TOKEN_FILE" "$WORK_DIR/tiersqlfs.toml"
  fi
}
trap cleanup EXIT

health_check() {
  if [ -n "$TOKEN_FILE" ]; then
    # Feed header via stdin (-H @-) so the ephemeral token never appears in argv/ps.
    { printf 'Authorization: Bearer '; cat "$TOKEN_FILE"; printf '\n'; } \
      | curl -fsS -H @- "http://127.0.0.1:${LISTEN_PORT}/health" >/dev/null 2>&1
  else
    curl -fsS "http://127.0.0.1:${LISTEN_PORT}/health" >/dev/null 2>&1
  fi
}

echo "=== [1/6] Preparing RO mountpoint placeholders & pruning unused host prebuilts ==="
mkdir -p "$SRC_DIR/vendor/infinity-priv/keys" "$SRC_DIR/out"
rm -f "$SRC_DIR/device/xiaomi/beryllium/vendorsetup.sh"
if [ -f "$SRC_DIR/device/xiaomi/beryllium/lineage_beryllium.mk" ] && [ ! -f "$SRC_DIR/device/xiaomi/beryllium/infinity_beryllium.mk" ]; then
  cp "$SRC_DIR/device/xiaomi/beryllium/lineage_beryllium.mk" "$SRC_DIR/device/xiaomi/beryllium/infinity_beryllium.mk"
fi
# Prune macOS host prebuilts unused on Linux x86_64 runners
find "$SRC_DIR/prebuilts" -maxdepth 4 -type d -name 'darwin-x86' -exec rm -rf {} + 2>/dev/null || true

echo "=== [2/6] Generating 3-tier locality-sorted NUL filelist (build defs -> toolchains -> sources) ==="
python3 - "$SRC_DIR" "$WORK_DIR/filelist.nul" <<'PYEOF'
import os, sys

src_root = os.path.abspath(sys.argv[1])
out_path = sys.argv[2]

tier1 = []  # Soong/Make/Blueprint definitions -> concentrated into pack-1..3
tier2 = []  # Host toolchains -> concentrated next for fast exec/warmup
tier3 = []  # Everything else
empty_dirs = []

t1_prefixes = ("build/soong/", "build/blueprint/", "build/make/")
t2_prefixes = (
    "prebuilts/build-tools/",
    "prebuilts/go/",
    "prebuilts/clang/host/linux-x86/",
    "prebuilts/jdk/",
    "prebuilts/rust/",
)

def classify(rel: str) -> int:
    base = os.path.basename(rel)
    if base in ("Android.bp", "Android.mk", "BUILD", "BUILD.bazel") or base.endswith((".mk", ".bp", ".bzl")):
        return 1
    if rel.startswith(t1_prefixes):
        return 1
    if rel.startswith(t2_prefixes):
        return 2
    return 3

count = 0
for dirpath, dirnames, filenames in os.walk(src_root, topdown=True, followlinks=False):
    dirnames.sort()
    filenames.sort()
    rel_dir = os.path.relpath(dirpath, src_root)
    if rel_dir == ".":
        rel_dir = ""
    # Preserve empty directories (especially out/ and vendor/infinity-priv/keys/)
    if not dirnames and not filenames and rel_dir:
        empty_dirs.append(rel_dir)
    # Handle symlinks to directories (os.walk puts them in dirnames when followlinks=False)
    real_subdirs = []
    for d in dirnames:
        full = os.path.join(dirpath, d)
        rel = f"{rel_dir}/{d}" if rel_dir else d
        if os.path.islink(full):
            c = classify(rel)
            (tier1 if c == 1 else tier2 if c == 2 else tier3).append(rel)
            count += 1
        else:
            real_subdirs.append(d)
    dirnames[:] = real_subdirs

    for fn in filenames:
        rel = f"{rel_dir}/{fn}" if rel_dir else fn
        c = classify(rel)
        (tier1 if c == 1 else tier2 if c == 2 else tier3).append(rel)
        count += 1

with open(out_path, "wb") as f:
    for group in (tier1, tier2, tier3, empty_dirs):
        for item in group:
            f.write(item.encode("utf-8", "surrogateescape") + b"\0")

print(
    f"Sorted filelist: tier1={len(tier1)} tier2={len(tier2)} tier3={len(tier3)} "
    f"empty_dirs={len(empty_dirs)} total_entries={count + len(empty_dirs)}"
)
PYEOF

echo "=== [3/6] Starting tiersqlfs-http-blobd in GitHub Release Seed Upload mode ($SNAPSHOT_TAG) ==="
BLOBD_AUTH_ARGS=()
TOML_TOKEN_LINE=""
if "$TOOLS_DIR/tiersqlfs-http-blobd" --help 2>&1 | grep -q -- '--token-file'; then
  TOKEN_FILE="$(mktemp "$WORK_DIR/blobd-token.XXXXXX")"
  chmod 600 "$TOKEN_FILE"
  python3 -c 'import secrets; print(secrets.token_hex(32), end="")' > "$TOKEN_FILE"
  BLOBD_AUTH_ARGS=(--token-file "$TOKEN_FILE")
  TOML_TOKEN_LINE="token = \"$(cat "$TOKEN_FILE")\""
fi

install -m 600 /dev/null "$WORK_DIR/tiersqlfs.toml"
{
  cat <<EOF
[cold]
cold_dir = "$WORK_DIR/local-packs"

[remote_nodes.github]
enabled = true
url = "http://127.0.0.1:${LISTEN_PORT}"
encrypt = false
coalesce_bytes = 524288
local_cache_dir = "$WORK_DIR/verify-t3"
local_cache_mb = 512
timeout_ms = 600000
EOF
  if [ -n "$TOML_TOKEN_LINE" ]; then
    printf '%s\n' "$TOML_TOKEN_LINE"
  fi
} > "$WORK_DIR/tiersqlfs.toml"
chmod 600 "$WORK_DIR/tiersqlfs.toml"

"$TOOLS_DIR/tiersqlfs-http-blobd" \
  --listen "127.0.0.1:${LISTEN_PORT}" \
  --github-repo "$GITHUB_REPO" \
  --github-tag "$SNAPSHOT_TAG" \
  --manifest "$WORK_DIR/manifest.json" \
  --spool-dir "$WORK_DIR/spool" \
  --cache-dir "$WORK_DIR/verify-cache" \
  --cache-max-mb 512 \
  --threads 16 \
  ${BLOBD_AUTH_ARGS[@]+"${BLOBD_AUTH_ARGS[@]}"} \
  > "$WORK_DIR/http-blobd.log" 2>&1 &
GW_PID=$!

for _ in $(seq 1 30); do
  if health_check; then
    break
  fi
  sleep 0.5
done
health_check

echo "=== [4/6] Streaming sorted tar (no --sparse!) into TierSQLFS -> GitHub Release Assets ==="
tar -C "$SRC_DIR" --no-recursion --null -cf - -T "$WORK_DIR/filelist.nul" \
  | "$TOOLS_DIR/tiersqlfs-ctl" \
      --hot-db "$WORK_DIR/meta.db" \
      --conf "$WORK_DIR/tiersqlfs.toml" \
      import-tar - \
      --remote github \
      --zstd-level "$ZSTD_LEVEL" \
      --pack-size-mb "$PACK_SIZE_MB" \
      --lock "$WORK_DIR/tiersqlfs.lock" \
      --mount-sock "$WORK_DIR/none.sock"

echo "=== [5/6] Canary RO FUSE verification (placeholders, symlinks, +x execve) ==="
sudo "$TOOLS_DIR/tiersqlfs-mount" \
  --hot-db "$WORK_DIR/meta.db" \
  --policy "$WORK_DIR/tiersqlfs.toml" \
  --mount-sock "$WORK_DIR/mount.sock" \
  --read-cids "$WORK_DIR/read_cids.bin" \
  --compile-profile \
  --preload-limit 8192 \
  --lru-mb 16 \
  --compressed-cache-mb 0 \
  --ro-cache-mb 0 \
  "$WORK_DIR/verify-mnt" &
for _ in $(seq 1 40); do
  mountpoint -q "$WORK_DIR/verify-mnt" && break
  sleep 0.25
done
mountpoint -q "$WORK_DIR/verify-mnt"

test -d "$WORK_DIR/verify-mnt/out"
test -d "$WORK_DIR/verify-mnt/vendor/infinity-priv/keys"
test -f "$WORK_DIR/verify-mnt/device/xiaomi/beryllium/infinity_beryllium.mk"
# Verify execve on a prebuilt host binary directly from RO FUSE
CLANG_BIN="$(find "$WORK_DIR/verify-mnt/prebuilts/clang/host/linux-x86" -maxdepth 3 -type f -name 'clang' 2>/dev/null | head -n 1 || true)"
if [ -n "$CLANG_BIN" ]; then
  "$CLANG_BIN" --version | head -n 2
fi
sudo fusermount3 -u "$WORK_DIR/verify-mnt"

echo "=== [6/6] Compressing meta.db and uploading meta.db.zst + manifest.json to $SNAPSHOT_TAG ==="
zstd -9 -T0 -f "$WORK_DIR/meta.db" -o "$WORK_DIR/meta.db.zst"
ls -lh "$WORK_DIR/meta.db" "$WORK_DIR/meta.db.zst" "$WORK_DIR/manifest.json"
gh release upload "$SNAPSHOT_TAG" \
  "$WORK_DIR/meta.db.zst" \
  "$WORK_DIR/manifest.json" \
  -R "$GITHUB_REPO" \
  --clobber

echo "=== SEED COMPLETE: tag=$SNAPSHOT_TAG ==="
