#!/usr/bin/env bash
set -euo pipefail

echo "=== Xcode Cloud post-clone ==="
sw_vers || true
uname -m || true
xcodebuild -version || true
swift --version || true
echo "CI_BRANCH=${CI_BRANCH:-}"
echo "CI_COMMIT=${CI_COMMIT:-}"
echo "CI_WORKFLOW=${CI_WORKFLOW:-}"
echo "CI_XCODEBUILD_ACTION=${CI_XCODEBUILD_ACTION:-}"

if [[ -x /opt/homebrew/bin/brew ]]; then
  eval "$(/opt/homebrew/bin/brew shellenv)"
elif [[ -x /usr/local/bin/brew ]]; then
  eval "$(/usr/local/bin/brew shellenv)"
fi

if ! command -v cmake >/dev/null 2>&1; then
  echo "Installing cmake for LocalVQE build..."
  HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1 brew install cmake
else
  cmake --version | head -n 1
fi
