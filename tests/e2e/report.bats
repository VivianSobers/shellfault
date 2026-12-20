#!/usr/bin/env bats

setup() {
  load '../helpers.bash'
  CORPUS_DIR="${BATS_TEST_DIRNAME}/../corpus"
}

@test "report prints what run printed" {
  run sf run --mode crash --out "${BATS_TEST_TMPDIR}/out" "${CORPUS_DIR}/append-twice/buggy.sh"
  [ "$status" -eq 1 ]
  local from_run="$output"
  local sessions=("${BATS_TEST_TMPDIR}"/out/session-*)

  run sf report "${sessions[0]}"
  [ "$status" -eq 1 ]
  [ "$output" = "$from_run" ]
}

@test "report on an output directory picks the newest session" {
  run sf run --mode crash --out "${BATS_TEST_TMPDIR}/out" "${CORPUS_DIR}/append-twice/buggy.sh"
  [ "$status" -eq 1 ]
  sleep 1
  run sf run --mode crash --out "${BATS_TEST_TMPDIR}/out" "${CORPUS_DIR}/append-twice/fixed.sh"
  [ "$status" -eq 0 ]
  local from_run="$output"

  run sf report "${BATS_TEST_TMPDIR}/out"
  [ "$status" -eq 0 ]
  [ "$output" = "$from_run" ]
}

@test "report on a directory without sessions is an error" {
  mkdir -p "${BATS_TEST_TMPDIR}/empty"
  run sf report "${BATS_TEST_TMPDIR}/empty"
  [ "$status" -eq 2 ]
  [[ "$output" == *"no session found"* ]]
}
