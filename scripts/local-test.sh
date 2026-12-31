#!/usr/bin/env bash
# Local SwiftPM tests. Reuse the first free slot across all checkouts.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/scripts/muesli_spm_cache.sh"
slots=(test test2)
if [[ "${1:-}" == --second ]]; then
  slots=(test2)
  shift
fi
for arg in "$@"; do
  case "$arg" in
    --scratch-path|--scratch-path=*|--build-path|--build-path=*|--package-path|--package-path=*|--skip-build)
      echo "Use the selected slot and rebuild against the current checkout." >&2
      exit 2 ;;
  esac
done
# Explicit overrides can point both logical slots at the same directory.
if muesli_spm_scratch_disabled || [[ -n "${MUESLI_SWIFTPM_SCRATCH_PATH:-}${MUESLI_SWIFTPM_SCRATCH_CHANNEL:-}" ]]; then
  slots=(test)
fi
waiting=0
while true; do
  for slot in "${slots[@]}"; do
    if muesli_lock_slot "$slot" --try; then
      break 2
    else
      status=$?
      [[ "$status" == 75 ]] || exit "$status"
    fi
  done
  if [[ "$waiting" == 0 ]]; then
    echo "Waiting for a free SwiftPM test slot. Retrying every 5 seconds." >&2
    waiting=1
  fi
  sleep 5
done
args=(test --package-path "$ROOT/native/MuesliNative")
if ! muesli_spm_scratch_disabled; then
  scratch="$(muesli_slot_path "$slot")"
  echo "Using SwiftPM scratch path: $scratch"
  args+=(--scratch-path "$scratch")
fi
exec swift "${args[@]}" "$@"
