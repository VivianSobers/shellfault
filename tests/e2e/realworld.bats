#!/usr/bin/env bats

# The real-world scenarios in tests/realworld: each loads, its reference run is the same twice, and a few
# seeded trials run. Linux only: the fixtures answer for Linux release names, and the sessions recorded in
# docs/findings ran there.

setup() {
  load '../helpers.bash'
  if [ "$(uname -s)" != "Linux" ]; then
    skip "real-world scenarios are recorded on Linux"
  fi
  RW="$(cd "${BATS_TEST_DIRNAME}/../realworld" && pwd)"
}

run_target() {
  local name="$1"
  shift
  cd "$RW/$name" || return 1
  # A plain PATH, so tools installed on the host do not change the installers' choices.
  PATH="/usr/local/bin:/usr/bin:/bin" run sf run -m crash --sample 3 --seed 7 "$@" --out "${BATS_TEST_TMPDIR}/out"
  [[ "$output" == *"baseline ok"* ]]
  [ "$status" -eq 0 ] || [ "$status" -eq 1 ]
}

@test "real world: Bash installers" {
  for name in nvm pyenv rbenv volta; do
    run_target "$name"
  done
}

@test "real world: POSIX sh installers under bash" {
  for name in rustup ohmyzsh deno chezmoi juliaup; do
    run_target "$name" --bash bash
  done
}

@test "real world: pnpm, when its script has been fetched" {
  if [ ! -f "$RW/pnpm/install.sh" ]; then
    skip "run tests/realworld/pnpm/fetch.bash first"
  fi
  PNPM_VERSION=10.20.0 run_target pnpm --bash bash
}
