#!/usr/bin/env bats

setup() {
  load '../helpers.bash'
  CORPUS_DIR="${BATS_TEST_DIRNAME}/../corpus"
}

@test "crash mode finds the append that recovery repeats" {
  run sf run --mode crash --out "${BATS_TEST_TMPDIR}/out" "${CORPUS_DIR}/append-twice/buggy.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"DRIFT    crash KILL end"* ]]
  [[ "$output" == *"crash: 3 trials: 2 PASS, 1 DRIFT"* ]]
}

@test "crash mode passes the fixed append" {
  run sf run --mode crash --out "${BATS_TEST_TMPDIR}/out" "${CORPUS_DIR}/append-twice/fixed.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"crash: 4 trials: 4 PASS"* ]]
  [[ "$output" == *"findings: 0"* ]]
}

@test "one line per trial names the point and the command" {
  mkscript "two.sh" $'echo a >> log\necho b >> log'
  run sf run --mode crash --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/two.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"two.sh:2  echo a >> log"* ]]
  [[ "$output" == *"two.sh:3  echo b >> log"* ]]
  [[ "$output" == *"skipped: 0 boundaries"* ]]
}

@test "an unknown mode is a usage error" {
  run sf run --mode sideways "${CORPUS_DIR}/append-twice/fixed.sh"
  [ "$status" -eq 2 ]
  [[ "$output" == *"invalid mode: sideways"* ]]
}
