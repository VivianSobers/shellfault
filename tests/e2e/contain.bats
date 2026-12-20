#!/usr/bin/env bats

# Containment backends: none and unshare (Linux).

setup() {
  load '../helpers.bash'
}

@test "running as root without containment is refused unless --unsafe is given" {
  mkscript "t.sh" "echo hi > out"
  SF_TEST_AS_ROOT=1 run sf run --contain none --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/t.sh"
  [ "$status" -eq 2 ]
  [[ "$output" == *"refusing to run as root without containment"* ]]
  SF_TEST_AS_ROOT=1 run sf run --contain none --unsafe --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/t.sh"
  [ "$status" -eq 0 ]
}

@test "a backend this platform lacks falls back to none with a warning" {
  mkscript "t.sh" "echo hi > out"
  [ "$(uname -s)" = Darwin ] || skip "every backend is available on Linux"
  local other=unshare
  run sf run --contain "$other" --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/t.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"warning: containment $other is not available"*"running without containment"* ]]
  [[ "$output" == *"findings: 0"* ]]
}

@test "under unshare the script has no network and its writes outside the workspace stay off the machine" {
  [ "$(uname -s)" = Linux ] || skip "unshare is Linux only"
  local target="$HOME/sf-escape-$$"
  rm -f "$target"
  mkscript "t.sh" "if (exec 3<>/dev/tcp/1.1.1.1/53) 2>/dev/null; then echo up > net; else echo down > net; fi
echo escaped > \"$target\""
  run sf run --mode crash --contain unshare --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/t.sh"
  if [[ "$output" == *"not available"* ]]; then
    skip "unprivileged user namespaces are not available here"
  fi
  [ "$status" -eq 1 ]
  [[ "$output" == *"contain: unshare"* ]]
  [[ "$output" == *"ESCAPED: the reference run wrote outside the workspace"* ]]
  [[ "$output" == *"wrote $target"* ]]
  [ ! -e "$target" ]
  local net=("${BATS_TEST_TMPDIR}"/out/session-*/runs/ref1/ws/net)
  [ "$(cat "${net[0]}")" = down ]
}
