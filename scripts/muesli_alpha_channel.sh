#!/usr/bin/env bash
# Shared alpha packaging contract. Sourcing this file has no side effects.
muesli_alpha_configure() {
  local version="${1:-}" root="${2:?repository root required}"
  if [[ ! "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)-alpha\.([1-9][0-9]*)$ ]]; then
    echo "Expected a version such as 0.8.7-alpha.1." >&2
    return 2
  fi
  local iteration="${BASH_REMATCH[4]}"
  if [[ "${#iteration}" -gt 3 ]] || (( iteration > 255 )); then
    echo "Apple prerelease build numbers must be between 1 and 255; advance the base version." >&2
    return 2
  fi
  ALPHA_BUILD_VERSION="${version/-alpha./a}"
  ALPHA_FEED_URL="https://muesli-hq.github.io/muesli/appcast-alpha.xml"
  # Never stage a release over the maintainer's installed app.
  ALPHA_INSTALL_DIR="$root/dist-release/alpha/$version/app"
  ALPHA_OUTPUT_DIR="$root/dist-release/alpha/$version"
  ALPHA_APP_DIR="$ALPHA_INSTALL_DIR/Muesli.app"
  ALPHA_BUILD_ENV=(
    MUESLI_INSTALL_DIR="$ALPHA_INSTALL_DIR"
    MUESLI_APP_NAME=Muesli
    MUESLI_APP_BUNDLE_NAME=Muesli.app
    MUESLI_EXECUTABLE_NAME=Muesli
    MUESLI_DISPLAY_NAME=muesli
    MUESLI_BUNDLE_ID=com.muesli.app
    MUESLI_SUPPORT_DIR_NAME=Muesli
    MUESLI_RELEASE_CHANNEL=alpha
    MUESLI_BUILD_BADGE=ALPHA
    MUESLI_BUILD_VERSION="$version"
    MUESLI_BUNDLE_VERSION="$ALPHA_BUILD_VERSION"
    MUESLI_SHORT_VERSION="$version"
    MUESLI_SPARKLE_FEED_URL="$ALPHA_FEED_URL"
    MUESLI_SPARKLE_EDKEY=ok9CQBJ3f0MJ2GXuGBubc6VyeWyb5exmqP2b9DceqH4=
    MUESLI_ENTITLEMENTS="$root/scripts/Muesli.entitlements"
    MUESLI_ICLOUD_CONTAINER_ENVIRONMENT=Production
    MUESLI_APS_ENVIRONMENT=production
    MUESLI_SKIP_SIGN=0
    MUESLI_TELEMETRYDECK_APP_ID=
    MUESLI_TELEMETRY_CHANNEL=unconfigured
    MUESLI_PLUS_PREVIEW="${MUESLI_PLUS_PREVIEW:-0}"
  )
}
