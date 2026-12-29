#!/usr/bin/env bats
# shellcheck disable=SC2016 # target scripts are written in single quotes on purpose

# Scenario files: shellfault.lua, or the file given with -f.

setup() {
  load '../helpers.bash'
  CORPUS_DIR="${BATS_TEST_DIRNAME}/../corpus"
  SC="${BATS_TEST_TMPDIR}/sc"
  mkdir -p "$SC"
}

scenario() {
  cat > "$SC/shellfault.lua"
}

@test "a scenario with an unknown key is a usage error" {
  mkscript "t.sh" "echo hi > out"
  printf 'return { scirpt = "t.sh" }\n' | scenario
  run sf run -f "$SC/shellfault.lua" --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/t.sh"
  [ "$status" -eq 2 ]
  [[ "$output" == *"unknown scenario key"*"scirpt"* ]]
}

@test "a scenario cannot run commands" {
  mkscript "t.sh" "echo hi > out"
  printf 'os.execute("touch %s/escaped")\nreturn {}\n' "$BATS_TEST_TMPDIR" | scenario
  run sf run -f "$SC/shellfault.lua" --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/t.sh"
  [ "$status" -eq 2 ]
  [ ! -e "$BATS_TEST_TMPDIR/escaped" ]
}

@test "script and args come from the scenario, with HOME expanded, and the command line wins" {
  printf '#!/usr/bin/env bash\necho "$1" > got\n' > "$SC/run.sh"
  chmod +x "$SC/run.sh"
  printf 'return { script = "run.sh", args = { "$HOME/conf" } }\n' | scenario
  cd "$SC"
  run sf points --out "${BATS_TEST_TMPDIR}/out"
  [ "$status" -eq 0 ]
  [[ "$output" == *"run.sh:2"* ]]
  run sf run --mode crash --keep --out "${BATS_TEST_TMPDIR}/out2"
  [ "$status" -eq 0 ]
  local got=("${BATS_TEST_TMPDIR}"/out2/session-*/runs/ref1/ws/got)
  [[ "$(cat "${got[0]}")" == */.sf-home/conf ]]

  mkscript "other.sh" "echo other > other"
  run sf points --out "${BATS_TEST_TMPDIR}/out3" "${BATS_TEST_TMPDIR}/other.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"other.sh:2"* ]]
}

@test "a fixture function builds the workspace and cannot write outside it" {
  mkscript "t.sh" 'cat conf/app.conf > copy; [ -x bin/tool ]'
  printf 'port=1\n' > "$SC/app.conf"
  printf '#!/bin/sh\n' > "$SC/tool"
  scenario <<'LUA'
return {
  fixture = function(sf)
    sf.mkdir("conf")
    sf.copy("app.conf", "conf/app.conf")
    sf.write("bin/tool", "#!/bin/sh\n")
    sf.chmod("bin/tool", "755")
  end,
}
LUA
  run sf run -f "$SC/shellfault.lua" --mode crash --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/t.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"findings: 0"* ]]

  printf 'return { fixture = function(sf) sf.write("../x", "y") end }\n' | scenario
  run sf run -f "$SC/shellfault.lua" --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/t.sh"
  [ "$status" -eq 2 ]
  [[ "$output" == *"outside the fixture"* ]]
}

@test "ignored paths do not count as changes" {
  mkscript "t.sh" 'echo "$$ $RANDOM" > run.pid; echo ok > state'
  run sf run --mode crash --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/t.sh"
  [ "$status" -eq 2 ]
  [[ "$output" == *"run.pid"* ]]
  printf 'return { ignore = { "*.pid" } }\n' | scenario
  run sf run -f "$SC/shellfault.lua" --mode crash --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/t.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"findings: 0"* ]]
}

@test "normalizers clean file contents before comparing, and their errors are setup errors" {
  mkscript "t.sh" 'echo "built at $(date +%s%N)" > stamp'
  run sf run --mode crash --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/t.sh"
  [ "$status" -eq 2 ]
  printf 'return { normalize = { stamp = function(t) return (t:gsub("%%d+", "N")) end } }\n' | scenario
  run sf run -f "$SC/shellfault.lua" --mode crash --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/t.sh"
  [ "$status" -eq 0 ]
  printf 'return { normalize = { stamp = function(t) error("bad stamp") end } }\n' | scenario
  run sf run -f "$SC/shellfault.lua" --mode crash --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/t.sh"
  [ "$status" -eq 2 ]
  [[ "$output" == *"bad stamp"* ]]
}

@test "probe output is part of the state" {
  # The counter lives outside the workspace's files that are compared; only the probe sees it.
  mkscript "t.sh" 'n=$(cat .count 2>/dev/null || echo 0); echo $((n + 1)) > .count; echo ok > state'
  printf 'return { ignore = { ".count" }, probes = { count = "cat .count" } }\n' | scenario
  run sf run -f "$SC/shellfault.lua" --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/t.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"RERUN: second run changed the workspace"* ]]
  [[ "$output" == *"probe:count"* ]]
}

