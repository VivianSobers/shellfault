#!/usr/bin/env bats

setup() {
  load '../helpers.bash'
}

@test "no process outlives a session, double-forked daemons included" {
  # The daemon leaves the run's process group with setsid and is reparented away from the script, so
  # only the run's subreaper (Linux) or its run ID (macOS) finds it.
  command -v perl >/dev/null || skip "perl is needed to call setsid"
  mkscript "daemon.sh" $'( perl -MPOSIX -e \'POSIX::setsid(); exec @ARGV\' sleep 317 & ) &\necho started > started.txt\nwait'
  run sf run --mode crash --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/daemon.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"crash: "* ]]

  run pgrep -f 'sleep 317'
  [ "$status" -eq 1 ]

  if [ -d /proc/self ]; then
    local session
    session="$(basename "${BATS_TEST_TMPDIR}"/out/session-*)"
    local left=""
    local f
    for f in /proc/[0-9]*/environ; do
      if grep -qa "SF_RUN_ID=${session}" "$f" 2>/dev/null; then
        left="$left $f"
      fi
    done
    [ -z "$left" ]
  fi
}
