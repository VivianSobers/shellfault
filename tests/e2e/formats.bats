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

@test "junit output is well-formed and counts the failure" {
  run run_corpus junit
  [ "$status" -eq 1 ]
  [[ "$output" == "<?xml"* ]]
  if command -v xmllint >/dev/null; then
    printf '%s\n' "$output" > "${BATS_TEST_TMPDIR}/r.xml"
    xmllint --noout "${BATS_TEST_TMPDIR}/r.xml"
    [ "$(xmllint --xpath 'count(//testcase)' "${BATS_TEST_TMPDIR}/r.xml")" = 8 ]
    [ "$(xmllint --xpath 'count(//testcase/failure[@type="DRIFT"])' "${BATS_TEST_TMPDIR}/r.xml")" = 1 ]
    [ "$(xmllint --xpath 'string(/testsuites/@failures)' "${BATS_TEST_TMPDIR}/r.xml")" = 1 ]
  fi
}

@test "json output has the findings and a case for each finding, and report prints the same" {
  command -v jq >/dev/null || skip "jq is needed"
  run run_corpus json
  [ "$status" -eq 1 ]
  local json="$output"
  [ "$(jq '.findings' <<< "$json")" = 1 ]
  [ "$(jq -r '[.trials[] | select(.finding)][0].case' <<< "$json")" = "cases/0004-crash-KILL-4" ]
  [ "$(jq -r '.rerun.finding' <<< "$json")" = false ]
  run sf report --format json "${BATS_TEST_TMPDIR}/out-json"
  [ "$status" -eq 1 ]
  [ "$output" = "$json" ]
}

@test "an unknown format is a usage error" {
  run sf report --format yaml "${BATS_TEST_TMPDIR}"
  [ "$status" -eq 2 ]
}