@test "curl is journaled, not run, unless allowed" {
  local bin="${BATS_TEST_TMPDIR}/bin"
  mkdir -p "$bin"
  printf '#!/bin/sh\necho real >> "%s/real"\n' "$BATS_TEST_TMPDIR" > "$bin/curl"
  chmod +x "$bin/curl"
  mkscript "t.sh" 'curl -fsS https://example.com/x -o x; echo ok > state'
  PATH="$bin:$PATH" run sf run --mode crash --keep --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/t.sh"
  [ "$status" -eq 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/real" ]
  local logs=("${BATS_TEST_TMPDIR}"/out/session-*/runs/ref1/ctl/effects.log)
  grep -q $'^curl\t-fsS https://example.com/x -o x\t' "${logs[0]}"

  # The stand-in records its call outside the run, which a containment backend would stop.
  PATH="$bin:$PATH" run sf run --mode crash --allow curl --contain none --out "${BATS_TEST_TMPDIR}/out2" "${BATS_TEST_TMPDIR}/t.sh"
  [ -e "$BATS_TEST_TMPDIR/real" ]
}

@test "a scenario stub for a command that is not installed is still found and journaled" {
  mkscript "t.sh" 'if type -p sfnothere > /dev/null; then sfnothere --go; fi; echo ok > state'
  printf 'return { stubs = { sfnothere = {} } }\n' | scenario
  run sf run -f "$SC/shellfault.lua" --mode crash --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/t.sh"
  [ "$status" -eq 0 ]
  local logs=("${BATS_TEST_TMPDIR}"/out/session-*/runs/ref1/ctl/effects.log)
  grep -q $'^sfnothere\t--go\t' "${logs[0]}"
}

@test "useradd twice: a killed run cannot be finished, and checking for the account first passes" {
  run sf run -f "${CORPUS_DIR}/useradd-twice/shellfault.lua" --mode crash --out "${BATS_TEST_TMPDIR}/out" "${CORPUS_DIR}/useradd-twice/buggy.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"STUCK    crash KILL"*"mkdir -p data"* ]]
  run sf run -f "${CORPUS_DIR}/useradd-twice/shellfault.lua" --out "${BATS_TEST_TMPDIR}/out" "${CORPUS_DIR}/useradd-twice/fixed.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"findings: 0"* ]]
}

@test "an optional call's failure is not judged, but recovery still has to reach the reference" {
  mkscript "t.sh" 'mkdir -p out; cp extra.conf out/ 2>/dev/null || true; echo ok > out/state'
  mkdir -p "$SC/fix"
  printf 'x\n' > "$SC/fix/extra.conf"
  run sf run --mode fail --fixture "$SC/fix" --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/t.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"SILENT   fail  cp#1"* ]]
  printf 'return { fixture = "fix", optional = { { cmd = "cp", match = "extra%%.conf" } } }\n' | scenario
  run sf run -f "$SC/shellfault.lua" --mode fail --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/t.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"PASS     fail  cp#1"* ]]
}

@test "select runs exactly the trials it returns" {
  mkscript "t.sh" $'echo 1 >> log\necho 2 >> log; echo 3 >> log; echo 4 >> log\ntouch a\ntouch b'
  scenario <<'LUA'
return {
  select = function(points, calls)
    local chosen = {}
    for _, p in ipairs(points:all()) do
      if p.line == 3 then chosen[#chosen + 1] = p end
    end
    return chosen, calls:named("touch")
  end,
}
LUA
  run sf run -f "$SC/shellfault.lua" --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/t.sh"
  [ "$(grep -c ' crash KILL ' <<< "$output")" = "3" ]
  [[ "$output" != *"crash KILL     end"* ]]
  [[ "$output" == *"boundaries not chosen by the scenario"* ]]
  [ "$(grep -c ' fail  ' <<< "$output")" = "2" ]
  [[ "$output" == *"fail  touch#1"* ]]
  [[ "$output" == *"fail  touch#2"* ]]
}

@test "check replaces verdicts, and an unknown verdict is an error" {
  # A crash between the append and the marker appends twice.
  mkscript "t.sh" $'if [ ! -e done ]; then\n  echo a >> log\n  touch done\nfi'
  run sf run --mode crash --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/t.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"DRIFT"* ]]
  scenario <<'LUA'
return {
  check = function(t)
    if t.verdict == "DRIFT" and t.diff:only("log") then return "PASS" end
  end,
}
LUA
  run sf run -f "$SC/shellfault.lua" --mode crash --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/t.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"findings: 0"* ]]
  printf 'return { check = function(t) return "FINE" end }\n' | scenario
  run sf run -f "$SC/shellfault.lua" --mode crash --out "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/t.sh"
  [ "$status" -eq 2 ]
  [[ "$output" == *"FINE"* ]]
}

@test "a case recorded with a scenario replays with it" {
  run sf run -f "${CORPUS_DIR}/webhook-once/shellfault.lua" --mode crash --out "${BATS_TEST_TMPDIR}/out" "${CORPUS_DIR}/webhook-once/buggy.sh"
  [ "$status" -eq 1 ]
  local cases=("${BATS_TEST_TMPDIR}"/out/session-*/cases/*)
  [ "$(grep -c '^curl' "${cases[0]}/effects.log")" = "2" ]
  run sf replay "${cases[0]}"
  [ "$status" -eq 0 ]
  [[ "$output" == "REPRODUCED: DOUBLE"* ]]
}
