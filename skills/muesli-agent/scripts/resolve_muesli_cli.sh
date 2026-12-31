#!/usr/bin/env bash
set -euo pipefail

# Repository-only runner. Keep the selected executable and its data together.
lane=""
if [[ "${1:-}" == --lane ]]; then
  if [[ ! "${2:-}" =~ ^[ABC]$ ]]; then
    echo "Expected --lane A, B, or C." >&2
    exit 2
  fi
  lane="$2"
  shift 2
fi
if [[ "${1:-}" != -- || $# -lt 2 ]]; then
  echo "Usage: $0 [--lane A|B|C] -- <CLI command> [arguments...]" >&2
  exit 2
fi
shift

# CLI flags override environment defaults, so a lane invocation must not accept
# an override that could redirect reads or writes to another app's data.
for arg in "$@"; do
  case "$arg" in
    --db-path|--db-path=*|--support-dir|--support-dir=*)
      echo "The development runner selects its own database and support directory." >&2
      exit 2
      ;;
  esac
done

support_dir="$HOME/Library/Application Support/MuesliDev$lane"
cli="/Applications/MuesliDev$lane.app/Contents/MacOS/muesli-cli"
[[ -x "$cli" ]] || { echo "Missing development CLI: $cli" >&2; exit 1; }
exec env MUESLI_DB_PATH="$support_dir/muesli.db" MUESLI_SUPPORT_DIR="$support_dir" "$cli" "$@"
