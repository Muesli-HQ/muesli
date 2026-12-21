#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/scripts/muesli_spm_cache.sh"
source "$ROOT/scripts/localvqe_runtime.sh"
source "$ROOT/scripts/muesli_build_badge.sh"
PACKAGE_DIR="$ROOT/native/MuesliNative"
DIST_DIR="$ROOT/dist-native"
INSTALL_DIR="${MUESLI_INSTALL_DIR:-/Applications}"
BUILD_CONFIG="${1:-release}"
APP_BINARY="MuesliNativeApp"
CLI_BINARY="muesli-cli"
APP_NAME="${MUESLI_APP_NAME:-Muesli}"
DEFAULT_APP_DISPLAY_NAME="${APP_NAME/#Muesli/muesli}"
APP_DISPLAY_NAME="${MUESLI_DISPLAY_NAME:-$DEFAULT_APP_DISPLAY_NAME}"
APP_BUNDLE_NAME="${MUESLI_APP_BUNDLE_NAME:-$APP_NAME.app}"
APP_EXECUTABLE_NAME="${MUESLI_EXECUTABLE_NAME:-Muesli}"
APP_SUPPORT_DIR_NAME="${MUESLI_SUPPORT_DIR_NAME:-$APP_NAME}"
BUILD_BADGE="${MUESLI_BUILD_BADGE-$(muesli_build_badge_label "$APP_NAME")}"
BUNDLE_ID="${MUESLI_BUNDLE_ID:-com.muesli.app}"
TELEMETRYDECK_APP_ID="${MUESLI_TELEMETRYDECK_APP_ID:-}"
TELEMETRY_CHANNEL="${MUESLI_TELEMETRY_CHANNEL:-unconfigured}"
RELEASE_CHANNEL="${MUESLI_RELEASE_CHANNEL:-stable}"
PLUS_PREVIEW_ENABLED=false
if [[ "${MUESLI_PLUS_PREVIEW:-0}" == "1" ]]; then
  case "$BUNDLE_ID" in
    com.muesli.plus.preview|com.muesli.dev.c) PLUS_PREVIEW_ENABLED=true ;;
    com.muesli.app)
      [[ "$RELEASE_CHANNEL" == "alpha" ]] || { echo "Plus Preview requires the alpha channel for the stable app identity." >&2; exit 2; }
      PLUS_PREVIEW_ENABLED=true ;;
    *) echo "Plus Preview requires a preview bundle, dev lane C, or alpha channel." >&2; exit 2 ;;
  esac
fi
DEFAULT_APP_VERSION="0.8.9"
APP_VERSION="${MUESLI_BUILD_VERSION:-$DEFAULT_APP_VERSION}"
APP_BUNDLE_VERSION="${MUESLI_BUNDLE_VERSION:-$APP_VERSION}"
APP_SHORT_VERSION="${MUESLI_SHORT_VERSION:-$APP_VERSION}"
SPARKLE_FEED_URL="${MUESLI_SPARKLE_FEED_URL-https://muesli-hq.github.io/muesli/appcast.xml}"
SPARKLE_EDKEY="${MUESLI_SPARKLE_EDKEY-ok9CQBJ3f0MJ2GXuGBubc6VyeWyb5exmqP2b9DceqH4=}"
case "$RELEASE_CHANNEL" in
  stable) ;;
  alpha)
    source "$ROOT/scripts/muesli_alpha_channel.sh"
    muesli_alpha_configure "$APP_VERSION" "$ROOT"
    [[ "$APP_NAME" == Muesli && "$APP_BUNDLE_NAME" == Muesli.app &&
       "$APP_EXECUTABLE_NAME" == Muesli && "$BUNDLE_ID" == com.muesli.app &&
       "$APP_SUPPORT_DIR_NAME" == Muesli && "$BUILD_BADGE" == ALPHA &&
       "$INSTALL_DIR" == "$ALPHA_INSTALL_DIR" &&
       "$SPARKLE_FEED_URL" == "$ALPHA_FEED_URL" &&
       "$SPARKLE_EDKEY" == ok9CQBJ3f0MJ2GXuGBubc6VyeWyb5exmqP2b9DceqH4= &&
       "$APP_BUNDLE_VERSION" == "$ALPHA_BUILD_VERSION" && "$APP_SHORT_VERSION" == "$APP_VERSION" ]] ||
      { echo "Use release-alpha.sh for the correct staging path, app identity, badge, feed and version." >&2; exit 2; }
    ;;
  *) echo "Unknown release channel: $RELEASE_CHANNEL" >&2; exit 2 ;;
esac
STAGED_APP_DIR="$DIST_DIR/$APP_BUNDLE_NAME"
APP_DIR="$INSTALL_DIR/$APP_BUNDLE_NAME"
DEFAULT_SIGN_IDENTITY="Developer ID Application: Pranav Hari Guruvayurappan (58W55QJ567)"
SIGN_IDENTITY="${MUESLI_SIGN_IDENTITY:-$DEFAULT_SIGN_IDENTITY}"
SKIP_SIGN="${MUESLI_SKIP_SIGN:-0}"
PROVISIONING_PROFILE="${MUESLI_PROVISIONING_PROFILE:-}"
CODESIGN_TIMESTAMP="${MUESLI_CODESIGN_TIMESTAMP:---timestamp}"
if [[ "$CODESIGN_TIMESTAMP" == "none" ]]; then
  CODESIGN_TIMESTAMP="--timestamp=none"
fi
BUNDLE_THIN_ARCH="${MUESLI_BUNDLE_THIN_ARCH:-arm64}"
# Compile path switch: xcodebuild against native/MuesliXcode (1) vs plain
# `swift build` (0). Only the xcodebuild path generates
# Contents/Resources/Metadata.appintents (App Intents metadata extraction
# runs for real Xcode Application targets, not SwiftPM executables), so all
# shipped builds — release.sh, release-preprod.sh, release-alpha.sh — pin
# this to 1, and dev-test.sh defaults to 1. The script-level default stays 0
# so bare contributor invocations don't require xcodegen; set
# MUESLI_USE_XCODE_BUILD=1 explicitly when testing Shortcuts by hand.
USE_XCODE_BUILD="${MUESLI_USE_XCODE_BUILD:-0}"
XCODE_PROJECT_DIR="$ROOT/native/MuesliXcode"
XCODE_PRODUCT_NAME="Muesli"

thin_macho_to_bundle_arch() {
  local binary="$1"
  [[ -n "$BUNDLE_THIN_ARCH" ]] || return 0
  [[ -f "$binary" ]] || return 0

  local info
  info="$(lipo -info "$binary" 2>/dev/null || true)"
  [[ "$info" == *"Architectures in the fat file"* ]] || return 0
  [[ "$info" == *" $BUNDLE_THIN_ARCH"* ]] || {
    echo "Warning: $binary does not contain $BUNDLE_THIN_ARCH; leaving universal binary unchanged." >&2
    return 0
  }

  local tmp="${binary}.thin"
  lipo "$binary" -thin "$BUNDLE_THIN_ARCH" -output "$tmp"
  chmod +x "$tmp"
  mv "$tmp" "$binary"
}

