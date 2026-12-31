#!/usr/bin/env bash
set -euo pipefail

# Builds native/TinyASR/TinyASR.xcframework from a pinned dkaraush/tinyasr commit
# with macOS arm64 static library and strict symbol isolation so internal Rust std
# symbols (such as _rust_eh_personality) never collide with FluidAudio's
# libtext_processing_rs.a under SwiftPM's --build-system native linker.

TINYASR_REPO="${TINYASR_REPO:-https://github.com/dkaraush/tinyasr.git}"
TINYASR_COMMIT="${TINYASR_COMMIT:-ded454fb883c967cbb970a866170ada4b7f85fc9}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
OUTPUT_DIR="$REPO_ROOT/native/TinyASR/TinyASR.xcframework"
LICENSE_DST="$REPO_ROOT/native/TinyASR/LICENSE"
APP_LICENSE_DST="$REPO_ROOT/native/MuesliNative/Sources/MuesliNativeApp/Resources/Licenses/TinyASR-Apache-2.0.txt"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/tinyasr-macos-build.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

echo "Cloning $TINYASR_REPO @ $TINYASR_COMMIT (sparse, excluding models/)..."
git clone --filter=blob:none --no-checkout --sparse "$TINYASR_REPO" "$WORK_DIR/src"
git -C "$WORK_DIR/src" sparse-checkout set --no-cone Cargo.toml LICENSE README.md include src
git -C "$WORK_DIR/src" fetch --depth 1 origin "$TINYASR_COMMIT"
git -C "$WORK_DIR/src" checkout --detach "$TINYASR_COMMIT"

cd "$WORK_DIR/src"

export MACOSX_DEPLOYMENT_TARGET=14.2

# Requires:
#   - Rust with rust-src component (for -Z build-std=std,panic_abort so std emits
#     zero _rust_eh_personality references and stays within arm64 Mach-O's 3-routine
#     compact unwind limit alongside FluidAudio's libtext_processing_rs.a).

echo "Building aarch64-apple-darwin (std + panic_abort)..."
RUSTC_BOOTSTRAP=1 RUSTFLAGS="-C panic=abort" \
  cargo build --release --features c-api \
  -Z build-std=std,panic_abort \
  --target aarch64-apple-darwin

RAW_LIB="target/aarch64-apple-darwin/release/libtinyasr.a"

echo "Verifying zero eh_personality symbols in raw archive..."
EH_SYMBOLS="$(nm "$RAW_LIB" 2>/dev/null | grep "eh_personality" || true)"
if [[ -n "$EH_SYMBOLS" ]]; then
  echo "ERROR: eh_personality still present in $RAW_LIB" >&2
  echo "$EH_SYMBOLS" >&2
  exit 1
fi

echo "Extracting public C API symbols..."
nm -gU "$RAW_LIB" \
  | awk '$2 ~ /^[TDBSC]$/ && $3 ~ /^_tiny(asr|lid)_/ { print $3 }' \
  | sort -u > "$WORK_DIR/exported_symbols.txt"
test -s "$WORK_DIR/exported_symbols.txt"

echo "Localizing internal Rust symbols..."
MACOS_SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
ld -r -all_load -arch arm64 \
  -platform_version macos "$MACOSX_DEPLOYMENT_TARGET" "$MACOS_SDK_VERSION" \
  "$RAW_LIB" \
  -exported_symbols_list "$WORK_DIR/exported_symbols.txt" \
  -o "$WORK_DIR/tinyasr_localized.o"
libtool -static -o "$WORK_DIR/libtinyasr.a" "$WORK_DIR/tinyasr_localized.o"
strip -S -x "$WORK_DIR/libtinyasr.a"

echo "Verifying exported symbol isolation..."
LEAKED="$(nm -gU "$WORK_DIR/libtinyasr.a" | awk '$2 ~ /^[TDBSC]$/ && $3 !~ /^_tiny(asr|lid)_/')"
if [[ -n "$LEAKED" ]]; then
  echo "ERROR: Unexpected global symbols leaked from libtinyasr.a:" >&2
  echo "$LEAKED" >&2
  exit 1
fi

EXPORTED_SYMBOLS="$(nm -gU "$WORK_DIR/libtinyasr.a" | awk '$2 ~ /^[TDBSC]$/ { print $3 }')"
for required in _tinyasr_version _tinyasr_load_file _tinylid_load; do
  if ! printf '%s\n' "$EXPORTED_SYMBOLS" | grep -qx "$required"; then
    echo "ERROR: Required symbol $required missing from libtinyasr.a" >&2
    exit 1
  fi
done

mkdir -p "$WORK_DIR/headers"
cp include/tinyasr.h include/tinylid.h "$WORK_DIR/headers/"
cat > "$WORK_DIR/headers/module.modulemap" <<'EOF'
module CTinyASR {
    header "tinyasr.h"
    header "tinylid.h"
    export *
}
EOF

rm -rf "$OUTPUT_DIR"
xcodebuild -create-xcframework \
  -library "$WORK_DIR/libtinyasr.a" -headers "$WORK_DIR/headers" \
  -output "$OUTPUT_DIR"

cp LICENSE "$LICENSE_DST"
mkdir -p "$(dirname "$APP_LICENSE_DST")"
cp LICENSE "$APP_LICENSE_DST"

echo "Built $OUTPUT_DIR:"
du -sh "$OUTPUT_DIR" "$OUTPUT_DIR"/*/libtinyasr.a
echo "Exported symbols count: $(wc -l < "$WORK_DIR/exported_symbols.txt")"
