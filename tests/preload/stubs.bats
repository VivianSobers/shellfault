#!/usr/bin/env bats

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  TEST_CTL="$BATS_TEST_TMPDIR/ctl"
  WORK="$BATS_TEST_TMPDIR/work"
  STUBS="$BATS_TEST_TMPDIR/stubs"
  BIN="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$TEST_CTL" "$WORK" "$STUBS" "$BIN"
  # Stand-ins for the real commands: if a stub lets a call through, they leave a file behind.
  for cmd in curl git rsync useradd; do
    printf '#!/bin/sh\necho "%s $*" >> "%s/real-calls"\n' "$cmd" "$BATS_TEST_TMPDIR" > "$BIN/$cmd"
    chmod +x "$BIN/$cmd"
  done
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

run_stubbed() {
  local bash_bin="$1"
  local script_path="$2"
  local stub_list="$3"
  rm -f "$TEST_CTL/trace.log" "$TEST_CTL/effects.log" "$BATS_TEST_TMPDIR/real-calls"
  (
    cd "$WORK" || exit 1
    PATH="$BIN:$PATH" SF_CTL="$TEST_CTL" SF_STUBS="$stub_list" SF_STUBS_DIR="$STUBS" \
      BASH_ENV="$REPO_ROOT/src/preload.bash" "$bash_bin" "$script_path" < /dev/null
  )
}