macho_uuids() {
  xcrun dwarfdump --uuid "$1" 2>/dev/null | awk '{print $2}' | sort
}

# Keep a dSYM whose UUID matches the shipped binary, then strip with the given
# flags. A mismatch fails the build, because only the dSYM can add what was
# stripped back to a crash report.
# Archives are named by UUID: rebuilding a version, or a failed build, never
# removes the symbols of a binary that may already be on someone's Mac.
archive_symbols_and_strip() {
  local built="$1" staged="$2" strip_flags="$3" prebuilt_dsym="${4:-}"
  local name uuids partial dsym
  name="$(basename "$staged")"
  uuids="$(macho_uuids "$staged")"
  dsym="$DSYM_DIR/$name-${uuids//$'\n'/_}.dSYM"
  partial="$DSYM_DIR/.partial-$name.dSYM"

  mkdir -p "$DSYM_DIR"
  rm -rf "${partial:?}"
  if [[ -n "$prebuilt_dsym" && -d "$prebuilt_dsym" ]]; then
    ditto "$prebuilt_dsym" "$partial"
  else
    xcrun dsymutil "$built" -o "$partial"
  fi

  if [[ -z "$uuids" || "$uuids" != "$(macho_uuids "$partial")" ]]; then
    rm -rf "${partial:?}"
    echo "ERROR: debug symbols for $name are missing or do not match; refusing to strip." >&2
    exit 1
  fi
  rm -rf "${dsym:?}"
  mv "$partial" "$dsym"
  xcrun strip "$strip_flags" "$staged"
}

if [[ -n "$TELEMETRYDECK_APP_ID" && ! "$TELEMETRYDECK_APP_ID" =~ ^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$ ]]; then
  echo "Invalid MUESLI_TELEMETRYDECK_APP_ID: expected a UUID." >&2
  exit 2
fi
case "$TELEMETRY_CHANNEL" in
  production|preprod|dev|canary|unconfigured) ;;
  *)
    echo "Invalid MUESLI_TELEMETRY_CHANNEL: $TELEMETRY_CHANNEL" >&2
    exit 2
    ;;
esac
if [[ -n "$TELEMETRYDECK_APP_ID" && "$TELEMETRY_CHANNEL" == "unconfigured" ]]; then
  echo "MUESLI_TELEMETRY_CHANNEL is required when telemetry is enabled." >&2
  exit 2
fi
if [[ -z "$TELEMETRYDECK_APP_ID" && "$TELEMETRY_CHANNEL" != "unconfigured" ]]; then
  echo "MUESLI_TELEMETRYDECK_APP_ID is required for channel $TELEMETRY_CHANNEL." >&2
  exit 2
fi

SWIFT_BUILD_ARGS=(--package-path "$PACKAGE_DIR" -c "$BUILD_CONFIG")
if [[ -n "${MUESLI_SWIFTPM_BUILD_SYSTEM:-}" ]]; then
  SWIFT_BUILD_ARGS+=(--build-system "$MUESLI_SWIFTPM_BUILD_SYSTEM")
fi
if DEV_SLOT="$(muesli_dev_slot "$APP_NAME")" || [[ "$BUILD_CONFIG" == debug ]]; then
  DEV_SLOT="${DEV_SLOT:-default}"
  muesli_lock_slot "$DEV_SLOT"
  if muesli_spm_scratch_disabled; then
    CACHE_BASE="$(muesli_default_spm_cache_root)/lanes/$DEV_SLOT"
  else
    CACHE_BASE="$(muesli_slot_path "$DEV_SLOT")"
  fi
  XCODE_BASE="$CACHE_BASE"
else
  CACHE_BASE="$(muesli_resolve_spm_scratch_path release)"
  XCODE_BASE="$(muesli_default_spm_cache_root)/release"
fi
if ! muesli_spm_scratch_disabled; then
  SWIFTPM_SCRATCH_PATH="$CACHE_BASE"
  mkdir -p "$SWIFTPM_SCRATCH_PATH"
  SWIFT_BUILD_ARGS+=(--scratch-path "$SWIFTPM_SCRATCH_PATH")
  echo "Using SwiftPM scratch path: $SWIFTPM_SCRATCH_PATH"
fi

mkdir -p "$DIST_DIR"

XCODE_APP_DIR=""
if [[ "$USE_XCODE_BUILD" == "1" ]]; then
  if ! command -v xcodegen >/dev/null 2>&1; then
    echo "MUESLI_USE_XCODE_BUILD=1 requires xcodegen. Install with: brew install xcodegen" >&2
    exit 1
  fi

  XCODE_CONFIG="Debug"
  [[ "$BUILD_CONFIG" == "release" ]] && XCODE_CONFIG="Release"

  XCODE_DERIVED_DATA="${MUESLI_XCODEBUILD_DERIVED_DATA:-$XCODE_BASE/xcodebuild/$APP_NAME-$BUILD_CONFIG}"
  mkdir -p "$XCODE_DERIVED_DATA"

  echo "Generating Xcode project (xcodegen)..."
  (cd "$XCODE_PROJECT_DIR" && xcodegen generate)

  echo "Building app target via xcodebuild ($XCODE_CONFIG)..."
  set +e
  plugin_validation_args=()
  if [[ "${MUESLI_TRUST_PACKAGE_PLUGINS:-0}" == "1" ]]; then
    plugin_validation_args=(-skipPackagePluginValidation)
  fi
  performance_args=()
  if [[ "${MUESLI_PROFILE_OPTIMIZED:-0}" == "1" ]]; then
    performance_args=(SWIFT_OPTIMIZATION_LEVEL=-O GCC_OPTIMIZATION_LEVEL=3)
  fi
  xcodebuild build ${plugin_validation_args[@]+"${plugin_validation_args[@]}"} ${performance_args[@]+"${performance_args[@]}"} \
    -project "$XCODE_PROJECT_DIR/MuesliXcode.xcodeproj" \
    -scheme Muesli \
    -configuration "$XCODE_CONFIG" \
    -destination 'platform=macOS' \
    -skipMacroValidation \
    -derivedDataPath "$XCODE_DERIVED_DATA"
  status=$?
  set -e

  if [[ $status -ne 0 ]]; then
    echo "xcodebuild failed." >&2
    exit $status
  fi

  XCODE_APP_DIR="$XCODE_DERIVED_DATA/Build/Products/$XCODE_CONFIG/$XCODE_PRODUCT_NAME.app"
  if [[ ! -d "$XCODE_APP_DIR" ]]; then
    echo "xcodebuild reported success but $XCODE_APP_DIR is missing." >&2
    exit 1
  fi
else
  set +e
  swift build "${SWIFT_BUILD_ARGS[@]}" --product "$APP_BINARY"
  status=$?
  set -e

  if [[ $status -ne 0 ]]; then
    echo "Swift build failed." >&2
    exit $status
  fi
