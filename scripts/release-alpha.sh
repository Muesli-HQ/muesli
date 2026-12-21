#!/usr/bin/env bash
set -euo pipefail

# Same-app insider builds. Default is a read-only plan.
# --prepare builds/notarizes locally. --publish additionally uploads a GitHub
# prerelease and prepares only docs/appcast-alpha.xml for a metadata-only PR.
# --recover-feed verifies an existing public prerelease and restores its feed entry.
# No mode pushes feed changes, changes stable metadata, or installs locally.
# Usage: scripts/release-alpha.sh VERSION [--plan|--prepare|--publish|--recover-feed]

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
source "$ROOT/scripts/muesli_spm_cache.sh"
source "$ROOT/scripts/muesli_alpha_channel.sh"
VERSION="${1:-}"
MODE="${2:---plan}"
case "$MODE" in --plan|--prepare|--publish|--recover-feed) ;; *) echo "Unknown mode: $MODE" >&2; exit 2 ;; esac
[[ "$#" -le 2 ]] || exit 2
muesli_alpha_configure "$VERSION" "$ROOT"
if [[ "$MODE" == "--plan" ]]; then
  printf '%s\n' "${ALPHA_BUILD_ENV[@]}"
  echo "No build, installation, tag, release, or feed publication performed."
  exit 0
fi
PACKAGE_DIR="$ROOT/native/MuesliNative"
SWIFTPM_SCRATCH_PATH=""
SWIFT_TEST_ARGS=(--package-path "$PACKAGE_DIR")
BUILD_ENV=()
# Pin the compile path to the xcodebuild path (native/MuesliXcode), which is
# the only path that generates Contents/Resources/Metadata.appintents and
# therefore the only path where Shortcuts/Siri actions ship. Production/
# notarized builds must never silently pick up a MUESLI_USE_XCODE_BUILD=0
# override from the ambient environment; to cut an emergency SwiftPM-only
# release, edit this pin deliberately. Requires xcodegen on the release host.
BUILD_ENV+=(MUESLI_USE_XCODE_BUILD=1)
# The alpha channel is intentionally shared across worktrees. Do not run this
# script concurrently from multiple worktrees unless you set an isolated
# MUESLI_SWIFTPM_SCRATCH_PATH or MUESLI_SWIFTPM_SCRATCH_CHANNEL.
if ! muesli_spm_scratch_disabled; then
  SWIFTPM_SCRATCH_PATH="$(muesli_resolve_spm_scratch_path alpha)"
  SWIFT_TEST_ARGS+=(--scratch-path "$SWIFTPM_SCRATCH_PATH")
  BUILD_ENV+=(MUESLI_SWIFTPM_SCRATCH_PATH="$SWIFTPM_SCRATCH_PATH")
  # Keep the xcodebuild cache under the same scratch root so an isolated
  # MUESLI_SWIFTPM_SCRATCH_PATH also isolates concurrent DerivedData.
  BUILD_ENV+=(MUESLI_XCODEBUILD_DERIVED_DATA="$SWIFTPM_SCRATCH_PATH/xcodebuild")
else
  BUILD_ENV+=(MUESLI_DISABLE_SWIFTPM_SCRATCH_PATH=1)
fi
PROFILE_NAME="${MUESLI_NOTARY_PROFILE:-MuesliNotary}"
SIGN_IDENTITY="${MUESLI_SIGN_IDENTITY:-Developer ID Application: Pranav Hari Guruvayurappan (58W55QJ567)}"
APP_DIR="$ALPHA_APP_DIR"
OUTPUT_DIR="$ALPHA_OUTPUT_DIR"
GENERATE_APPCAST="$(muesli_spm_artifacts_dir "$PACKAGE_DIR" "$SWIFTPM_SCRATCH_PATH")/sparkle/Sparkle/bin/generate_appcast"
PROVISIONING_PROFILE="${MUESLI_PROVISIONING_PROFILE:-}"
HOSTED_MOUNT_POINT=""
MOUNT_POINT=""
VERIFY_DIR=""

cleanup() {
  if [[ -n "$MOUNT_POINT" ]]; then
    hdiutil detach "$MOUNT_POINT" -quiet 2>/dev/null || true
  fi
  if [[ -n "$HOSTED_MOUNT_POINT" ]]; then
    hdiutil detach "$HOSTED_MOUNT_POINT" -quiet 2>/dev/null || true
  fi
  if [[ -n "$VERIFY_DIR" && -d "$VERIFY_DIR" ]]; then
    rm -rf "$VERIFY_DIR"
  fi
}

trap cleanup EXIT

if [[ -n "$(git status --porcelain)" ]]; then
  echo "ERROR: Working tree must be clean before running the release pipeline." >&2
  exit 1
