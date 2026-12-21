#!/usr/bin/env bash

# Shared SwiftPM scratch-path resolution for local Muesli builds.
#
# Resolution precedence, unless disabled:
#   1. MUESLI_SWIFTPM_SCRATCH_PATH, when explicitly set
#   2. MUESLI_EXTERNAL_SPM_CACHE_ROOT/<channel>, when that root exists
#   3. ~/Library/Caches/muesli-spm/<channel>
#
# MUESLI_DISABLE_SWIFTPM_SCRATCH_PATH=1 takes precedence over all other path
# settings and lets SwiftPM use the package-local .build directory.

[[ -n "${_MUESLI_SPM_CACHE_LOADED:-}" ]] && return 0
_MUESLI_SPM_CACHE_LOADED=1

muesli_spm_scratch_disabled() {
  [[ "${MUESLI_DISABLE_SWIFTPM_SCRATCH_PATH:-0}" == "1" ]]
}

muesli_default_spm_cache_root() {
  local external_root="${MUESLI_EXTERNAL_SPM_CACHE_ROOT:-}"
  if [[ -n "$external_root" && -d "$external_root" ]]; then
    printf '%s\n' "$external_root"
  else
    printf '%s\n' "$HOME/Library/Caches/muesli-spm"
  fi
}

muesli_resolve_spm_scratch_path() {
  local channel="${1:-dev}"
  if [[ -n "${MUESLI_SWIFTPM_SCRATCH_PATH:-}" ]]; then
    printf '%s\n' "$MUESLI_SWIFTPM_SCRATCH_PATH"
    return 0
  fi
  if [[ -n "${MUESLI_SWIFTPM_SCRATCH_CHANNEL:-}" ]]; then
    channel="$MUESLI_SWIFTPM_SCRATCH_CHANNEL"
  fi
  printf '%s/%s\n' "$(muesli_default_spm_cache_root)" "$channel"
}

# Dev caches belong to installed app identities, including --release dev builds.
muesli_dev_slot() {
  case "$1" in
    MuesliDev) printf 'default\n' ;;
    MuesliDev[A-C]) printf '%s\n' "${1#MuesliDev}" ;;
    *) return 1 ;;
  esac
}

# Keep absolute paths stable when lanes/<slot> links to an existing warm cache.
muesli_slot_path() {
  local path
  path="$(muesli_resolve_spm_scratch_path "lanes/$1")"
  if [[ -L "$path" ]]; then
    (cd -P "$path" && pwd -P)
  else
    printf '%s\n' "$path"
  fi
}

# FD 9 stays open across dev-test.sh -> build_native_app.sh. Reuse that
# descriptor on entry from a parent holding the same lock (macOS has no flock CLI).
muesli_lock_slot() {
  local lock="$HOME/Library/Caches/muesli-spm/.lane-locks/$1.lock"
  mkdir -p "$(dirname "$lock")" || return 1
  if ! python3 -c 'import os,sys; sys.exit(not os.path.samefile(9, sys.argv[1]))' "$lock" 2>/dev/null; then
    exec 9>>"$lock" || return 1
  fi
  python3 - "$1" "${2:-}" <<'PYLOCK'
import fcntl, sys
try:
    fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    if sys.argv[2] == "--try":
        sys.exit(75)  # EX_TEMPFAIL. Only lock contention should be retried.
    sys.exit(f"Muesli slot {sys.argv[1]} is busy. Wait or choose a different slot.")
PYLOCK
}

muesli_spm_artifacts_dir() {
  local package_dir="$1"
  local scratch_path="${2:-}"
  if [[ -n "$scratch_path" ]]; then
    printf '%s/artifacts\n' "$scratch_path"
  else
    printf '%s/.build/artifacts\n' "$package_dir"
  fi
}