fi

set +e
swift build "${SWIFT_BUILD_ARGS[@]}" --product "$CLI_BINARY"
status=$?
set -e

if [[ $status -ne 0 ]]; then
  echo "Swift CLI build failed." >&2
  exit $status
fi

BIN_DIR="$(swift build "${SWIFT_BUILD_ARGS[@]}" --show-bin-path)"
CLI_BIN="$BIN_DIR/$CLI_BINARY"
if [[ "$USE_XCODE_BUILD" == "1" ]]; then
  APP_BIN="$XCODE_APP_DIR/Contents/MacOS/$XCODE_PRODUCT_NAME"
else
  APP_BIN="$BIN_DIR/$APP_BINARY"
fi

rm -rf "$STAGED_APP_DIR"
mkdir -p "$STAGED_APP_DIR/Contents/MacOS" "$STAGED_APP_DIR/Contents/Resources" "$STAGED_APP_DIR/Contents/Frameworks"

cp "$APP_BIN" "$STAGED_APP_DIR/Contents/MacOS/$APP_EXECUTABLE_NAME"
chmod +x "$STAGED_APP_DIR/Contents/MacOS/$APP_EXECUTABLE_NAME"
cp "$CLI_BIN" "$STAGED_APP_DIR/Contents/MacOS/$CLI_BINARY"
chmod +x "$STAGED_APP_DIR/Contents/MacOS/$CLI_BINARY"

if [[ "$BUILD_CONFIG" == "release" ]]; then
  DSYM_DIR="${MUESLI_DSYM_DIR:-$DIST_DIR/dSYMs/$APP_NAME-$APP_BUNDLE_VERSION}"
  APP_DSYM=""
  [[ "$USE_XCODE_BUILD" == "1" ]] && APP_DSYM="$XCODE_APP_DIR.dSYM"
  # The app keeps its function names, so users can read their own crash reports.
  # The CLI drops them, which saves about 100 MB.
  archive_symbols_and_strip "$APP_BIN" "$STAGED_APP_DIR/Contents/MacOS/$APP_EXECUTABLE_NAME" -S "$APP_DSYM"
  archive_symbols_and_strip "$CLI_BIN" "$STAGED_APP_DIR/Contents/MacOS/$CLI_BINARY" -rSTx
  echo "Stripped release binaries. Debug symbols: $DSYM_DIR"
fi