fi

TAG="v$VERSION"
RELEASE_TITLE="Muesli $VERSION"
DMG_PATH="$OUTPUT_DIR/Muesli-$VERSION.dmg"
CANDIDATE_APPCAST="$OUTPUT_DIR/Muesli-$VERSION.xml"
mkdir -p "$OUTPUT_DIR"
VERIFY_DIR=$(mktemp -d "$OUTPUT_DIR/verify.XXXXXXXX")

# Pin both files to the same fetched commit. Never use a stale local appcast
# for the final release decision or as the base for a recovered feed.
refresh_alpha_history() {
  local snapshot published_tag
  git fetch --no-tags origin refs/heads/main:refs/remotes/origin/main
  snapshot=$(git rev-parse refs/remotes/origin/main)
  git show "$snapshot:docs/appcast-alpha.xml" > "$VERIFY_DIR/alpha.xml"
  git show "$snapshot:docs/appcast.xml" > "$VERIFY_DIR/stable.xml"
  published_tag=$(gh api repos/Muesli-HQ/muesli/releases/latest --jq .tag_name)
  python3 "$ROOT/scripts/validate_alpha_feed.py" \
    --alpha "$VERIFY_DIR/alpha.xml" --stable "$VERIFY_DIR/stable.xml" \
    --next-version "$VERSION" --published-tag "$published_tag"
}

merge_alpha_item() {
  python3 "$ROOT/scripts/merge_appcast_item.py" \
    --existing "$1" --generated "$2" --version "$ALPHA_BUILD_VERSION" --output "$3"
  python3 "$ROOT/scripts/validate_alpha_feed.py" --alpha "$3" --stable "$4" --previous "$1"
}

verify_alpha_update() {
  "$ROOT/scripts/verify_update_flow.sh" --appcast "$1" \
    --version "$ALPHA_BUILD_VERSION" --short-version "$VERSION" --artifact-version "$VERSION" \
    --dmg "$2" --feed-url "$ALPHA_FEED_URL" --require-release-notes --require-notarized
}

finish_alpha_release() {
  local hosted_dmg="$VERIFY_DIR/Muesli-$VERSION.dmg"
  local metadata="$VERIFY_DIR/Muesli-$VERSION.xml"
  local candidate="$VERIFY_DIR/candidate.xml"
  local release_url
  gh release download "$TAG" -p "Muesli-$VERSION.dmg" -p "Muesli-$VERSION.xml" -D "$VERIFY_DIR"
  if [[ "$MODE" == "--publish" ]]; then
    cmp "$DMG_PATH" "$hosted_dmg"
    cmp "$CANDIDATE_APPCAST" "$metadata"
  fi

  # The stored metadata must verify against the exact hosted bytes. Also
  # pin the bundle identity and Sparkle key before accepting a recovery.
  verify_alpha_update "$metadata" "$hosted_dmg"
  HOSTED_MOUNT_POINT=$(hdiutil attach "$hosted_dmg" -nobrowse -readonly 2>&1 |
    awk -F'\t' '/\/Volumes\// {print $NF; exit}')
  [[ -n "$HOSTED_MOUNT_POINT" ]] || { echo "Cannot mount hosted DMG." >&2; exit 1; }
  python3 "$ROOT/scripts/verify_alpha_bundle.py" "$HOSTED_MOUNT_POINT/Muesli.app" "$VERSION"
  "$ROOT/scripts/verify_signed_cloud_entitlements.sh" "$HOSTED_MOUNT_POINT/Muesli.app" \
    Production com.muesli.app iCloud.com.mueslihq.muesli production
  hdiutil detach "$HOSTED_MOUNT_POINT" -quiet
  HOSTED_MOUNT_POINT=""

  # A concurrent publication may have advanced either feed while we built
  # and verified the DMG. Carry forward only this release's verified item.
  refresh_alpha_history
  merge_alpha_item "$VERIFY_DIR/alpha.xml" "$metadata" "$candidate" "$VERIFY_DIR/stable.xml"
  git diff --quiet HEAD -- docs/appcast-alpha.xml || {
    echo "Local alpha feed changed. Preserve your edits before retrying." >&2
    exit 1
  }
  if [[ "$MODE" == "--publish" ]]; then
    gh release edit "$TAG" --latest=false --draft=false
  fi
  release_url=$(gh release view "$TAG" --json url -q .url)
  mv "$candidate" "$ROOT/docs/appcast-alpha.xml"
  echo "Verified alpha release: $release_url"
  echo "Feed pending. Submit only docs/appcast-alpha.xml in a metadata PR against main."
}

