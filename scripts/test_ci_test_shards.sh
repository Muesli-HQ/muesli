#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
test_root="$repo_root/native/MuesliNative/Tests/MuesliTests"
baseline="$repo_root/scripts/ci_unsharded_test_suites.txt"
runner="$repo_root/scripts/run_ci_test_shard.sh"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

export LC_ALL=C

find "$test_root" "$test_root/../GemmaAudioEvaluationTests" -type f -name '*.swift' -print0 \
  | xargs -0 perl -ne '
  # Cheap source hint for conventional implicit suites. The native shard
  # independently checks every method reported by the built test binary.
  if (/^(?:(?:private|internal|package|public|open|final)\s+)*(?:class|struct|actor|enum)\s+([A-Za-z_][A-Za-z0-9_]*Tests)\b/) {
    $candidate = $1;
  }
  if ($candidate && /^\s*\@Test\b/) {
    print "$candidate\n";
    undef $candidate;
  }
  undef $candidate if /^}/ || eof;
  if (/^\s*\@Suite(?:\s|\()/) {
    $awaiting_suite_type = 1;
    next;
  }
  if ($awaiting_suite_type &&
      /^\s*(?:(?:private|internal|package|public|open|final)\s+)*(?:class|struct|actor|enum)\s+([A-Za-z_][A-Za-z0-9_]*)/) {
    print "$1\n";
    $awaiting_suite_type = 0;
  }
' \
  | sort -u > "$tmp_dir/discovered"

for shard in core dictation-transcription meetings; do
  bash "$runner" --list-filters "$shard"
done | sort > "$tmp_dir/assigned"
duplicates="$(uniq -d "$tmp_dir/assigned")"
if [[ -n "$duplicates" ]]; then
  echo "Duplicate CI shard assignments: $duplicates" >&2
  exit 1
fi

# The crash-only diagnostic must cover each core suite exactly once.
python3 "$repo_root/scripts/diagnose_core_crash.py" --list-groups > "$tmp_dir/core-diagnostic"
awk '{print $2}' "$tmp_dir/core-diagnostic" | sort > "$tmp_dir/core-diagnostic-suites"
bash "$runner" --list-filters core | sort > "$tmp_dir/core-suites"
if ! cmp -s "$tmp_dir/core-suites" "$tmp_dir/core-diagnostic-suites"; then
  echo "Core crash diagnostic groups must cover every core suite exactly once" >&2
  exit 1
fi
if [[ "$(awk '{print $1}' "$tmp_dir/core-diagnostic" | sort -u | wc -l | tr -d ' ')" != 4 ]]; then
  echo "Core crash diagnostics must contain four nonempty groups" >&2
  exit 1
fi

sed '/^[[:space:]]*#/d; /^[[:space:]]*$/d' "$baseline" \
  | sort -u > "$tmp_dir/baseline"

comm -23 "$tmp_dir/assigned" "$tmp_dir/discovered" > "$tmp_dir/unknown-filters"
comm -23 "$tmp_dir/discovered" "$tmp_dir/assigned" > "$tmp_dir/unassigned"
comm -23 "$tmp_dir/unassigned" "$tmp_dir/baseline" > "$tmp_dir/new-unassigned"
comm -23 "$tmp_dir/baseline" "$tmp_dir/unassigned" > "$tmp_dir/stale-baseline"

failed=false
if [[ -s "$tmp_dir/unknown-filters" ]]; then
  echo "CI shard filters that do not match a test suite:" >&2
  sed 's/^/  - /' "$tmp_dir/unknown-filters" >&2
  failed=true
fi
if [[ -s "$tmp_dir/new-unassigned" ]]; then
  echo "New test suites missing from every required CI shard:" >&2
  sed 's/^/  - /' "$tmp_dir/new-unassigned" >&2
  echo "Assign each suite in scripts/run_ci_test_shard.sh." >&2
  failed=true
fi
if [[ -s "$tmp_dir/stale-baseline" ]]; then
  echo "Stale legacy-unsharded entries:" >&2
  sed 's/^/  - /' "$tmp_dir/stale-baseline" >&2
  echo "Remove entries that were deleted or assigned to a shard." >&2
  failed=true
fi

# UI timing and deadline-bound Vidshot media processing need the serial shard,
# not competition with the concurrent core run.
for suite in ComputerUseSettingsTests NotchIndicatorTests FeedbackCaptureLifecycleTests FeedbackCapturePillTests FeedbackCaptureTranscriptTests FeedbackCaptureContextFinalizerTests; do
  if ! bash "$runner" --list-filters dictation-transcription | grep -Fx "$suite" > /dev/null; then
    echo "$suite must run in the serialized dictation-transcription shard" >&2
    failed=true
  fi
  if bash "$runner" --list-filters core | grep -Fx "$suite" > /dev/null; then
    echo "$suite must not also run in the parallel core shard" >&2
    failed=true
  fi
done

if [[ "$failed" == true ]]; then
  exit 1
fi

echo "CI test shard assignments verified ($(wc -l < "$tmp_dir/assigned" | tr -d ' ') assigned, $(wc -l < "$tmp_dir/baseline" | tr -d ' ') legacy-unsharded)."

python3 "$repo_root/scripts/test_diagnose_core_crash.py"
bash "$repo_root/scripts/test_sample_core_test_hang.sh"
bash "$repo_root/scripts/test_ci_metallib_scratch_path.sh"
python3 "$repo_root/scripts/test_ci_test_coverage_audit.py"
