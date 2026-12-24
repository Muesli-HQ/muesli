#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

for script in \
  "$ROOT_DIR/native/MuesliXcodeCloud/ci_scripts/ci_post_clone.sh" \
  "$ROOT_DIR/native/MuesliXcodeCloud/ci_scripts/ci_pre_xcodebuild.sh" \
  "$ROOT_DIR/scripts/run_ci_xcode_cloud.sh"; do
  test -x "$script" || { echo "FAIL: not executable: $script" >&2; exit 1; }
  bash -n "$script"
done

fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT

mkdir -p "$fixture/repo/scripts" "$fixture/repo/native/AIElementsSwift/Scripts" "$fixture/bin"
cp "$ROOT_DIR/scripts/run_ci_xcode_cloud.sh" "$fixture/repo/scripts/run_ci_xcode_cloud.sh"
chmod +x "$fixture/repo/scripts/run_ci_xcode_cloud.sh"

cat > "$fixture/repo/scripts/run_ci_test_shard.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
echo "shard $* scratch=${MUESLI_SWIFTPM_SCRATCH_PATH:-}" >> "$TEST_LOG"
if [[ "${FAIL_SHARD:-}" == "$*" ]]; then
  exit 13
fi
SH
chmod +x "$fixture/repo/scripts/run_ci_test_shard.sh"

cat > "$fixture/repo/scripts/test_packaged_cli.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
echo "cli build_system=${MUESLI_SWIFTPM_BUILD_SYSTEM:-} scratch=${MUESLI_SWIFTPM_SCRATCH_PATH:-}" >> "$TEST_LOG"
if [[ "${FAIL_CLI:-0}" == "1" ]]; then
  exit 14
fi
SH
chmod +x "$fixture/repo/scripts/test_packaged_cli.sh"

cat > "$fixture/repo/native/AIElementsSwift/Scripts/generate_icons.py" <<'PY'
print("stub")
PY

cat > "$fixture/bin/swift" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
echo "swift $*" >> "$TEST_LOG"
if [[ "${FAIL_SWIFT:-0}" == "1" ]]; then
  exit 15
fi
if [[ "${FAIL_SWIFT_RELEASE:-0}" == "1" && "$1" == "build" && "$*" == *"-c release"* ]]; then
  exit 17
fi
SH
cat > "$fixture/bin/python3" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
echo "python3 $*" >> "$TEST_LOG"
SH
cat > "$fixture/bin/git" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$1" == "rev-parse" && "$2" == "HEAD" ]]; then
  echo "${FAKE_HEAD:-1111111111111111111111111111111111111111}"
  exit 0
fi
echo "git $*" >> "$TEST_LOG"
if [[ "${FAIL_GIT_DIFF:-0}" == "1" && "$1" == "diff" ]]; then
  exit 16
fi
SH
chmod +x "$fixture/bin/swift" "$fixture/bin/python3" "$fixture/bin/git"

run_case() {
  local name="$1" branch="$2" expect_release="$3"
  local log="$fixture/$name.log"
  : > "$log"
  PATH="$fixture/bin:$PATH" \
  TEST_LOG="$log" \
  CI_BRANCH="$branch" \
  CI_COMMIT="1111111111111111111111111111111111111111" \
  MUESLI_XC_SCRATCH_ROOT="$fixture/scratch" \
  bash "$fixture/repo/scripts/run_ci_xcode_cloud.sh" >/dev/null

  local expected="$fixture/$name.expected"
  cat > "$expected" <<EOF
shard --prepare-only core scratch=$fixture/scratch/debug
shard --reuse-build core scratch=$fixture/scratch/debug
shard --reuse-build dictation-transcription scratch=$fixture/scratch/debug
shard --reuse-build meetings scratch=$fixture/scratch/debug
cli build_system=native scratch=$fixture/scratch/debug
swift test --package-path native/AIElementsSwift --scratch-path $fixture/scratch/ai-elements
python3 native/AIElementsSwift/Scripts/generate_icons.py
git diff --exit-code -- native/AIElementsSwift/Sources/AIElementsSwift/AIIcon.swift
EOF
  if [[ "$expect_release" == "1" ]]; then
    echo "swift build --package-path native/MuesliNative --scratch-path $fixture/scratch/release -c release --product MuesliNativeApp --force-resolved-versions" >> "$expected"
  fi
  diff -u "$expected" "$log"
}