@test "a stubbed command is journaled with its arguments and directory, not run" {
  local script="$BATS_TEST_TMPDIR/script.sh"
  mkscript "$script" \
    "set -e" \
    "mkdir -p sub" \
    "cd sub" \
    "curl -X POST 'https://h.example/a b'" \
    "echo after > ../after"

  for bash_bin in $(get_bashes); do
    rm -rf "${WORK:?}"/*
    run_stubbed "$bash_bin" "$script" "curl"
    [ -e "$WORK/after" ]
    [ ! -e "$BATS_TEST_TMPDIR/real-calls" ]
    grep -q $'^curl\t-X POST https://h.example/a\\\\ b\t'"$WORK/sub"$'\t-$' "$TEST_CTL/effects.log"
  done
}

@test "a stub reached by its full path is journaled too" {
  local script="$BATS_TEST_TMPDIR/script.sh"
  mkscript "$script" "\"$BIN/curl\" https://h.example"

  for bash_bin in $(get_bashes); do
    run_stubbed "$bash_bin" "$script" "curl"
    [ ! -e "$BATS_TEST_TMPDIR/real-calls" ]
    grep -q $'^curl\thttps://h.example\t' "$TEST_CTL/effects.log"
  done
}

@test "a stubbed command run through command is journaled, not run" {
  local script="$BATS_TEST_TMPDIR/script.sh"
  mkscript "$script" \
    "command curl -s https://h.example/c" \
    "command -p curl https://h.example/p" \
    "command -v curl > found" \
    "command git status" \
    "command git push origin main"

  for bash_bin in $(get_bashes); do
    rm -rf "${WORK:?}"/*
    run_stubbed "$bash_bin" "$script" "curl git:push"
    grep -q $'^curl\t-s https://h.example/c\t' "$TEST_CTL/effects.log"
    grep -q $'^curl\thttps://h.example/p\t' "$TEST_CTL/effects.log"
    grep -q $'^git\tpush origin main\t' "$TEST_CTL/effects.log"
    # command -v still names the real command, and commands without a stub still run.
    [ "$(cat "$WORK/found")" = "$BIN/curl" ]
    [ "$(cat "$BATS_TEST_TMPDIR/real-calls")" = "git status" ]
  done
}

@test "a bash stub can run the real command through command" {
  local script="$BATS_TEST_TMPDIR/script.sh"
  mkscript "$script" "git clone https://h.example/r.git"
  cat > "$STUBS/git.bash" <<'STUB'
git() {
  command git local "$@"
}
STUB

  for bash_bin in $(get_bashes); do
    run_stubbed "$bash_bin" "$script" "git"
    [ "$(cat "$BATS_TEST_TMPDIR/real-calls")" = "git local clone https://h.example/r.git" ]
    [ "$(grep -c '^git' "$TEST_CTL/effects.log")" = "1" ]
  done
}

@test "a default stub is defined only for a command that is installed" {
  local script="$BATS_TEST_TMPDIR/script.sh"
  mkscript "$script" \
    "type -p sfabsent > /dev/null && echo found >> seen" \
    "command -v sfabsent > /dev/null && echo found >> seen" \
    "sfabsent 2> /dev/null; echo \"status \$?\" >> seen" \
    "type -p sfscripted > /dev/null && echo scripted >> seen" \
    "command -v sfscripted > /dev/null && echo scripted >> seen" \
    "sfscripted"
  : > "$STUBS/sfscripted.scenario"

  for bash_bin in $(get_bashes); do
    rm -rf "${WORK:?}"/*
    run_stubbed "$bash_bin" "$script" "sfabsent sfscripted"
    [ "$(cat "$WORK/seen")" = "status 127
scripted
scripted" ]
    [ "$(cut -f1 "$TEST_CTL/effects.log")" = "sfscripted" ]
  done
}

@test "piped input is hashed" {
  local script="$BATS_TEST_TMPDIR/script.sh"
  mkscript "$script" "printf 'payload' | curl -d @- https://h.example"

  for bash_bin in $(get_bashes); do
    run_stubbed "$bash_bin" "$script" "curl"
    local want
    want="$(printf 'payload' | cksum)"
    want="${want%% *}"
    grep -q $'\t'"$want"'$' "$TEST_CTL/effects.log"
  done
}

@test "git push is stubbed and other git commands run" {
  local script="$BATS_TEST_TMPDIR/script.sh"
  mkscript "$script" "git status" "git -C x push origin main"

  for bash_bin in $(get_bashes); do
    run_stubbed "$bash_bin" "$script" "git:push"
    [ "$(cat "$BATS_TEST_TMPDIR/real-calls")" = "git status" ]
    grep -q $'^git\t-C x push origin main\t' "$TEST_CTL/effects.log"
    [ "$(wc -l < "$TEST_CTL/effects.log" | tr -d ' ')" = "1" ]
  done
}

@test "rsync is stubbed only for remote targets" {
  local script="$BATS_TEST_TMPDIR/script.sh"
  mkscript "$script" "rsync -a src/ dst/" "rsync -a src/ host:/srv/"

  for bash_bin in $(get_bashes); do
    run_stubbed "$bash_bin" "$script" "rsync:remote"
    [ "$(cat "$BATS_TEST_TMPDIR/real-calls")" = "rsync -a src/ dst/" ]
    grep -q $'^rsync\t-a src/ host:/srv/\t' "$TEST_CTL/effects.log"
  done
}

@test "scripted stub output and status" {
  local script="$BATS_TEST_TMPDIR/script.sh"
  mkscript "$script" \
    "out=\$(curl https://h.example) || st=\$?" \
    "echo \"\$out \${st:-0}\" > result"
  printf '{"ok":true}' > "$STUBS/curl.stdout"
  printf '22\n' > "$STUBS/curl.status"

  for bash_bin in $(get_bashes); do
    run_stubbed "$bash_bin" "$script" "curl"
    [ "$(cat "$WORK/result")" = '{"ok":true} 22' ]
  done
}

@test "a bash stub keeps its state in the workspace and is journaled" {
  local script="$BATS_TEST_TMPDIR/script.sh"
  mkscript "$script" \
    "useradd app || echo \"first \$?\" >> log" \
    "useradd app || echo \"second \$?\" >> log"
  cat > "$STUBS/useradd.bash" <<'STUB'
useradd() {
  if grep -qx "$1" users 2>/dev/null; then
    return 9
  fi
  echo "$1" >> users
}
STUB

  for bash_bin in $(get_bashes); do
    rm -rf "${WORK:?}"/*
    run_stubbed "$bash_bin" "$script" "useradd"
    [ "$(cat "$WORK/users")" = "app" ]
    [ "$(cat "$WORK/log")" = "second 9" ]
    [ ! -e "$BATS_TEST_TMPDIR/real-calls" ]
    [ "$(grep -c '^useradd' "$TEST_CTL/effects.log")" = "2" ]
    # The stub's own lines are not boundaries of the script.
    if grep -q 'users' "$TEST_CTL/trace.log"; then
      return 1
    fi
  done
}

@test "a failure trial on a stubbed command fails the stub and records its arguments" {
  local script="$BATS_TEST_TMPDIR/script.sh"
  mkscript "$script" \
    "curl -s https://h.example/1 || echo \"failed \$?\" >> log" \
    "curl -s https://h.example/2 || echo \"failed \$?\" >> log"

  for bash_bin in $(get_bashes); do
    rm -rf "${WORK:?}"/*
    rm -f "$TEST_CTL/fail-count" "$TEST_CTL/effects.log" "$TEST_CTL/trace.log"
    (
      cd "$WORK" || exit 1
      PATH="$BIN:$PATH" SF_CTL="$TEST_CTL" SF_STUBS="curl" SF_STUBS_DIR="$STUBS" SF_FAULT="fail:curl:2:before:6:" \
        BASH_ENV="$REPO_ROOT/src/preload.bash" "$bash_bin" "$script" < /dev/null
    ) 2>/dev/null
    [ "$(cat "$WORK/log")" = "failed 6" ]
    [ "$(grep -c '^curl' "$TEST_CTL/effects.log")" = "1" ]
    grep -q $'^F\t2\tfail\tcurl\t2\tbefore\t6\t-s https://h.example/2$' "$TEST_CTL/trace.log"
  done
}
