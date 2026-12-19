#!/usr/bin/env bats

setup() {
  load '../helpers.bash'
  CORPUS_DIR="${BATS_TEST_DIRNAME}/../corpus"
}

only_case() {
  local cases=("$1"/session-*/cases/*)
  [ "${#cases[@]}" -eq 1 ]
  printf '%s\n' "${cases[0]}"
}

@test "a finding gets a case directory with every file" {
  run sf run --mode crash --out "${BATS_TEST_TMPDIR}/out" "${CORPUS_DIR}/append-twice/buggy.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"cases in "* ]]
  local dir
  dir="$(only_case "${BATS_TEST_TMPDIR}/out")"
  [ "$(basename "$dir")" = "0003-crash-KILL-end" ]
  for f in case.json fixture.sha256 trace.log faulted.out recovery.out state.manifest state.diff reference.manifest reference.trace; do
    [ -f "$dir/$f" ]
  done
  [ ! -e "$dir/workspace" ]
  grep -q '^content list.txt$' "$dir/state.diff"
  grep -q '^+line$' "$dir/state.diff"
  grep -q $'^F\tend\tcrash\tKILL$' "$dir/trace.log"
}

@test "keep saves the recovered workspace" {
  run sf run --mode crash --keep --out "${BATS_TEST_TMPDIR}/out" "${CORPUS_DIR}/append-twice/buggy.sh"
  [ "$status" -eq 1 ]
  local dir
  dir="$(only_case "${BATS_TEST_TMPDIR}/out")"
  [ "$(cat "$dir/workspace/list.txt")" = $'line\nline' ]
}

@test "passing trials leave no case and no workspace" {
  run sf run --mode crash --out "${BATS_TEST_TMPDIR}/out" "${CORPUS_DIR}/append-twice/fixed.sh"
  [ "$status" -eq 0 ]
  [ -z "$(find "${BATS_TEST_TMPDIR}/out" -name cases -print -quit)" ]
  [ -z "$(find "${BATS_TEST_TMPDIR}/out" -path '*/runs/trial-*' -print -quit)" ]
}

@test "case json records the run and redacts secrets" {
  MY_API_TOKEN=hunter2-secret DB_PASSWORD=pw-secret PLAIN_VALUE=visible \
    run sf run --mode crash --out "${BATS_TEST_TMPDIR}/out" "${CORPUS_DIR}/append-twice/buggy.sh"
  [ "$status" -eq 1 ]
  local dir
  dir="$(only_case "${BATS_TEST_TMPDIR}/out")"
  local json="$dir/case.json"
  if grep -q 'hunter2-secret' "$json"; then return 1; fi
  if grep -q 'pw-secret' "$json"; then return 1; fi
  grep -q '"visible"' "$json"
  grep -q '"\[redacted\]"' "$json"
  for key in shellfault_version git_commit bash_path bash_version os kernel mode signal boundary_id seed timeout_s environment; do
    grep -q "\"$key\"" "$json"
  done
  grep -q '"verdict": "DRIFT"' "$json"
  grep -q '"bash_version": "[0-9]' "$json"
}
