#!/usr/bin/env bash
set -euo pipefail

: "${SHARD_NAME:?SHARD_NAME is required}"
: "${SIMULATOR_UDID:?SIMULATOR_UDID is required}"
: "${TEST_ARGUMENTS:?TEST_ARGUMENTS is required}"

SIMULATOR_DEVICE_TYPE="${SIMULATOR_DEVICE_TYPE:-iPhone 17}"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

XCTESTRUN_PATHS=(.derivedData/Build/Products/*.xctestrun)
if [[ ! -e "${XCTESTRUN_PATHS[0]}" ]]; then
  echo "::error::build-for-testing did not produce an .xctestrun file"
  exit 1
fi
FIRST_ATTEMPT_LOG=""
RESULTS_DIRECTORY="${RESULTS_DIRECTORY:-.ci-results/ios}"
mkdir -p "$RESULTS_DIRECTORY"
# Xcode refuses to overwrite a result bundle. Keep each invocation separate
# from earlier runs, including processes that finish after CI cancellation.
SHARD_RESULTS_DIRECTORY="$(mktemp -d "$RESULTS_DIRECTORY/run.XXXXXX")"
SIMULATOR_UDIDS=("$SIMULATOR_UDID")

run_bounded() {
  local seconds="$1"
  shift
  python3 -c 'import os, signal, subprocess, sys
try:
    process = subprocess.Popen(sys.argv[2:], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
except OSError:
    sys.exit(0)
try:
    process.wait(timeout=float(sys.argv[1]))
except subprocess.TimeoutExpired:
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    process.wait()' "$seconds" "$@" || true
}

delete_simulator() {
  local udid="$1"
  local timeout="${IOS_SIMCTL_CLEANUP_TIMEOUT_SECONDS:-30}"
  run_bounded "$timeout" xcrun simctl shutdown "$udid"
  run_bounded "$timeout" xcrun simctl delete "$udid"
}

cleanup() {
  local udid
  for udid in "${SIMULATOR_UDIDS[@]}"; do
    delete_simulator "$udid"
  done
  if [[ -n "$FIRST_ATTEMPT_LOG" ]]; then
    rm -f "$FIRST_ATTEMPT_LOG"
  fi
}
trap cleanup EXIT
FIRST_ATTEMPT_LOG="$(mktemp "${TMPDIR:-/tmp}/graftty-ios-test-shard.XXXXXX")"

simulator_is_available() {
  local timeout="${IOS_SIMCTL_CLEANUP_TIMEOUT_SECONDS:-30}"
  python3 -c 'import os, signal, subprocess, sys
timeout, udid = float(sys.argv[1]), "(" + sys.argv[2] + ")"
try:
    process = subprocess.Popen(["xcrun", "simctl", "list", "devices", "available"],
                               stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                               text=True, start_new_session=True)
except OSError:
    sys.exit(1)
try:
    output, _ = process.communicate(timeout=timeout)
except subprocess.TimeoutExpired:
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    process.communicate()
    sys.exit(1)
sys.exit(0 if process.returncode == 0 and udid in output else 1)' "$timeout" "$SIMULATOR_UDID"
}

destination_resolution_failed() {
  grep -Fq \
    "Unable to find a device matching the provided destination specifier:" \
    "$FIRST_ATTEMPT_LOG"
}

create_and_boot_simulator() {
  SIMULATOR_UDID="$(
    python3 "$SCRIPT_DIR/ci/create-ios-simulator.py" "Graftty CI ($SHARD_NAME) retry" "$SIMULATOR_DEVICE_TYPE"
  )" || return $?
  SIMULATOR_UDIDS+=("$SIMULATOR_UDID")
  export SIMULATOR_UDID
  if [[ -n "${GITHUB_ENV:-}" ]]; then
    echo "SIMULATOR_UDID=$SIMULATOR_UDID" >> "$GITHUB_ENV" || return $?
  fi
  xcrun simctl boot "$SIMULATOR_UDID" || return $?
  xcrun simctl bootstatus "$SIMULATOR_UDID" -b
}

run_test_shard() {
  python3 -B "$SCRIPT_DIR/ci/run-ios-xcodebuild.py" xcodebuild \
    -xctestrun "${XCTESTRUN_PATHS[0]}" \
    -destination "platform=iOS Simulator,id=$SIMULATOR_UDID" \
    -destination-timeout 60 \
    -test-timeouts-enabled YES \
    -default-test-execution-time-allowance "${IOS_TEST_DEFAULT_TIMEOUT_SECONDS:-90}" \
    -maximum-test-execution-time-allowance "${IOS_TEST_MAX_TIMEOUT_SECONDS:-180}" \
    -resultBundlePath "$SHARD_RESULTS_DIRECTORY/batch-$TEST_BATCH-attempt-$1.xcresult" \
    "${TEST_ARGUMENTS_ARRAY[@]}" \
    test-without-building
}

run_with_recovery() {
  # xcodebuild occasionally loses a freshly booted simulator when CoreSimulator
  # restarts after first-boot data migration. Preserve every ordinary build/test
  # failure, but recover once when exit 70 coincides with a missing or rejected
  # destination, or the launcher detects that xcodebuild never emitted output.
  run_test_shard 1 2>&1 | tee "$FIRST_ATTEMPT_LOG"
  PIPELINE_STATUSES=("${PIPESTATUS[@]}")
  TEST_STATUS="${PIPELINE_STATUSES[0]}"
  if [[ "${PIPELINE_STATUSES[1]}" -ne 0 ]]; then
    return "${PIPELINE_STATUSES[1]}"
  fi

  if [[ "$TEST_STATUS" -eq 0 ]]; then
    return 0
  fi
  if [[ "$TEST_STATUS" -eq 124 ]] && grep -Fq '::warning::xcodebuild produced no startup output' "$FIRST_ATTEMPT_LOG"; then
    echo "::warning::Recreating simulator $SIMULATOR_UDID after silent xcodebuild startup; retrying shard once"
  elif [[ "$TEST_STATUS" -eq 70 ]] && { destination_resolution_failed || ! simulator_is_available; }; then
    echo "::warning::iOS simulator $SIMULATOR_UDID became unavailable to xcodebuild; recreating it and retrying shard once"
  else
    return "$TEST_STATUS"
  fi

  delete_simulator "$SIMULATOR_UDID"
  create_and_boot_simulator || return $?
  run_test_shard 2
}

# Preserve separate integration test processes while reusing the booted device.
# Run every batch even if one fails, retaining the first failure status.
TEST_BATCH=0
OVERALL_STATUS=0
while IFS= read -r arguments; do
  [[ -n "$arguments" ]] || continue
  TEST_BATCH=$((TEST_BATCH + 1))
  read -r -a TEST_ARGUMENTS_ARRAY <<< "$arguments"
  echo "::group::$SHARD_NAME batch $TEST_BATCH"
  if run_with_recovery; then
    :
  else
    status=$?
    if [[ "$OVERALL_STATUS" -eq 0 ]]; then OVERALL_STATUS=$status; fi
  fi
  echo "::endgroup::"
done <<< "$TEST_ARGUMENTS"
[[ "$TEST_BATCH" -gt 0 ]] || { echo "::error::No iOS test batches selected"; exit 1; }
exit "$OVERALL_STATUS"
