#!/usr/bin/env bats

# Each corpus pair: the buggy script gets its expected verdict, the fixed one passes.

setup() {
  load '../helpers.bash'
  CORPUS_DIR="${BATS_TEST_DIRNAME}/../corpus"
}

@test "stale lock: a killed run leaves the lock and recovery is stuck" {
  run sf run --mode crash --out "${BATS_TEST_TMPDIR}/out" "${CORPUS_DIR}/stale-lock/buggy.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"STUCK    crash KILL"*"echo \"installed\" > state"* ]]
}

@test "stale lock: taking over a dead holder's lock passes" {
  run sf run --mode crash --out "${BATS_TEST_TMPDIR}/out" "${CORPUS_DIR}/stale-lock/fixed.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"findings: 0"* ]]
}

@test "in place config: a half-written append is repeated on recovery" {
  run sf run --mode crash --fixture "${CORPUS_DIR}/in-place-config/fixture" --out "${BATS_TEST_TMPDIR}/out" "${CORPUS_DIR}/in-place-config/buggy.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"DRIFT    crash KILL"*"echo \"port=8080\" >> app.conf"* ]]
  local diffs=("${BATS_TEST_TMPDIR}"/out/session-*/cases/*/state.diff)
  grep -q '^+# added by setup$' "${diffs[0]}"
}

@test "in place config: write to a temporary file and rename passes" {
  run sf run --mode crash --fixture "${CORPUS_DIR}/in-place-config/fixture" --out "${BATS_TEST_TMPDIR}/out" "${CORPUS_DIR}/in-place-config/fixed.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"findings: 0"* ]]
}

@test "hidden set -e: failures inside a condition and a substitution are silent" {
  run sf run --mode fail --fixture "${CORPUS_DIR}/hidden-set-e/fixture" --out "${BATS_TEST_TMPDIR}/out" "${CORPUS_DIR}/hidden-set-e/buggy.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"SILENT   fail  cp#1"* ]]
  [[ "$output" == *"SILENT   fail  cat#1"* ]]
}

@test "hidden set -e: failures that stop the script pass" {
  run sf run --mode fail --fixture "${CORPUS_DIR}/hidden-set-e/fixture" --out "${BATS_TEST_TMPDIR}/out" "${CORPUS_DIR}/hidden-set-e/fixed.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"findings: 0"* ]]
}

@test "unchecked download: a failed fetch installs an empty file silently" {
  run sf run --mode fail --fixture "${CORPUS_DIR}/unchecked-download/fixture" --out "${BATS_TEST_TMPDIR}/out" "${CORPUS_DIR}/unchecked-download/buggy.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"SILENT   fail  fetch#1"* ]]
}

@test "unchecked download: a checked fetch passes" {
  run sf run --mode fail --fixture "${CORPUS_DIR}/unchecked-download/fixture" --out "${BATS_TEST_TMPDIR}/out" "${CORPUS_DIR}/unchecked-download/fixed.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"PASS     fail  fetch#1"* ]]
  [[ "$output" == *"findings: 0"* ]]
}
