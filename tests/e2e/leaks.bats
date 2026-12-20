#!/usr/bin/env bats

setup() {
  load '../helpers.bash'
}

# The backends this machine can run: none, plus the platform default when its startup check passes.
available_backends() {
  echo none
  local default=unshare
  [ "$(uname -s)" = Darwin ] && default=sandbox
  mkscript "probe.sh" "true"
  if sf points --contain "$default" --out "${BATS_TEST_TMPDIR}/probe-out" "${BATS_TEST_TMPDIR}/probe.sh" 2>&1 | grep -q "not available"; then
    return 0
  fi
  echo "$default"
}

@test "no process outlives a session, double-forked daemons included, under every backend" {
  # The daemon leaves the run's process group with setsid and is reparented away from the script, so
  # only the run's subreaper (Linux) or its run ID (macOS) finds it.
  command -v perl >/dev/null || skip "perl is needed to call setsid"
  mkscript "daemon.sh" $'( perl -MPOSIX -e \'POSIX::setsid(); exec @ARGV\' sleep 317 & ) &\necho started > started.txt\nwait'
  local backend
  for backend in $(available_backends); do
  run sf run --mode crash --contain "$backend" --out "${BATS_TEST_TMPDIR}/out-$backend" "${BATS_TEST_TMPDIR}/daemon.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"crash: "* ]]

  run pgrep -f 'sleep 317'
  [ "$status" -eq 1 ]

  if [ -d /proc/self ]; then
    local session
    session="$(basename "${BATS_TEST_TMPDIR}"/out-"$backend"/session-*)"
    local left=""
    local f
    for f in /proc/[0-9]*/environ; do
      if grep -qa "SF_RUN_ID=${session}" "$f" 2>/dev/null; then
        left="$left $f"
      fi
    done
    [ -z "$left" ]
  fi
  done
}