# In xcodebuild mode, frameworks/dylibs come from $XCODE_APP_DIR/Contents/Frameworks
# below instead — $BIN_DIR is SwiftPM's shared scratch path and may hold stale
# artifacts from an earlier non-xcodebuild build, which would otherwise get
# duplicated alongside the fresh xcodebuild output.
if [[ "$USE_XCODE_BUILD" != "1" ]]; then
  # Bundle SwiftPM-linked frameworks (rpath is @loader_path, so they go next to the binary)
  for framework in "$BIN_DIR"/*.framework; do
    [[ -d "$framework" ]] || continue
    ditto "$framework" "$STAGED_APP_DIR/Contents/MacOS/$(basename "$framework")"
  done

  # Bundle SwiftPM-linked loose dynamic libraries, including binary targets that
  # ship as dylibs instead of frameworks.
  for dylib in "$BIN_DIR"/*.dylib; do
    [[ -f "$dylib" ]] || continue
    [[ "$(basename "$dylib")" == libCLiteRTLM_mac.dylib ]] && continue
    target="$STAGED_APP_DIR/Contents/MacOS/$(basename "$dylib")"
    cp -RL "$dylib" "$target"
    thin_macho_to_bundle_arch "$target"
  done
fi

# Bundle SPM resource bundles (CoreML models, privacy manifests, etc.). In
# xcodebuild mode these come from $XCODE_APP_DIR below instead, for the same
# staleness reason as the frameworks/dylibs above.
if [[ "$USE_XCODE_BUILD" != "1" ]]; then
  for bundle in "$BIN_DIR"/*.bundle; do
    [[ -d "$bundle" ]] || continue
    ditto "$bundle" "$STAGED_APP_DIR/Contents/Resources/$(basename "$bundle")"
  done
fi

if [[ "$USE_XCODE_BUILD" == "1" ]]; then
  # xcodebuild embeds package-product frameworks/dylibs in Contents/Frameworks
  # (not the SwiftPM-style loose Contents/MacOS layout above); project.yml
  # sets LD_RUNPATH_SEARCH_PATHS to include both locations so the binary
  # finds them either way.
  if [[ -d "$XCODE_APP_DIR/Contents/Frameworks" ]]; then
    ditto "$XCODE_APP_DIR/Contents/Frameworks" "$STAGED_APP_DIR/Contents/Frameworks"
    while IFS= read -r -d '' binary; do
      thin_macho_to_bundle_arch "$binary"
    done < <(find "$STAGED_APP_DIR/Contents/Frameworks" -type f -print0)
  fi
  for bundle in "$XCODE_APP_DIR/Contents/Resources"/*.bundle; do
    [[ -d "$bundle" ]] || continue
    ditto "$bundle" "$STAGED_APP_DIR/Contents/Resources/$(basename "$bundle")"
  done
  # App Intents metadata: what makes the app's Shortcuts/Siri/Spotlight
  # actions discoverable. Only produced by a real Xcode Application target.
  if [[ -d "$XCODE_APP_DIR/Contents/Resources/Metadata.appintents" ]]; then
    ditto "$XCODE_APP_DIR/Contents/Resources/Metadata.appintents" "$STAGED_APP_DIR/Contents/Resources/Metadata.appintents"
  else
    echo "xcodebuild succeeded but Metadata.appintents was not produced." >&2
    exit 1
  fi
fi

# Bundle LocalVQE runtime (default meeting AEC). The .gguf model is committed;
# the shared libraries under LocalVQE/lib/ are gitignored and produced by
# scripts/build_localvqe.sh. Without them the app silently falls back to DTLN.
LOCALVQE_LIB_DIR="${MUESLI_LOCALVQE_LIB_DIR:-$ROOT/native/MuesliNative/LocalVQE/lib}"
ALLOW_MISSING_LOCALVQE="${MUESLI_ALLOW_MISSING_LOCALVQE:-0}"
REQUIRE_LOCALVQE="${MUESLI_REQUIRE_LOCALVQE:-0}"
BUILD_LOCALVQE="${MUESLI_BUILD_LOCALVQE:-0}"

# Reject partial LocalVQE installs (e.g. liblocalvqe present but libggml-base
# missing). Otherwise packaging would "succeed" and the app would still fall
# back to DTLN at runtime when dlopen fails.
refresh_localvqe_runtime_files() {
  local collected=""
  LOCALVQE_RUNTIME_FILES=()
  if ! collected="$(muesli_collect_localvqe_runtime "$LOCALVQE_LIB_DIR")"; then
    echo "Unable to inspect LocalVQE runtime in $LOCALVQE_LIB_DIR" >&2
    return 1
  fi
  while IFS= read -r dylib; do
    [[ -n "$dylib" ]] || continue
    LOCALVQE_RUNTIME_FILES+=("$dylib")
  done <<< "$collected"

  if [[ ${#LOCALVQE_RUNTIME_FILES[@]} -gt 0 ]] && ! muesli_localvqe_runtime_is_complete "$LOCALVQE_LIB_DIR"; then
    echo "Ignoring incomplete LocalVQE runtime in $LOCALVQE_LIB_DIR" >&2
    LOCALVQE_RUNTIME_FILES=()
  fi
}

refresh_localvqe_runtime_files

if [[ ${#LOCALVQE_RUNTIME_FILES[@]} -eq 0 && "$BUILD_LOCALVQE" == "1" ]]; then
  echo "LocalVQE runtime missing/incomplete; building via scripts/build_localvqe.sh (MUESLI_BUILD_LOCALVQE=1)..."
  "$ROOT/scripts/build_localvqe.sh"
  refresh_localvqe_runtime_files
fi

if [[ ${#LOCALVQE_RUNTIME_FILES[@]} -eq 0 ]]; then
  cat >&2 <<EOF
WARNING: Complete LocalVQE runtime not found in $LOCALVQE_LIB_DIR
         Meeting echo cancellation will fall back to DTLN instead of the
         documented LocalVQE default. A usable runtime needs liblocalvqe
         plus its libggml* companions (especially libggml-base).

  Build the runtime once with:
    ./scripts/build_localvqe.sh

  Or re-run this build with:
    MUESLI_BUILD_LOCALVQE=1 $0 $*
EOF
  if [[ "$ALLOW_MISSING_LOCALVQE" == "1" && "$SKIP_SIGN" == "1" && "$REQUIRE_LOCALVQE" != "1" ]]; then
    echo "Continuing without LocalVQE (MUESLI_ALLOW_MISSING_LOCALVQE=1, unsigned packaging)." >&2
  elif [[ "$ALLOW_MISSING_LOCALVQE" == "1" ]]; then
    echo "ERROR: MUESLI_ALLOW_MISSING_LOCALVQE=1 cannot override signed packaging or MUESLI_REQUIRE_LOCALVQE=1." >&2
    exit 1
  elif [[ "$REQUIRE_LOCALVQE" == "1" || "$SKIP_SIGN" != "1" ]]; then
    # Intentionally keyed on signing, not BUILD_CONFIG: signed packaging
    # (release scripts and maintainer ./scripts/dev-test.sh without
    # MUESLI_SKIP_SIGN=1) must not silently ship a DTLN-only bundle.
    echo "ERROR: refusing to package without a complete LocalVQE runtime. Set MUESLI_ALLOW_MISSING_LOCALVQE=1 with MUESLI_SKIP_SIGN=1 to override for unsigned builds." >&2
    exit 1
  else
    echo "Continuing without LocalVQE for unsigned packaging (MUESLI_SKIP_SIGN=1). Set MUESLI_REQUIRE_LOCALVQE=1 to fail instead." >&2
  fi
else
  for dylib in "${LOCALVQE_RUNTIME_FILES[@]}"; do
    target="$STAGED_APP_DIR/Contents/MacOS/$(basename "$dylib")"
    cp -RL "$dylib" "$target"
    thin_macho_to_bundle_arch "$target"
  done
  echo "Bundled LocalVQE runtime (${#LOCALVQE_RUNTIME_FILES[@]} files) from $LOCALVQE_LIB_DIR"
fi
LOCALVQE_MODEL_PATH="${MUESLI_LOCALVQE_MODEL_PATH:-$ROOT/native/MuesliNative/LocalVQE/models/localvqe-v1.2-1.3M-f32.gguf}"
if [[ -f "$LOCALVQE_MODEL_PATH" ]]; then
  mkdir -p "$STAGED_APP_DIR/Contents/Resources/Models/localvqe"
  cp "$LOCALVQE_MODEL_PATH" "$STAGED_APP_DIR/Contents/Resources/Models/localvqe/localvqe-v1.2-1.3M-f32.gguf"
fi

# Bundle assets
cp "$ROOT/assets/menu_m_template.png" "$STAGED_APP_DIR/Contents/Resources/menu_m_template.png"
if [[ -n "$BUILD_BADGE" ]]; then
  muesli_badge_icns "$ROOT/assets/muesli.icns" "$BUILD_BADGE" "$STAGED_APP_DIR/Contents/Resources/muesli.icns"
  echo "Badged app icon: $BUILD_BADGE"
else
  cp "$ROOT/assets/muesli.icns" "$STAGED_APP_DIR/Contents/Resources/muesli.icns"
fi
cp "$ROOT/assets/zoom-app.png" "$STAGED_APP_DIR/Contents/Resources/zoom-app.png"
cp "$ROOT/assets/Google_Meet_icon_(2020).svg.png" "$STAGED_APP_DIR/Contents/Resources/google-meet.png"
cp "$ROOT/assets/Microsoft_Office_Teams_(2025–present).svg.png" "$STAGED_APP_DIR/Contents/Resources/teams.png"
cp "$ROOT/assets/Slack_icon_2019.svg.png" "$STAGED_APP_DIR/Contents/Resources/slack.png"
cp "$ROOT/assets/Nvidia_logo.svg.png" "$STAGED_APP_DIR/Contents/Resources/nvidia-logo.png"
cp "$ROOT/assets/OpenAI_Logo.svg.png" "$STAGED_APP_DIR/Contents/Resources/openai-logo.png"
cp "$ROOT/assets/cohere.png" "$STAGED_APP_DIR/Contents/Resources/cohere-logo.png"
cp "$ROOT/assets/Qwen_logo.svg.png" "$STAGED_APP_DIR/Contents/Resources/qwen-logo.png"
cp "$ROOT/assets/superwhisper-logo.png" "$STAGED_APP_DIR/Contents/Resources/superwhisper-logo.png"
cp "$ROOT/assets/bodhan-logo.png" "$STAGED_APP_DIR/Contents/Resources/bodhan-logo.png"
cp "$ROOT/assets/telegram-logo.png" "$STAGED_APP_DIR/Contents/Resources/telegram-logo.png"
cp "$ROOT/assets/fluidvoice-logo.png" "$STAGED_APP_DIR/Contents/Resources/"
cp "$ROOT/assets/liquid-logo.png" "$ROOT/assets/loyal-logo.png" "$STAGED_APP_DIR/Contents/Resources/"
cp "$ROOT/assets/fermion-logo.svg" "$STAGED_APP_DIR/Contents/Resources/fermion-logo.svg"
cp "$ROOT/assets/google-logo.svg" "$STAGED_APP_DIR/Contents/Resources/google-logo.svg"
cp "$ROOT/assets/x-logo.png" "$STAGED_APP_DIR/Contents/Resources/x-logo.png"
cp "$ROOT/assets/linkedin-logo.png" "$STAGED_APP_DIR/Contents/Resources/linkedin-logo.png"
cp "$ROOT/assets/insights-share-background.png" "$STAGED_APP_DIR/Contents/Resources/insights-share-background.png"
cp "$ROOT/assets/muesli_app_icon.png" "$STAGED_APP_DIR/Contents/Resources/muesli_app_icon.png"
cp "$ROOT/assets/quill-icon.svg" "$STAGED_APP_DIR/Contents/Resources/quill-icon.svg"
# App typography ships in the MuesliNativeApp SwiftPM resource bundle. Do not
# also ship the retired Inter assets; no native surface loads them anymore.
if [[ -d "$ROOT/assets/audio" ]]; then
  ditto "$ROOT/assets/audio" "$STAGED_APP_DIR/Contents/Resources/audio"
fi

rm -f "$STAGED_APP_DIR/Contents/Frameworks/libCLiteRTLM_mac.dylib" "$STAGED_APP_DIR/Contents/MacOS/libCLiteRTLM_mac.dylib"

cat > "$STAGED_APP_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>
  <string>$APP_DISPLAY_NAME</string>
  <key>CFBundleDisplayName</key>
  <string>$APP_DISPLAY_NAME</string>
  <key>CFBundleIdentifier</key>
  <string>$BUNDLE_ID</string>
  <key>CFBundleVersion</key>
  <string>$APP_BUNDLE_VERSION</string>
  <key>CFBundleShortVersionString</key>
  <string>$APP_SHORT_VERSION</string>
  <key>CFBundleExecutable</key>
  <string>$APP_EXECUTABLE_NAME</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>UTExportedTypeDeclarations</key>
  <array>
    <dict>
      <key>UTTypeIdentifier</key>
      <string>com.muesli.sidebar-tab</string>
      <key>UTTypeConformsTo</key>
      <array><string>public.data</string></array>
      <key>UTTypeDescription</key>
      <string>muesli sidebar navigation item</string>
    </dict>
  </array>
  <key>CFBundleIconFile</key>
  <string>muesli.icns</string>
  <key>MuesliReleaseChannel</key>
  <string>$RELEASE_CHANNEL</string>
  <key>MuesliPlusPreviewEnabled</key>
  <$PLUS_PREVIEW_ENABLED/>
  <key>MuesliSupportDirectoryName</key>
  <string>$APP_SUPPORT_DIR_NAME</string>
  <key>MuesliTelemetryDeckAppID</key>
  <string>$TELEMETRYDECK_APP_ID</string>
  <key>MuesliTelemetryChannel</key>
  <string>$TELEMETRY_CHANNEL</string>
  <key>LSUIElement</key>
  <true/>
  <key>LSMinimumSystemVersion</key>
  <string>14.2</string>
  <key>NSMicrophoneUsageDescription</key>
  <string>$APP_DISPLAY_NAME records microphone audio for dictation, meetings, and Vidshot narration.</string>
  <key>NSAppleEventsUsageDescription</key>
  <string>$APP_DISPLAY_NAME checks the active tab URL to detect calls like Google Meet so it can offer to take meeting notes. It never browses or changes tabs unless you explicitly ask it to.</string>
  <key>NSInputMonitoringUsageDescription</key>
  <string>$APP_DISPLAY_NAME monitors keyboard events to trigger push-to-talk dictation.</string>
  <key>NSAudioCaptureUsageDescription</key>
  <string>$APP_DISPLAY_NAME captures system audio from other applications during meeting recordings.</string>
  <key>NSScreenCaptureUsageDescription</key>
  <string>$APP_DISPLAY_NAME captures screen content for meetings and selected Vidshot recordings.</string>
  <key>NSCalendarsFullAccessUsageDescription</key>
  <string>$APP_DISPLAY_NAME reads calendar events to help with meeting recordings.</string>
  <key>NSContactsUsageDescription</key>
  <string>$APP_DISPLAY_NAME lets you add people from Contacts to meeting notes.</string>
  <key>SUFeedURL</key>
  <string>$SPARKLE_FEED_URL</string>
  <key>SUPublicEDKey</key>
  <string>$SPARKLE_EDKEY</string>
  <key>SUEnableAutomaticChecks</key>
  <true/>
  <key>SUAutomaticallyUpdate</key>
  <true/>
  <key>SUScheduledCheckInterval</key>
  <integer>14400</integer>
</dict>
</plist>
PLIST
if [[ -n "$BUILD_BADGE" ]]; then
  plutil -insert MuesliBuildBadge -string "$BUILD_BADGE" "$STAGED_APP_DIR/Contents/Info.plist"
  plutil -insert MuesliBuildBadgeShort -string "$(muesli_build_badge_short "$BUILD_BADGE")" "$STAGED_APP_DIR/Contents/Info.plist"
fi
# Gemma's reference-tested FP32 encoder policy is process-wide in MLX. Bodhan
# uses FP16 activations; retain its regression checks when updating this policy.
/usr/libexec/PlistBuddy -c 'Add :LSEnvironment dict' "$STAGED_APP_DIR/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :LSEnvironment:MLX_ENABLE_TF32 string 0' "$STAGED_APP_DIR/Contents/Info.plist"
if [[ "$BUNDLE_ID" == com.muesli.dev* ]]; then
  # Legacy name is still read by Gemma4LiteRTLogging for saved diagnostic tooling.
  /usr/bin/plutil -insert LSEnvironment.MUESLI_GEMMA4_LITERT_PROFILE_PATH -string "$HOME/Library/Application Support/$APP_SUPPORT_DIR_NAME/gemma-native-audio-profile.log" "$STAGED_APP_DIR/Contents/Info.plist"
fi
# Gemma MTP defaults on in the shared Swift policy; no lane-specific activation flags.

bash "$ROOT/scripts/verify_no_litert.sh" "$STAGED_APP_DIR" "$APP_EXECUTABLE_NAME"

# AutoType (experimental): the typeahead input method lives inside the app and is registered by
# Muesli at launch. It owns keys and the inline ghost; Muesli does the rest. Muesli enables the
# feature only when this helper is bundled. Include it in all builds by default; users still
# enable AutoType in Settings. MUESLI_INCLUDE_AUTOTYPE=0 explicitly omits the helper.
# Release helpers use the app's Developer ID signing, hardened runtime and notarization.
INCLUDE_AUTOTYPE="${MUESLI_INCLUDE_AUTOTYPE:-1}"
if [[ "$INCLUDE_AUTOTYPE" == 1 ]]; then
  AUTOTYPE_DIR="$STAGED_APP_DIR/Contents/Library/Input Methods/MuesliCotypist.app"
  AUTOTYPE_ID="$BUNDLE_ID.inputmethod.Cotypist"
  mkdir -p "$AUTOTYPE_DIR/Contents/MacOS" "$AUTOTYPE_DIR/Contents/Resources"
  xcrun clang -fobjc-arc -O2 -arch arm64 -mmacosx-version-min=14.2 \
    -framework Cocoa -framework InputMethodKit -framework Security \
    "$ROOT/native/AutoTypeInputMethod/main.m" "$ROOT/native/AutoTypeInputMethod/AutoTypeController.m" \
    -o "$AUTOTYPE_DIR/Contents/MacOS/MuesliCotypist"
  # The white Muesli mark the menu bar uses, as a template: macOS tints it for the menu bar and the
  # input-switch indicator, like other keyboard icons, instead of showing the blue app icon.
  tiffutil -cathidpicheck "$ROOT/assets/menu_m_template.png" "$ROOT/assets/menu_m_template@2x.png" \
    -out "$AUTOTYPE_DIR/Contents/Resources/icon.tiff" >/dev/null
  # The input mode's display name in System Settings and the input menu (otherwise its raw ID).
  mkdir -p "$AUTOTYPE_DIR/Contents/Resources/en.lproj"
  printf '"%s" = "%s";\n"%s" = "%s";\n"CFBundleName" = "%s";\n' \
    "$AUTOTYPE_ID" "$APP_DISPLAY_NAME AutoType" "$AUTOTYPE_ID.en" "$APP_DISPLAY_NAME AutoType" "$APP_DISPLAY_NAME AutoType" \
    > "$AUTOTYPE_DIR/Contents/Resources/en.lproj/InfoPlist.strings"
  cat > "$AUTOTYPE_DIR/Contents/Info.plist" <<AUTOTYPE_PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleIdentifier</key><string>$AUTOTYPE_ID</string>
  <key>CFBundleName</key><string>$APP_DISPLAY_NAME AutoType</string>
  <key>CFBundleDisplayName</key><string>$APP_DISPLAY_NAME AutoType</string>
  <key>CFBundleExecutable</key><string>MuesliCotypist</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>$APP_BUNDLE_VERSION</string>
  <key>CFBundleShortVersionString</key><string>$APP_SHORT_VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.2</string>
  <key>LSBackgroundOnly</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>MuesliSupportDirectoryName</key><string>$APP_SUPPORT_DIR_NAME</string>
  <key>InputMethodConnectionName</key><string>${AUTOTYPE_ID}_Connection</string>
  <key>InputMethodServerControllerClass</key><string>AutoTypeController</string>
  <key>TISInputSourceID</key><string>$AUTOTYPE_ID</string>
  <key>TISIntendedLanguage</key><string>en</string>
  <key>tsInputMethodCharacterRepertoireKey</key><array><string>Latn</string></array>
  <key>tsInputMethodIconFileKey</key><string>icon.tiff</string>
  <key>TISIconIsTemplate</key><true/>
  <key>ComponentInputModeDict</key>
  <dict>
    <key>tsInputModeListKey</key>
    <dict>
      <key>$AUTOTYPE_ID.en</key>
      <dict>
        <key>TISInputSourceID</key><string>$AUTOTYPE_ID.en</string>
        <key>TISIntendedLanguage</key><string>en</string>
        <key>tsInputModeMenuIconFileKey</key><string>icon.tiff</string>
        <key>tsInputModeAlternateMenuIconFileKey</key><string>icon.tiff</string>
        <key>tsInputModePaletteIconFileKey</key><string>icon.tiff</string>
        <key>TISIconIsTemplate</key><true/>
        <key>tsInputModeDefaultStateKey</key><true/>
        <key>tsInputModeIsVisibleKey</key><true/>
        <key>tsInputModePrimaryInScriptKey</key><true/>
        <key>tsInputModeScriptKey</key><string>smRoman</string>
      </dict>
    </dict>
    <key>tsVisibleInputModeOrderedArrayKey</key><array><string>$AUTOTYPE_ID.en</string></array>
  </dict>
</dict>
</plist>
AUTOTYPE_PLIST
fi

# Replace existing app (no prompt — that's what this script is for)
if [[ -d "$APP_DIR" ]]; then
  echo "Replacing $APP_DIR"
fi

mkdir -p "$INSTALL_DIR"
rm -rf "$APP_DIR"
ditto "$STAGED_APP_DIR" "$APP_DIR"

# Checkouts under cloud-synced folders (OneDrive/Dropbox) tag files with Finder
# metadata that codesign rejects as detritus; strip it before signing.
xattr -cr "$APP_DIR" 2>/dev/null || true

if [[ "$SKIP_SIGN" != "1" ]]; then
  if ! security find-identity -v -p codesigning | grep -Fq "$SIGN_IDENTITY"; then
    echo "Signing identity not found: $SIGN_IDENTITY" >&2
    echo "For local contributor builds without this certificate, run: MUESLI_SKIP_SIGN=1 ./scripts/dev-test.sh" >&2
    exit 1
  fi

  if [[ -n "$PROVISIONING_PROFILE" ]]; then
    if [[ ! -f "$PROVISIONING_PROFILE" ]]; then
      echo "Provisioning profile not found: $PROVISIONING_PROFILE" >&2
      exit 1
    fi
    cp "$PROVISIONING_PROFILE" "$APP_DIR/Contents/embedded.provisionprofile"
  fi

  # Sign all bundled frameworks, including nested Sparkle executables.
  find "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Frameworks" -maxdepth 1 -name "*.framework" -type d | while read -r framework; do
    if [[ "$(basename "$framework")" == "Sparkle.framework" ]]; then
      find "$framework" -type f -perm +111 | while read -r binary; do
        if file "$binary" | grep -q "Mach-O"; then
          codesign --force --options runtime "$CODESIGN_TIMESTAMP" \
            --sign "$SIGN_IDENTITY" "$binary"
        fi
      done
      find "$framework" -name "*.xpc" -type d | while read -r xpc; do
        codesign --force --options runtime "$CODESIGN_TIMESTAMP" \
          --sign "$SIGN_IDENTITY" "$xpc"
      done
      find "$framework" -name "*.app" -type d | while read -r app; do
        codesign --force --options runtime "$CODESIGN_TIMESTAMP" \
          --sign "$SIGN_IDENTITY" "$app"
      done
    fi

    codesign --force --options runtime "$CODESIGN_TIMESTAMP" \
      --sign "$SIGN_IDENTITY" \
      "$framework"
  done

  # Sign loose native runtime libraries. Hardened runtime library validation
  # requires these to have the same Team ID as the app.
  find "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Frameworks" -maxdepth 1 \( -name "*.dylib" -o -name "*.so" \) -type f | while read -r library; do
    if file "$library" | grep -q "Mach-O"; then
      codesign --force --options runtime "$CODESIGN_TIMESTAMP" \
        --sign "$SIGN_IDENTITY" \
        "$library"
    fi
  done

  codesign --force --options runtime "$CODESIGN_TIMESTAMP" \
    --sign "$SIGN_IDENTITY" \
    "$APP_DIR/Contents/MacOS/muesli-cli"

  AUTOTYPE_APP="$APP_DIR/Contents/Library/Input Methods/MuesliCotypist.app"
  if [[ -d "$AUTOTYPE_APP" ]]; then
    # Nested code is signed before the app. Notarization rejects nested executables without
    # hardened runtime or a secure timestamp, so check both here rather than at the notary.
    codesign --force --options runtime "$CODESIGN_TIMESTAMP" --sign "$SIGN_IDENTITY" "$AUTOTYPE_APP"
    codesign --verify --strict --verbose=2 "$AUTOTYPE_APP"
    AUTOTYPE_SIGNATURE="$(codesign -dvv "$AUTOTYPE_APP" 2>&1)"
    if ! grep -q "flags=.*runtime" <<<"$AUTOTYPE_SIGNATURE"; then
      echo "ERROR: AutoType input method is not signed with hardened runtime." >&2
      exit 1
    fi
    if [[ "$CODESIGN_TIMESTAMP" != "--timestamp=none" ]] && ! grep -q "^Timestamp=" <<<"$AUTOTYPE_SIGNATURE"; then
      echo "ERROR: AutoType input method signature has no secure timestamp." >&2
      exit 1
    fi
  fi

  # Sign the app bundle with hardened runtime, secure timestamp, and entitlements
  ENTITLEMENTS="${MUESLI_ENTITLEMENTS:-$ROOT/scripts/Muesli.entitlements}"
  CODESIGN_ENTITLEMENTS="$ENTITLEMENTS"
  TEMP_ENTITLEMENTS=""
  APS_ENVIRONMENT="${MUESLI_APS_ENVIRONMENT:-}"
  ICLOUD_CONTAINER_ENVIRONMENT="${MUESLI_ICLOUD_CONTAINER_ENVIRONMENT:-}"
  ICLOUD_CONTAINER_ID="${MUESLI_ICLOUD_CONTAINER_ID:-iCloud.com.mueslihq.muesli}"
  PROFILE_PLIST=""
  SIGN_TEMP_FILES=()
  cleanup_sign_temp_files() {
    local temp_file
    for temp_file in "${SIGN_TEMP_FILES[@]:-}"; do
      [[ -n "$temp_file" ]] && rm -f "$temp_file"
    done
  }
  trap cleanup_sign_temp_files EXIT
  if [[ -n "$PROVISIONING_PROFILE" ]]; then
    PROFILE_PLIST="$(mktemp "${TMPDIR:-/tmp}/muesli-profile.XXXXXX")"
    SIGN_TEMP_FILES+=("$PROFILE_PLIST")
    if ! security cms -D -i "$PROVISIONING_PROFILE" > "$PROFILE_PLIST" 2>/dev/null; then
      echo "ERROR: could not decode provisioning profile: $PROVISIONING_PROFILE" >&2
      exit 1
    fi

    PROFILE_APP_IDENTIFIER="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.application-identifier' "$PROFILE_PLIST" 2>/dev/null || true)"
    if [[ -z "$PROFILE_APP_IDENTIFIER" ]]; then
      PROFILE_APP_IDENTIFIER="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:application-identifier' "$PROFILE_PLIST" 2>/dev/null || true)"
    fi
    if [[ -n "$PROFILE_APP_IDENTIFIER" ]]; then
      PROFILE_BUNDLE_ID="${PROFILE_APP_IDENTIFIER#*.}"
      # shellcheck disable=SC2053 # Intentionally glob-match wildcard App IDs such as com.muesli.*.
      if [[ "$BUNDLE_ID" != $PROFILE_BUNDLE_ID ]]; then
        echo "ERROR: provisioning profile app identifier '$PROFILE_APP_IDENTIFIER' does not match bundle ID '$BUNDLE_ID'." >&2
        exit 1
      fi
      echo "Using provisioning profile app identifier: $PROFILE_APP_IDENTIFIER"
    fi

    if [[ -z "$APS_ENVIRONMENT" ]]; then
      APS_ENVIRONMENT="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.developer.aps-environment' "$PROFILE_PLIST" 2>/dev/null || true)"
      if [[ -z "$APS_ENVIRONMENT" ]]; then
        APS_ENVIRONMENT="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:aps-environment' "$PROFILE_PLIST" 2>/dev/null || true)"
      fi
    fi

    if /usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.developer.icloud-container-environment' "$PROFILE_PLIST" >/dev/null 2>&1 \
      && [[ -z "$ICLOUD_CONTAINER_ENVIRONMENT" ]]; then
      echo "ERROR: CloudKit provisioning profiles require an explicit MUESLI_ICLOUD_CONTAINER_ENVIRONMENT." >&2
      echo "Set it to Development or Production; signed builds may not silently use an unspecified environment." >&2
      exit 1
    fi
  fi

  if [[ -n "$APS_ENVIRONMENT" || -n "$PROFILE_PLIST" ]]; then
    TEMP_ENTITLEMENTS="$(mktemp "${TMPDIR:-/tmp}/muesli-entitlements.XXXXXX")"
    SIGN_TEMP_FILES+=("$TEMP_ENTITLEMENTS")
    cp "$ENTITLEMENTS" "$TEMP_ENTITLEMENTS"
    copy_profile_string_entitlement() {
      local key="$1"
      local value
      [[ -n "$PROFILE_PLIST" ]] || return 0
      value="$(/usr/libexec/PlistBuddy -c "Print :Entitlements:$key" "$PROFILE_PLIST" 2>/dev/null || true)"
      [[ -n "$value" ]] || return 0
      if ! /usr/libexec/PlistBuddy -c "Set :$key $value" "$TEMP_ENTITLEMENTS" 2>/dev/null; then
        /usr/libexec/PlistBuddy -c "Add :$key string $value" "$TEMP_ENTITLEMENTS"
      fi
    }
    copy_explicit_icloud_container_environment_entitlement() {
      local key="$1"
      local value
      [[ -n "$PROFILE_PLIST" ]] || return 0
      [[ -n "$ICLOUD_CONTAINER_ENVIRONMENT" ]] || return 0
      /usr/libexec/PlistBuddy -c "Print :Entitlements:$key" "$PROFILE_PLIST" >/dev/null 2>&1 || return 0
      value="$(printf '%s' "$ICLOUD_CONTAINER_ENVIRONMENT" | tr '[:upper:]' '[:lower:]')"
      case "$value" in
        development) value="Development" ;;
        production) value="Production" ;;
        *)
          echo "ERROR: unsupported iCloud container environment '$value'. Expected development or production." >&2
          exit 1
          ;;
      esac
      ICLOUD_CONTAINER_ENVIRONMENT="$value"
      /usr/libexec/PlistBuddy -c "Delete :$key" "$TEMP_ENTITLEMENTS" >/dev/null 2>&1 || true
      /usr/libexec/PlistBuddy -c "Add :$key string $value" "$TEMP_ENTITLEMENTS"
      echo "Using iCloud entitlement: $key=$value"
    }
    copy_profile_string_entitlement "com.apple.application-identifier"
    copy_profile_string_entitlement "application-identifier"
    copy_profile_string_entitlement "com.apple.developer.team-identifier"
    # Do not copy this profile entitlement by default: Apple profiles may store
    # it as an array, while the signed app requires one case-sensitive value.
    copy_explicit_icloud_container_environment_entitlement "com.apple.developer.icloud-container-environment"
    if [[ -n "$APS_ENVIRONMENT" ]]; then
      if ! /usr/libexec/PlistBuddy -c "Set :com.apple.developer.aps-environment $APS_ENVIRONMENT" "$TEMP_ENTITLEMENTS" 2>/dev/null; then
        /usr/libexec/PlistBuddy -c "Add :com.apple.developer.aps-environment string $APS_ENVIRONMENT" "$TEMP_ENTITLEMENTS"
      fi
    fi
    CODESIGN_ENTITLEMENTS="$TEMP_ENTITLEMENTS"
    if [[ -n "$APS_ENVIRONMENT" ]]; then
      echo "Using APNs entitlement: com.apple.developer.aps-environment=$APS_ENVIRONMENT"
    fi
  fi
  codesign --force --options runtime "$CODESIGN_TIMESTAMP" \
    --entitlements "$CODESIGN_ENTITLEMENTS" \
    --sign "$SIGN_IDENTITY" \
    "$APP_DIR"
  if [[ -n "$PROFILE_PLIST" ]]; then
    rm -f "$PROFILE_PLIST"
  fi
  if [[ -n "$TEMP_ENTITLEMENTS" ]]; then
    rm -f "$TEMP_ENTITLEMENTS"
  fi
  trap - EXIT

  # Deep-verify entire bundle — fail fast if any component has an invalid signature
  echo "Verifying deep signature..."
  if ! codesign --verify --deep --strict "$APP_DIR" 2>&1; then
    echo "ERROR: Deep signature verification failed" >&2
    exit 1
  fi
  echo "  Deep signature valid."
  if [[ -n "$ICLOUD_CONTAINER_ENVIRONMENT" ]]; then
    if [[ -z "$APS_ENVIRONMENT" ]]; then
      echo "ERROR: CloudKit signed builds require an APNs environment from the profile or MUESLI_APS_ENVIRONMENT." >&2
      exit 1
    fi
    "$ROOT/scripts/verify_signed_cloud_entitlements.sh" \
      "$APP_DIR" \
      "$ICLOUD_CONTAINER_ENVIRONMENT" \
      "$BUNDLE_ID" \
      "$ICLOUD_CONTAINER_ID" \
      "$APS_ENVIRONMENT"
  fi
else
  # No Developer ID certificate: ad-hoc sign for local dev instead of leaving the
  # bundle with SwiftPM's incoherent per-binary signature. An ad-hoc *bundle* signature
  # binds Info.plist and adopts the bundle's CFBundleIdentifier (com.muesli.*) as the
  # signing identity, which macOS TCC needs to attribute Accessibility / Input-Monitoring
  # grants to the running process. Without it, AXIsProcessTrusted()/CGPreflightListenEventAccess()
  # keep returning false even after the user grants permission, so onboarding stalls.
  #
  # Note: ad-hoc signatures have no stable designated requirement, so the cdhash changes on
  # every rebuild and macOS privacy grants must be re-approved after each dev build. For grants
  # that persist across rebuilds, create a self-signed code-signing certificate and pass its name
  # via MUESLI_SIGN_IDENTITY. No hardened runtime here: ad-hoc has no Team ID, so library
  # validation would block dlopen of the bundled frameworks/dylibs.
  LOCAL_SIGN_IDENTITY="-"
  if [[ -n "${MUESLI_SIGN_IDENTITY:-}" ]]; then
    LOCAL_SIGN_IDENTITY="$MUESLI_SIGN_IDENTITY"
    if ! security find-identity -v -p codesigning | grep -Fq "$LOCAL_SIGN_IDENTITY"; then
      echo "Signing identity not found: $LOCAL_SIGN_IDENTITY" >&2
      exit 1
    fi
    echo "Local signing with MUESLI_SIGN_IDENTITY=$LOCAL_SIGN_IDENTITY (MUESLI_SKIP_SIGN=1)..."
  else
    echo "Ad-hoc signing for local dev (MUESLI_SKIP_SIGN=1; no Developer ID)..."
  fi
  ENTITLEMENTS="${MUESLI_ENTITLEMENTS:-$ROOT/scripts/Muesli.entitlements}"

  find "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Frameworks" -maxdepth 1 -name "*.framework" -type d | while read -r framework; do
    # Sign every nested standalone Mach-O (e.g. Sparkle's Versions/B/Autoupdate),
    # then nested .xpc/.app bundles, then the framework itself — mirroring the
    # Developer-ID path so `codesign --verify --deep --strict` cannot fail on a
    # nested executable the framework-level sign doesn't reseal.
    find "$framework" -type f -perm +111 | while read -r binary; do
      if file "$binary" | grep -q "Mach-O"; then
          codesign --force --sign "$LOCAL_SIGN_IDENTITY" "$binary"
      fi
    done
    find "$framework" \( -name "*.xpc" -o -name "*.app" \) -type d | while read -r nested; do
      codesign --force --sign "$LOCAL_SIGN_IDENTITY" "$nested"
    done
    codesign --force --sign "$LOCAL_SIGN_IDENTITY" "$framework"
  done

  find "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Frameworks" -maxdepth 1 \( -name "*.dylib" -o -name "*.so" \) -type f | while read -r library; do
    if file "$library" | grep -q "Mach-O"; then
      codesign --force --sign "$LOCAL_SIGN_IDENTITY" "$library"
    fi
  done

  if [[ -f "$APP_DIR/Contents/MacOS/muesli-cli" ]]; then
    codesign --force --sign "$LOCAL_SIGN_IDENTITY" "$APP_DIR/Contents/MacOS/muesli-cli"
  fi

  if [[ -d "$APP_DIR/Contents/Library/Input Methods/MuesliCotypist.app" ]]; then
    codesign --force --sign "$LOCAL_SIGN_IDENTITY" "$APP_DIR/Contents/Library/Input Methods/MuesliCotypist.app"
  fi

  # Sign the bundle last so the Info.plist binding / identity stick.
  codesign --force --sign "$LOCAL_SIGN_IDENTITY" --entitlements "$ENTITLEMENTS" "$APP_DIR"

  echo "Verifying ad-hoc signature..."
  if ! codesign --verify --deep --strict "$APP_DIR" 2>&1; then
    echo "ERROR: ad-hoc signature verification failed" >&2
    exit 1
  fi
  echo "  Local signature valid. Re-approve macOS privacy permissions if prompted after ad-hoc rebuilds."
fi

rm -rf "$STAGED_APP_DIR"

echo "Installed $APP_DIR ($(du -sh "$APP_DIR" | cut -f1))"