if [[ "$MODE" == "--recover-feed" ]]; then
  if [[ "$(gh release view "$TAG" --json isDraft,isPrerelease --jq '.isPrerelease and (.isDraft | not)')" != true ]]; then
    echo "Recovery requires an existing public alpha prerelease." >&2
    exit 1
  fi
  finish_alpha_release
  exit 0
fi

[[ -f "$PROVISIONING_PROFILE" ]] || { echo "Set MUESLI_PROVISIONING_PROFILE to the stable com.muesli.app CloudKit profile." >&2; exit 2; }
if [[ "$MODE" == "--publish" ]]; then
  refresh_alpha_history
  cmp "$VERIFY_DIR/alpha.xml" "$ROOT/docs/appcast-alpha.xml" &&
    cmp "$VERIFY_DIR/stable.xml" "$ROOT/docs/appcast.xml" || {
      echo "Sync the appcasts from origin/main before publishing." >&2
      exit 1
    }
else
  python3 "$ROOT/scripts/validate_alpha_feed.py" \
    --alpha "$ROOT/docs/appcast-alpha.xml" --stable "$ROOT/docs/appcast.xml" --next-version "$VERSION"
fi

RELEASE_NOTES="$(cat <<EOF
## Muesli ${VERSION}

Alpha build — signed and notarized, but not yet stable.
Replaces **Muesli.app** using the same local library and account settings.

