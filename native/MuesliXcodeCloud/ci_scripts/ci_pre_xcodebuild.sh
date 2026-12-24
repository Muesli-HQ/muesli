#!/usr/bin/env bash
set -euo pipefail

if [[ "${MUESLI_XC_SKIP_CHECKS:-0}" == "1" ]]; then
  echo "MUESLI_XC_SKIP_CHECKS=1; skipping Muesli CI checks."
  exit 0
fi

if [[ -n "${CI_XCODEBUILD_ACTION:-}" && "${CI_XCODEBUILD_ACTION}" != "build" ]]; then
  echo "Skipping Muesli CI checks for non-build action: ${CI_XCODEBUILD_ACTION}"
  exit 0
fi

if [[ -x /opt/homebrew/bin/brew ]]; then
  eval "$(/opt/homebrew/bin/brew shellenv)"
elif [[ -x /usr/local/bin/brew ]]; then
  eval "$(/usr/local/bin/brew shellenv)"
fi

cd "${CI_PRIMARY_REPOSITORY_PATH:?CI_PRIMARY_REPOSITORY_PATH must be set}"
exec bash ./scripts/run_ci_xcode_cloud.sh
