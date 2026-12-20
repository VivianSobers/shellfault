#!/usr/bin/env bats

setup() {
  load '../helpers.bash'
  CORPUS_DIR="${BATS_TEST_DIRNAME}/../corpus"
}

# The output of a run without the session directory, which differs between runs.
summary_of() {
  # shellcheck disable=SC2001 # the pattern needs a bracket expression
  sed -e "s|${BATS_TEST_TMPDIR}/[^ )]*|DIR|g" <<< "$1"
}

@test "-j 4 prints the same rows and writes the same cases as -j 1" {
  run sf run -j 1 --fixture "${CORPUS_DIR}/in-place-config/fixture" --exhaustive --out "${BATS_TEST_TMPDIR}/one" "${CORPUS_DIR}/in-place-config/buggy.sh"
  [ "$status" -eq 1 ]
  local serial
  serial="$(summary_of "$output")"
  run sf run -j 4 --fixture "${CORPUS_DIR}/in-place-config/fixture" --exhaustive --out "${BATS_TEST_TMPDIR}/four" "${CORPUS_DIR}/in-place-config/buggy.sh"
  [ "$status" -eq 1 ]
  [ "$(summary_of "$output")" = "$serial" ]
  [ "$(cd "${BATS_TEST_TMPDIR}"/one/session-*/cases && ls)" = "$(cd "${BATS_TEST_TMPDIR}"/four/session-*/cases && ls)" ]
  # No result files or trial directories are left behind.
  local left=("${BATS_TEST_TMPDIR}"/four/session-*/runs/trial-*)
  [ ! -e "${left[0]}" ]
}

@test "-j needs a positive number" {
  mkscript "t.sh" "echo hi > out"
  run sf run -j 0 "${BATS_TEST_TMPDIR}/t.sh"
  [ "$status" -eq 2 ]
}
