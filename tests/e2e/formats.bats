#!/usr/bin/env bats

setup() {
  load '../helpers.bash'
  CORPUS_DIR="${BATS_TEST_DIRNAME}/../corpus"
  GOLDEN_DIR="${BATS_TEST_DIRNAME}/../golden"
}

run_corpus() {
  sf run --format "$1" --fixture "${CORPUS_DIR}/in-place-config/fixture" --out "${BATS_TEST_TMPDIR}/out-$1" \
    "${CORPUS_DIR}/in-place-config/buggy.sh"
}

@test "tap output matches the golden file" {
  run run_corpus tap
  [ "$status" -eq 1 ]
  diff -u "${GOLDEN_DIR}/in-place-config.tap" <(printf '%s\n' "$output")
}

@test "an unknown format is a usage error" {
  run sf report --format yaml "${BATS_TEST_TMPDIR}"
  [ "$status" -eq 2 ]
}
