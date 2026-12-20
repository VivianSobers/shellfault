#!/usr/bin/env bats

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  TEST_CTL="$BATS_TEST_TMPDIR/ctl"
  WORK="$BATS_TEST_TMPDIR/work"
  mkdir -p "$TEST_CTL" "$WORK"
}

get_bashes() {
  local bashes_var="${SF_TEST_BASHES:-/bin/bash:/opt/homebrew/bin/bash}"
  local IFS=:
  # shellcheck disable=SC2086
  set -- $bashes_var
  printf '%s\n' "$@"
}

mkscript() {
  local path="$1"
  shift
  printf '%s\n' "$@" > "$path"
  chmod +x "$path"
}

# Runs the script with a fault armed, in its own process group so the fault's signal stays inside it.
run_faulted() {
  local bash_bin="$1"
  local script_path="$2"
  local fault="$3"
  rm -f "$TEST_CTL/trace.log" "$TEST_CTL/fault" "$TEST_CTL/fail-count"
  (
    cd "$WORK" || exit 1
    set -m
    SF_CTL="$TEST_CTL" SF_FAULT="$fault" BASH_ENV="$REPO_ROOT/src/preload.bash" "$bash_bin" "$script_path" &
    wait "$!"
  ) 2>/dev/null
}

@test "crash fires before the target boundary" {
  local script="$BATS_TEST_TMPDIR/script.sh"
  mkscript "$script" \
    "echo 1 >> out" \
    "echo 2 >> out" \
    "echo 3 >> out"

  for bash_bin in $(get_bashes); do
    rm -f "$WORK/out"
    local status=0
    run_faulted "$bash_bin" "$script" "crash:2:KILL" || status=$?
    [ "$status" -eq 137 ]
    [ "$(cat "$WORK/out")" = "1" ]
    grep -q $'^F\t2\tcrash\tKILL$' "$TEST_CTL/trace.log"
    [ "$(cat "$TEST_CTL/fault")" = "2" ]
  done
}

@test "crash inside a command substitution stops the whole run" {
  local script="$BATS_TEST_TMPDIR/script.sh"
  mkscript "$script" \
    "x=\$(echo a >> out; echo b >> out)" \
    "echo c >> out"

  for bash_bin in $(get_bashes); do
    rm -f "$WORK/out"
    local status=0
    run_faulted "$bash_bin" "$script" "crash:1/2:KILL" || status=$?
    [ "$status" -eq 137 ]
    [ "$(cat "$WORK/out")" = "a" ]
  done
}

@test "term lets the script's own trap run" {
  local script="$BATS_TEST_TMPDIR/script.sh"
  mkscript "$script" \
    "trap 'echo cleanup >> out; exit 1' TERM" \
    "echo 1 >> out" \
    "echo 2 >> out"

  for bash_bin in $(get_bashes); do
    rm -f "$WORK/out"
    run_faulted "$bash_bin" "$script" "crash:3:TERM" || true
    [ "$(tr '\n' ' ' < "$WORK/out")" = "1 cleanup " ]
    if grep -q $'^E\t' "$TEST_CTL/trace.log"; then return 1; fi
  done
}

@test "end fires after the last command and before the EXIT trap" {
  local script="$BATS_TEST_TMPDIR/script.sh"
  mkscript "$script" \
    "trap 'echo bye >> out' EXIT" \
    "echo 1 >> out" \
    "echo 2 >> out"

  for bash_bin in $(get_bashes); do
    rm -f "$WORK/out"
    local status=0
    run_faulted "$bash_bin" "$script" "crash:end:KILL" || status=$?
    [ "$status" -eq 137 ]
    [ "$(tr '\n' ' ' < "$WORK/out")" = "1 2 " ]
    grep -q $'^F\tend\tcrash\tKILL$' "$TEST_CTL/trace.log"
    grep -q $'^E\t' "$TEST_CTL/trace.log"
  done
}

@test "end fires when the script sets no EXIT trap" {
  local script="$BATS_TEST_TMPDIR/script.sh"
  mkscript "$script" \
    "echo 1 >> out"

  for bash_bin in $(get_bashes); do
    rm -f "$WORK/out"
    local status=0
    run_faulted "$bash_bin" "$script" "crash:end:KILL" || status=$?
    [ "$status" -eq 137 ]
    grep -q $'^F\tend\tcrash\tKILL$' "$TEST_CTL/trace.log"
  done
}

@test "armed end point runs subshell EXIT handlers and fires at the top level" {
  local script="$BATS_TEST_TMPDIR/script.sh"
  mkscript "$script" \
    "trap 'echo first >> out' EXIT" \
    "trap 'echo second >> out' EXIT INT" \
    "( trap 'echo sub >> out' EXIT; true )" \
    "exit 3"

  for bash_bin in $(get_bashes); do
    rm -f "$WORK/out"
    local status=0
    run_faulted "$bash_bin" "$script" "crash:end:KILL" || status=$?
    [ "$status" -eq 137 ]
    [ "$(tr '\n' ' ' < "$WORK/out")" = "sub " ]
    [ "$(grep -c $'^E\t' "$TEST_CTL/trace.log")" -eq 2 ]
    grep -q $'^F\tend\tcrash\tKILL$' "$TEST_CTL/trace.log"
  done
}

