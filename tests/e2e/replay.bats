#!/usr/bin/env bats

setup() {
  load '../helpers.bash'
  CORPUS_DIR="${BATS_TEST_DIRNAME}/../corpus"
}

make_case() {
  run sf run --mode crash --out "${BATS_TEST_TMPDIR}/out" "${CORPUS_DIR}/append-twice/buggy.sh"
  [ "$status" -eq 1 ]
  local cases=("${BATS_TEST_TMPDIR}"/out/session-*/cases/*)
  CASE_DIR="${cases[0]}"
}

@test "replay reproduces a recorded case" {
  make_case
  run sf replay "$CASE_DIR"
  [ "$status" -eq 0 ]
  [ "$output" = "REPRODUCED: DRIFT" ]
  [ ! -e "$CASE_DIR/replay" ]
}

@test "replay reports a case that no longer reproduces as flaky" {
  make_case
  sed -i.bak 's/"verdict": "DRIFT"/"verdict": "STUCK"/' "$CASE_DIR/case.json"
  run sf replay "$CASE_DIR"
  [ "$status" -eq 1 ]
  [[ "$output" == "FLAKY: recorded STUCK, got DRIFT"* ]]
}

@test "replay refuses a fixture that changed" {
  local fixture="${BATS_TEST_TMPDIR}/fixture"
  mkdir -p "$fixture"
  echo "one" > "$fixture/seed.txt"
  mkscript "grow.sh" "cat seed.txt >> grown.txt"
  run sf run --mode crash --fixture "$fixture" --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/grow.sh"
  [ "$status" -eq 1 ]
  local cases=("${BATS_TEST_TMPDIR}"/out/session-*/cases/*)
  echo "two" > "$fixture/seed.txt"
  run sf replay "${cases[0]}"
  [ "$status" -eq 2 ]
  [[ "$output" == *"changed since the case was recorded"* ]]
}

@test "replay of a missing case is an error" {
  run sf replay "${BATS_TEST_TMPDIR}/no-such-case"
  [ "$status" -eq 2 ]
  [[ "$output" == *"cannot read case.json"* ]]
}

@test "replay can open a shell at the end of recovery" {
  make_case
  local fake_shell="${BATS_TEST_TMPDIR}/fake-shell"
  # shellcheck disable=SC2016
  printf '%s\n' '#!/bin/sh' 'echo "shell cwd: $(pwd)"' 'cat list.txt' > "$fake_shell"
  chmod +x "$fake_shell"
  SHELL="$fake_shell" run sf replay --shell "$CASE_DIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"shell cwd: "*"/replay/runs/replay/ws"* ]]
  [[ "$output" == *$'line\nline'* ]]
}

@test "replay can open a shell at the crash point" {
  make_case
  local fake_shell="${BATS_TEST_TMPDIR}/fake-shell"
  # shellcheck disable=SC2016
  printf '%s\n' '#!/bin/sh' 'echo "lines at crash: $(wc -l < list.txt | tr -d " ")"' > "$fake_shell"
  chmod +x "$fake_shell"
  SHELL="$fake_shell" run sf replay --shell=crash "$CASE_DIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"lines at crash: 1"* ]]
}
