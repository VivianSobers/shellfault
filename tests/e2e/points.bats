#!/usr/bin/env bats

setup() {
  load '../helpers.bash'
}

teardown() {
  if [ -d "shellfault-out" ]; then
    git clean -fd shellfault-out >/dev/null 2>&1 || true
  fi
}

@test "points lists boundaries and externals" {
  mkscript "target.sh" "echo hello; mkdir somedir"
  run sf points --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/target.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"target.sh:"* ]]
  [[ "$output" == *"external: "* ]]
}

@test "points warns when DEBUG trap is replaced" {
  mkscript "debug_trap.sh" "trap '' DEBUG; echo after"
  run sf points --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/debug_trap.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"warning:"* ]]
  [[ "$output" == *"DEBUG trap replaced; later points are not covered"* ]]
}

@test "points lists calls by command with the paths used and the ones it cannot wrap" {
  local touch_path
  touch_path="$(command -v touch)"
  mkscript "calls.sh" "touch a; \"$touch_path\" b; touch c; echo x | xargs rm -f; cmd=true; \$cmd"
  run sf points --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/calls.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"external: touch (3 calls, also as $touch_path)"* ]]
  [[ "$output" == *"external: xargs (1 call)"* ]]
  [[ "$output" == *"not wrappable: rm via xargs (1 call)"* ]]
  [[ "$output" == *"external: 1 call with a command name computed at run time, not wrappable"* ]]
}
