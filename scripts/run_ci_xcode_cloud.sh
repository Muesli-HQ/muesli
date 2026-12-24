#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

if [[ -n "${MUESLI_XCODE_CLOUD_RELEASE_CHECK:-}" ]]; then
  case "$(printf '%s' "$MUESLI_XCODE_CLOUD_RELEASE_CHECK" | tr '[:upper:]' '[:lower:]')" in
    1|true|yes) RUN_RELEASE=1 ;;
    0|false|no) RUN_RELEASE=0 ;;
    *)
      echo "Invalid MUESLI_XCODE_CLOUD_RELEASE_CHECK value: ${MUESLI_XCODE_CLOUD_RELEASE_CHECK}" >&2
      exit 1
      ;;
  esac
else
  case "${CI_BRANCH:-}" in
    ci/xcode-cloud/mq-*|ci/xcode-cloud/pr-release-*|main)
      RUN_RELEASE=1
      ;;
    *)
      RUN_RELEASE=0
      ;;
  esac
fi

BRANCH_EXPECTED_COMMIT=""
if [[ "${CI_BRANCH:-}" == ci/xcode-cloud/* ]]; then
  if [[ "$CI_BRANCH" =~ ^ci/xcode-cloud/(pr|pr-release|mq)-[0-9]+-[0-9]+-([0-9a-f]{40})$ ]]; then
    BRANCH_EXPECTED_COMMIT="${BASH_REMATCH[2]}"
  else
    echo "Malformed Xcode Cloud CI branch name (expected trailing 40-char SHA): ${CI_BRANCH}" >&2
    exit 1
  fi
fi

if [[ "${MUESLI_XC_SKIP_COMMIT_CHECK:-0}" != "1" ]]; then
  if [[ -n "$BRANCH_EXPECTED_COMMIT" ]]; then
    actual_commit="$(git rev-parse HEAD)"
    if [[ "$actual_commit" != "$BRANCH_EXPECTED_COMMIT" ]]; then
      echo "Commit mismatch: expected branch SHA=${BRANCH_EXPECTED_COMMIT}, got HEAD=${actual_commit}" >&2
      exit 1
    fi
  fi
  if [[ -n "${CI_COMMIT:-}" ]]; then
    actual_commit="${actual_commit:-$(git rev-parse HEAD)}"
    if [[ "$actual_commit" != "$CI_COMMIT" ]]; then
      echo "Commit mismatch: expected CI_COMMIT=${CI_COMMIT}, got HEAD=${actual_commit}" >&2
      exit 1
    fi
  fi
fi

TMP_BASE="${TMPDIR:-/tmp}"
TMP_BASE="${TMP_BASE%/}"
SCRATCH_ROOT="${MUESLI_XC_SCRATCH_ROOT:-${TMP_BASE}/muesli-xc-spm}"
export MUESLI_SWIFTPM_SCRATCH_PATH="${SCRATCH_ROOT}/debug"
mkdir -p "$MUESLI_SWIFTPM_SCRATCH_PATH"

echo "=== Muesli Xcode Cloud CI ==="
echo "Branch: ${CI_BRANCH:-unknown}"
echo "Commit: ${CI_COMMIT:-unknown}"
echo "Scratch root: ${SCRATCH_ROOT}"
echo "Run release build: ${RUN_RELEASE}"

echo "=== Preparing debug SwiftPM build ==="
bash ./scripts/run_ci_test_shard.sh --prepare-only core

echo "=== Running core shard ==="
bash ./scripts/run_ci_test_shard.sh --reuse-build core

echo "=== Running dictation-transcription shard ==="
bash ./scripts/run_ci_test_shard.sh --reuse-build dictation-transcription

echo "=== Running meetings shard ==="
bash ./scripts/run_ci_test_shard.sh --reuse-build meetings

echo "=== Verifying packaged CLI bundle ==="
MUESLI_SWIFTPM_BUILD_SYSTEM=native ./scripts/test_packaged_cli.sh

echo "=== Testing AIElementsSwift and verifying generated icons ==="
swift test --package-path native/AIElementsSwift --scratch-path "${SCRATCH_ROOT}/ai-elements"
python3 native/AIElementsSwift/Scripts/generate_icons.py
git diff --exit-code -- native/AIElementsSwift/Sources/AIElementsSwift/AIIcon.swift

if [[ "$RUN_RELEASE" == "1" ]]; then
  echo "=== Building MuesliNativeApp (release) ==="
  swift build --package-path native/MuesliNative \
    --scratch-path "${SCRATCH_ROOT}/release" \
    -c release \
    --product MuesliNativeApp \
    --force-resolved-versions
fi

echo "=== Muesli Xcode Cloud CI passed ==="