@test "an unreached point leaves the script's EXIT handler and status alone" {
  local script="$BATS_TEST_TMPDIR/script.sh"
  mkscript "$script" \
    "trap 'echo first >> out' EXIT" \
    "trap 'echo second >> out' EXIT INT" \
    "exit 3"

  for bash_bin in $(get_bashes); do
    rm -f "$WORK/out"
    local status=0
    run_faulted "$bash_bin" "$script" "crash:99:KILL" || status=$?
    [ "$status" -eq 3 ]
    [ "$(tr '\n' ' ' < "$WORK/out")" = "second " ]
  done
}

@test "marking the end records where the EXIT handlers start" {
  local script="$BATS_TEST_TMPDIR/script.sh"
  mkscript "$script" \
    "trap 'echo bye >> out' EXIT" \
    "echo 1 >> out"

  for bash_bin in $(get_bashes); do
    rm -f "$WORK/out"
    local status=0
    SF_MARK_END=1 run_faulted "$bash_bin" "$script" "" || status=$?
    [ "$status" -eq 0 ]
    [ "$(tr '\n' ' ' < "$WORK/out")" = "1 bye " ]
    grep -q $'^E\t3\t0$' "$TEST_CTL/trace.log"
  done
}

@test "a run without a fault behaves as before" {
  local script="$BATS_TEST_TMPDIR/script.sh"
  mkscript "$script" \
    "echo 1 >> out" \
    "exit 4"

  for bash_bin in $(get_bashes); do
    rm -f "$WORK/out"
    local status=0
    run_faulted "$bash_bin" "$script" "" || status=$?
    [ "$status" -eq 4 ]
    if grep -q $'^F\t' "$TEST_CTL/trace.log"; then return 1; fi
    [ ! -e "$TEST_CTL/fault" ]
  done
}

@test "failure before: the chosen call does not run and returns its status" {
  local script="$BATS_TEST_TMPDIR/script.sh"
  mkscript "$script" \
    "touch one" \
    "touch two || echo \"touch failed with \$?\" >> out" \
    "x=\$(touch three; echo \$?)" \
    "echo \"sub status \$x\" >> out"

  for bash_bin in $(get_bashes); do
    rm -f "$WORK"/one "$WORK"/two "$WORK"/three "$WORK/out"
    local status=0
    run_faulted "$bash_bin" "$script" "fail:touch:2:before:7:" || status=$?
    [ "$status" -eq 0 ]
    [ -e "$WORK/one" ]
    [ ! -e "$WORK/two" ]
    [ -e "$WORK/three" ]
    [ "$(tr '\n' ' ' < "$WORK/out")" = "touch failed with 7 sub status 0 " ]
    grep -q $'^F\t2\tfail\ttouch\t2\tbefore\t7\ttwo$' "$TEST_CTL/trace.log"
  done
}

@test "failure counts calls made inside command substitutions" {
  local script="$BATS_TEST_TMPDIR/script.sh"
  mkscript "$script" \
    "touch one" \
    "x=\$(touch two; echo \$?)" \
    "echo \"\$x\" > out"

  for bash_bin in $(get_bashes); do
    rm -f "$WORK"/one "$WORK"/two "$WORK/out"
    run_faulted "$bash_bin" "$script" "fail:touch:2:before:1:" || true
    [ -e "$WORK/one" ]
    [ ! -e "$WORK/two" ]
    [ "$(cat "$WORK/out")" = "1" ]
  done
}

@test "failure after: the call runs, then reports an error" {
  local script="$BATS_TEST_TMPDIR/script.sh"
  mkscript "$script" \
    "set -e" \
    "touch one" \
    "echo unreachable >> out"

  for bash_bin in $(get_bashes); do
    rm -f "$WORK"/one "$WORK/out"
    local status=0
    run_faulted "$bash_bin" "$script" "fail:touch:1:after:3:" || status=$?
    [ "$status" -eq 3 ]
    [ -e "$WORK/one" ]
    [ ! -e "$WORK/out" ]
  done
}

@test "failure covers calls by absolute path" {
  local touch_path
  touch_path="$(command -v touch)"
  local script="$BATS_TEST_TMPDIR/script.sh"
  mkscript "$script" \
    "\"$touch_path\" one" \
    "touch two"

  for bash_bin in $(get_bashes); do
    rm -f "$WORK"/one "$WORK"/two
    run_faulted "$bash_bin" "$script" "fail:touch:1:before:1:$touch_path" || true
    [ ! -e "$WORK/one" ]
    [ -e "$WORK/two" ]
  done
}
