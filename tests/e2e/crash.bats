#!/usr/bin/env bats

setup() {
  load '../helpers.bash'
  CORPUS_DIR="${BATS_TEST_DIRNAME}/../corpus"
}

@test "crash mode finds the append that recovery repeats" {
  run sf run --mode crash --out "${BATS_TEST_TMPDIR}/out" "${CORPUS_DIR}/append-twice/buggy.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"DRIFT    crash KILL     end"* ]]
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

@test "exhaustive tries every boundary of a loop line" {
  mkscript "loop.sh" $'for i in 1 2 3 4; do\n  echo "$i" > "f$i"\ndone'
  run sf run --mode crash --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/loop.sh"
  [ "$status" -eq 0 ]
  local default_trials
  default_trials="$(grep -c '^PASS ' <<<"$output")"
  [[ "$output" == *"boundaries not first or last on their line"* ]]

  run sf run --mode crash --exhaustive --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/loop.sh"
  [ "$status" -eq 0 ]
  local all_trials
  all_trials="$(grep -c '^PASS ' <<<"$output")"
  [ "$all_trials" -gt "$default_trials" ]
}

@test "the same seed samples the same points" {
  mkscript "loop.sh" $'for i in 1 2 3 4 5 6; do\n  echo "$i" > "f$i"\ndone'
  run sf run --mode crash --sample 3 --seed 7 --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/loop.sh"
  [ "$status" -eq 0 ]
  local first
  first="$(grep '^PASS ' <<<"$output")"
  [[ "$output" == *"boundaries not in the sample"* ]]

  run sf run --mode crash --sample 3 --seed 7 --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/loop.sh"
  [ "$status" -eq 0 ]
  [ "$(grep '^PASS ' <<<"$output")" = "$first" ]
  # Three sampled boundaries plus the end point.
  [ "$(grep -c '^PASS ' <<<"$output")" -eq 4 ]
}

@test "sample without a seed is a usage error" {
  run sf run --sample 3 "${CORPUS_DIR}/append-twice/fixed.sh"
  [ "$status" -eq 2 ]
  [[ "$output" == *"--sample needs --seed"* ]]
}

@test "TERM finds a cleanup that only handles INT" {
  run sf run --mode crash -s TERM --out "${BATS_TEST_TMPDIR}/out" "${CORPUS_DIR}/cleanup-int-only/buggy.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"STUCK    crash TERM"* ]]
}

@test "TERM passes a cleanup on EXIT" {
  run sf run --mode crash -s TERM --out "${BATS_TEST_TMPDIR}/out" "${CORPUS_DIR}/cleanup-int-only/fixed.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"findings: 0"* ]]
}
