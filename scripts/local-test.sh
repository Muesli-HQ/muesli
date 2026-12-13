#!/usr/bin/env bash
# Local SwiftPM tests. A second independent invocation can opt into test2.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/scripts/muesli_spm_cache.sh"
slot=test
if [[ "${1:-}" == --second ]]; then
  slot=test2
  shift
fi
for arg in "$@"; do
  case "$arg" in
    --scratch-path|--scratch-path=*|--build-path|--build-path=*|--package-path|--package-path=*|--skip-build)
      echo "Use the selected slot and rebuild against the current checkout." >&2
      exit 2 ;;
  esac
done
muesli_lock_slot "$slot"
args=(test --package-path "$ROOT/native/MuesliNative")
if ! muesli_spm_scratch_disabled; then
  scratch="$(muesli_slot_path "$slot")"
  echo "Using SwiftPM scratch path: $scratch"
  args+=(--scratch-path "$scratch")
fi
exec swift "${args[@]}" "$@"
