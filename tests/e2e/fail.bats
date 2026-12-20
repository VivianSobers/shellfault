#!/usr/bin/env bats

setup() {
  load '../helpers.bash'
}

@test "fail mode fails each chosen call once and recovers" {
  mkscript "copy.sh" $'set -euo pipefail\nmkdir -p out\nfor f in a b c; do\n  touch "out/$f"\ndone'
  run sf run --mode fail --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/copy.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"PASS     fail  mkdir#1  "*"copy.sh:3  mkdir -p out"* ]]
  [[ "$output" == *"PASS     fail  touch#1  "* ]]
  [[ "$output" == *"PASS     fail  touch#3  "* ]]
  [[ "$output" != *"touch#2"* ]]
  [[ "$output" == *"fail (before): 3 trials: 3 PASS"* ]]
  [[ "$output" == *"skipped: 1 call not first or last of their command on their line"* ]]
}

@test "exhaustive fail mode tries every call" {
  mkscript "copy.sh" $'set -euo pipefail\nfor f in a b c; do\n  touch "$f"\ndone'
  run sf run --mode fail --exhaustive --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/copy.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"touch#2"* ]]
  [[ "$output" == *"fail (before): 3 trials: 3 PASS"* ]]
}

@test "fail mode lists the calls it could not wrap" {
  mkscript "via.sh" $'echo a | xargs touch'
  run sf run --mode fail --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/via.sh"
  [[ "$output" == *"not wrappable: touch via xargs (1 call)"* ]]
}

@test "an injected failure that the script reports is not a finding" {
  mkscript "strict.sh" $'set -euo pipefail\ncp /dev/null copied\necho ok > status'
  run sf run --mode fail --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/strict.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"PASS     fail  cp#1"* ]]
}

@test "an ignored failure that leaves the wrong state is silent" {
  mkscript "ignore.sh" $'cp /dev/null copied || true\necho ok > status'
  run sf run --mode fail --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/ignore.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"SILENT   fail  cp#1"* ]]
  local cases=("${BATS_TEST_TMPDIR}"/out/session-*/cases/*)
  [ "$(basename "${cases[0]}")" = "0001-fail-cp_1-before" ]
  grep -q '"verdict": "SILENT"' "${cases[0]}/case.json"
  grep -q '"command": "cp"' "${cases[0]}/case.json"
}

@test "both modes run by default, each with its own summary" {
  mkscript "two.sh" $'set -euo pipefail\nmkdir -p out\ntouch out/a'
  run sf run --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/two.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"PASS     crash KILL"* ]]
  [[ "$output" == *"PASS     fail  touch#1"* ]]
  [[ "$output" == *$'\ncrash: 4 trials: 4 PASS\n'* ]]
  [[ "$output" == *$'\nfail (before): 2 trials: 2 PASS\n'* ]]
  # Trial numbers carry on from crash to fail, so case directories never collide.
  local first_fail
  first_fail="$(grep -n 'fail  ' <<<"$output" | head -1 | cut -d: -f1)"
  local last_crash
  last_crash="$(grep -n 'crash KILL' <<<"$output" | tail -1 | cut -d: -f1)"
  [ "$first_fail" -gt "$last_crash" ]
}