SHA="1111111111111111111111111111111111111111"
OTHER_SHA="2222222222222222222222222222222222222222"
run_case pr_standard "ci/xcode-cloud/pr-42-1-$SHA" 0
run_case pr_release "ci/xcode-cloud/pr-release-42-1-$SHA" 1
run_case mq_run "ci/xcode-cloud/mq-42-1-$SHA" 1
run_case main_branch "main" 1

# Verify commit mismatch against CI_COMMIT fails closed.
if PATH="$fixture/bin:$PATH" \
   TEST_LOG="$fixture/mismatch.log" \
   CI_BRANCH="ci/xcode-cloud/pr-42-1-$SHA" \
   CI_COMMIT="$OTHER_SHA" \
   MUESLI_XC_SCRATCH_ROOT="$fixture/scratch" \
   bash "$fixture/repo/scripts/run_ci_xcode_cloud.sh" >/dev/null 2>&1; then
  echo "FAIL: CI_COMMIT mismatch did not fail" >&2
  exit 1
fi

# Verify HEAD mismatch against branch-embedded SHA fails closed even with CI_COMMIT unset or matching HEAD.
for ci_commit in "" "$SHA"; do
  if PATH="$fixture/bin:$PATH" \
     TEST_LOG="$fixture/mismatch_branch.log" \
     CI_BRANCH="ci/xcode-cloud/pr-42-1-$OTHER_SHA" \
     CI_COMMIT="$ci_commit" \
     MUESLI_XC_SCRATCH_ROOT="$fixture/scratch" \
     bash "$fixture/repo/scripts/run_ci_xcode_cloud.sh" >/dev/null 2>&1; then
    echo "FAIL: branch SHA mismatch did not fail (CI_COMMIT='$ci_commit')" >&2
    exit 1
  fi
done

# Verify malformed ci/xcode-cloud/* branch (missing SHA) fails closed.
if PATH="$fixture/bin:$PATH" \
   TEST_LOG="$fixture/malformed.log" \
   CI_BRANCH="ci/xcode-cloud/pr-42-1" \
   CI_COMMIT="$SHA" \
   MUESLI_XC_SCRATCH_ROOT="$fixture/scratch" \
   bash "$fixture/repo/scripts/run_ci_xcode_cloud.sh" >/dev/null 2>&1; then
  echo "FAIL: malformed branch name did not fail" >&2
  exit 1
fi

# Verify shard / CLI / icon diff / AIElements / release failures propagate.
for var_val in "FAIL_SHARD=--reuse-build meetings" "FAIL_CLI=1" "FAIL_GIT_DIFF=1" "FAIL_SWIFT=1"; do
  key="${var_val%%=*}"
  val="${var_val#*=}"
  if env "$key=$val" \
     PATH="$fixture/bin:$PATH" \
     TEST_LOG="$fixture/fail.log" \
     CI_BRANCH="ci/xcode-cloud/mq-42-1-$SHA" \
     CI_COMMIT="$SHA" \
     MUESLI_XC_SCRATCH_ROOT="$fixture/scratch" \
     bash "$fixture/repo/scripts/run_ci_xcode_cloud.sh" >/dev/null 2>&1; then
    echo "FAIL: $var_val did not propagate failure" >&2
    exit 1
  fi
done

# Verify release-specific failure actually reaches the release build command.
: > "$fixture/release_fail.log"
if FAIL_SWIFT_RELEASE=1 \
   PATH="$fixture/bin:$PATH" \
   TEST_LOG="$fixture/release_fail.log" \
   CI_BRANCH="ci/xcode-cloud/mq-42-1-$SHA" \
   CI_COMMIT="$SHA" \
   MUESLI_XC_SCRATCH_ROOT="$fixture/scratch" \
   bash "$fixture/repo/scripts/run_ci_xcode_cloud.sh" >/dev/null 2>&1; then
  echo "FAIL: FAIL_SWIFT_RELEASE did not propagate failure" >&2
  exit 1
fi
grep -q "swift build --package-path native/MuesliNative --scratch-path $fixture/scratch/release -c release --product MuesliNativeApp --force-resolved-versions" "$fixture/release_fail.log"

echo "Xcode Cloud runner script tests passed"