### Install
1. Download \`Muesli-${VERSION}.dmg\`
2. Open the DMG and drag Muesli to Applications
3. Launch Muesli from Applications

### Notes
- Existing local meetings and settings stay in place. Back up before trying an alpha.
- Updates come from the alpha feed; stable installations remain on their own feed.
- Leaving alpha requires a compatible stable build. Do not downgrade a migrated library.
- This prerelease and its download link are public.
EOF
)"

echo "=== Muesli Alpha v${VERSION} ==="
echo ""

# --- Step 1: Run tests ---
echo "[1/10] Running tests..."
if [[ -n "$SWIFTPM_SCRATCH_PATH" ]]; then
  mkdir -p "$SWIFTPM_SCRATCH_PATH"
  echo "  SwiftPM scratch path: $SWIFTPM_SCRATCH_PATH"
else
  echo "  SwiftPM scratch path: package-local .build"
fi
swift test "${SWIFT_TEST_ARGS[@]}"
echo "  Tests passed."

# --- Step 2: Build and sign ---
echo "[2/10] Building and signing (version: ${VERSION})..."
ALPHA_BUILD_ENV+=(
  "${BUILD_ENV[@]}"
  MUESLI_SIGN_IDENTITY="$SIGN_IDENTITY"
  MUESLI_PROVISIONING_PROFILE="$PROVISIONING_PROFILE"
)
env "${ALPHA_BUILD_ENV[@]}" "$ROOT/scripts/build_native_app.sh" release
echo "  Staged at $APP_DIR"
python3 "$ROOT/scripts/verify_alpha_bundle.py" "$APP_DIR" "$VERSION"
"$ROOT/scripts/verify_signed_cloud_entitlements.sh" "$APP_DIR" Production com.muesli.app iCloud.com.mueslihq.muesli production

FLAGS=$(codesign -dvvv "$APP_DIR" 2>&1 | grep -o 'flags=0x[0-9a-f]*([^)]*)')
echo "  Signature: $FLAGS"

# --- Step 3: Notarize app bundle ---
echo "[3/10] Notarizing app bundle (this may take several minutes)..."
APP_ZIP="$OUTPUT_DIR/Muesli-app-${VERSION}.zip"
ditto -c -k --keepParent "$APP_DIR" "$APP_ZIP"
NOTARY_OUTPUT=$(xcrun notarytool submit "$APP_ZIP" \
  --keychain-profile "$PROFILE_NAME" \
  --wait 2>&1)
echo "$NOTARY_OUTPUT"
rm -f "$APP_ZIP"

if ! echo "$NOTARY_OUTPUT" | grep -q "status: Accepted"; then
  echo "  App notarization FAILED. Fetching log..."
  SUBMISSION_ID=$(echo "$NOTARY_OUTPUT" | grep "id:" | head -1 | awk '{print $2}')
  xcrun notarytool log "$SUBMISSION_ID" --keychain-profile "$PROFILE_NAME" 2>&1
  exit 1
fi
echo "  App notarization accepted."

# --- Step 4: Staple app bundle ---
echo "[4/10] Stapling app bundle..."
xcrun stapler staple "$APP_DIR"
echo "  App stapled."

# --- Step 5: Create DMG from stapled app ---
echo "[5/10] Creating DMG from stapled app..."
"$ROOT/scripts/create_dmg.sh" "$APP_DIR" "$OUTPUT_DIR"
# create_dmg.sh reads CFBundleShortVersionString from the app, so the DMG is
# already named Muesli-{VERSION}.dmg — no rename needed.

# --- Step 6: Notarize DMG ---
echo "[6/10] Notarizing DMG..."
NOTARY_OUTPUT=$(xcrun notarytool submit "$DMG_PATH" \
  --keychain-profile "$PROFILE_NAME" \
  --wait 2>&1)
echo "$NOTARY_OUTPUT"

if ! echo "$NOTARY_OUTPUT" | grep -q "status: Accepted"; then
  echo "  DMG notarization FAILED. Fetching log..."
  SUBMISSION_ID=$(echo "$NOTARY_OUTPUT" | grep "id:" | head -1 | awk '{print $2}')
  xcrun notarytool log "$SUBMISSION_ID" --keychain-profile "$PROFILE_NAME" 2>&1
  exit 1
fi
echo "  DMG notarization accepted."

# --- Step 7: Staple + verify DMG ---
echo "[7/10] Stapling and verifying DMG..."
xcrun stapler staple "$DMG_PATH"

MOUNT_POINT=$(hdiutil attach "$DMG_PATH" -nobrowse 2>&1 | grep "/Volumes" | awk -F'\t' '{print $NF}')
if [[ -z "$MOUNT_POINT" ]]; then
  echo "ERROR: Could not mount DMG for verification." >&2
  exit 1
fi

SPCTL_RESULT=$(spctl -a -vv "$MOUNT_POINT/Muesli.app" 2>&1)
STAPLE_RESULT=$(xcrun stapler validate "$MOUNT_POINT/Muesli.app" 2>&1)
hdiutil detach "$MOUNT_POINT" -quiet 2>/dev/null
MOUNT_POINT=""

if ! echo "$SPCTL_RESULT" | grep -q "accepted"; then
  echo "  RELEASE ABORTED: App inside DMG rejected by Gatekeeper."
  exit 1
fi
if ! echo "$STAPLE_RESULT" | grep -q "worked"; then
  echo "  RELEASE ABORTED: App inside DMG missing valid staple."
  exit 1
fi

DMG_FLAGS=$(codesign -dvvv "$DMG_PATH" 2>&1)
if ! echo "$DMG_FLAGS" | grep -q "runtime"; then
  echo "  RELEASE ABORTED: DMG missing hardened runtime flag."
  exit 1
fi
echo "  Gatekeeper, staple, and hardened runtime verified."

# Generate and validate the candidate feed before uploading anything.
GENERATED_APPCAST="$OUTPUT_DIR/generated-appcast.xml"
"$GENERATE_APPCAST" "$OUTPUT_DIR" -o "$GENERATED_APPCAST"
printf '%s\n' "$RELEASE_NOTES" | python3 "$ROOT/scripts/update_appcast_release_notes.py" \
  "$GENERATED_APPCAST" --sparkle-version "$ALPHA_BUILD_VERSION" --short-version "$VERSION"
merge_alpha_item "$ROOT/docs/appcast-alpha.xml" "$GENERATED_APPCAST" \
  "$CANDIDATE_APPCAST" "$ROOT/docs/appcast.xml"
verify_alpha_update "$CANDIDATE_APPCAST" "$DMG_PATH"

if [[ "$MODE" != "--publish" ]]; then
  echo "Prepared $DMG_PATH and $CANDIDATE_APPCAST. Nothing published."
  exit 0
fi

# --- Step 8: Tag ---
echo "[8/10] Tagging..."
if git rev-parse -q --verify "refs/tags/${TAG}" >/dev/null; then
  echo "ERROR: Local tag ${TAG} already exists." >&2
  exit 1
fi
if git ls-remote --tags origin "refs/tags/${TAG}" | grep -q .; then
  echo "ERROR: Remote tag ${TAG} already exists." >&2
  exit 1
fi

git tag -a "$TAG" -m "Alpha release ${VERSION}"
git push origin "$TAG"
echo "  Pushed tag $TAG (pointing at this feature branch — no commit to main)."

# --- Step 9: Create draft GitHub prerelease + upload DMG ---
echo "[9/10] Creating draft GitHub prerelease..."
gh release create "$TAG" \
  --draft \
  --prerelease \
  --latest=false \
  --verify-tag \
  --title "$RELEASE_TITLE" \
  --notes "$RELEASE_NOTES" \
  "$DMG_PATH" "$CANDIDATE_APPCAST"

DRAFT_URL=$(gh release view "$TAG" --json url -q .url)
echo "  Draft prerelease: $DRAFT_URL"

# --- Step 10: Verify hosted asset + publish ---
echo "[10/10] Verifying hosted DMG and publishing..."
finish_alpha_release
