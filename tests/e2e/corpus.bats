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
