#!/usr/bin/env bats

# Containment backends: none, unshare (Linux), container (Docker or Podman) and sandbox (macOS).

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
  local other=sandbox
  [ "$(uname -s)" = Darwin ] && other=unshare
  run sf run --contain "$other" --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/t.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"warning: containment $other is not available"*"running without containment"* ]]
  [[ "$output" == *"findings: 0"* ]]
}

@test "the container backend needs an image" {
  mkscript "t.sh" "echo hi > out"
  run sf run --contain container --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/t.sh"
  [ "$status" -eq 2 ]
  [[ "$output" == *"needs --image"* ]]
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

@test "under sandbox writes outside the run fail and the network is closed" {
  [ "$(uname -s)" = Darwin ] || skip "sandbox is macOS only"
  local target="${BATS_TEST_TMPDIR}/outside"
  mkscript "t.sh" "if echo x > \"$target\" 2>/dev/null; then echo wrote > res; else echo denied > res; fi
if curl -sS -m 5 https://example.com >/dev/null 2>&1; then echo up > net; else echo down > net; fi"
  run sf run --mode crash --contain sandbox --allow curl --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/t.sh"
  [[ "$output" == *"contain: sandbox"* ]]
  [ ! -e "$target" ]
  local res=("${BATS_TEST_TMPDIR}"/out/session-*/runs/ref1/ws/res)
  [ "$(cat "${res[0]}")" = denied ]
  local net=("${BATS_TEST_TMPDIR}"/out/session-*/runs/ref1/ws/net)
  [ "$(cat "${net[0]}")" = down ]
}

@test "the container backend runs trials in a container and lists its writes outside the workspace" {
  local engine=""
  if command -v docker >/dev/null && docker info >/dev/null 2>&1; then
    engine=docker
  elif command -v podman >/dev/null && podman info >/dev/null 2>&1; then
    engine=podman
  fi
  [ -n "$engine" ] || skip "no working docker or podman"
  "$engine" pull -q debian:stable-slim >/dev/null 2>&1 || skip "cannot pull debian:stable-slim"
  mkscript "t.sh" $'echo one >> log\necho two >> log\necho scratch > /tmp/sf-container-scratch'
  run sf run --mode crash --contain container --image debian:stable-slim --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/t.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"contain: container"* ]]
  [[ "$output" == *"wrote /tmp/sf-container-scratch"* ]]
  [[ "$output" == *"DRIFT    crash KILL"*"echo two >> log"* ]]
  # Every container was removed.
  [ -z "$("$engine" ps -aq --filter name=sf-session)" ]
}
