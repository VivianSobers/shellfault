# Changelog

## v0.2.0 (not yet released)

Scenarios, containment and machine-readable reports.

- Lua scenario files (`-f FILE`, or `./shellfault.lua`): script and arguments, a fixture directory or
  function, ignore rules, normalizers, probes, stubs, `once` and `optional` effects, and the `select` and
  `check` hooks. The Lua state is sandboxed.
- Commands that act outside the workspace (`curl`, `ssh`, `systemctl`, `useradd`, `git push` and others)
  are stubbed by default and recorded in an effects journal; `--allow CMD` lets one through. Scenario
  stubs can script output and status or be Bash functions that keep state in the workspace. `command curl`
  reaches the stub as well, and a default stub applies only to a command that is installed.
- New verdicts: `DOUBLE` for an effect marked `once` that happened twice, and `ESCAPED` for writes outside
  the workspace.
- Containment backends (`--contain`): `unshare` (Linux, default) with user, mount and network namespaces
  and overlays, `sandbox` (macOS, default) with `sandbox-exec`, and `container` with Docker or Podman
  (`--image`). A backend that fails its startup check falls back to `none` with a warning; running as root
  without containment needs `--unsafe`.
- Parallel trials with `-j N`, with the same output and case numbering as `-j 1`.
- `--format tap|junit|json` for `run` and `report`; the JSON report is described by
  `docs/report.schema.json`.
- A flake package, so `nix run` and `nix profile install` work.
- A GitHub Action (`action.yml`) that installs a release, runs shellfault and keeps the session as an
  artifact when there are findings.
- Case directories hold the effects journal and the paths a trial wrote outside its workspace, and
  `replay` reloads the scenario and the containment backend the case was recorded with.
- An assignment from a command substitution, like `path=$(command -v curl)`, no longer records its first
  option as an external call.
- Real-world evaluation: scenarios for ten install scripts in `tests/realworld/`, recorded sessions and
  draft reports for the four that do not recover in `docs/findings/`.

## v0.1.0 (not released)

Crash mode, failure mode and reproducible cases.

- Crash mode: stops a script just before a command with `KILL`, `TERM`, `INT` or `HUP`, runs it again on
  the same directory, and compares the end state with a reference run. Points are the first and last per
  source line by default, or all of them (`--exhaustive`), or a seeded sample (`--sample N --seed S`).
- Failure mode: makes one call to an external command fail before or after it runs
  (`--fail-kind before|after`) and reports `SILENT` when the script exits 0 with a wrong state.
- Verdicts `PASS`, `SILENT`, `STUCK`, `DRIFT`, `RERUN`, and the inconclusive `DIVERGED` and `TIMEOUT`.
  `--mode both` (the default) runs both modes.
- A rerun check reports scripts that fail or change their state when run twice.
- Case directories for every trial that does not pass, with the trace, outputs, state diff and a record of
  the environment; `shellfault replay CASE` reruns one and `--shell` opens a shell at the crash point or
  after recovery.
- `shellfault points` lists crash points and external calls; `shellfault report` prints a finished session
  again.
- No process outlives a session: runs get their own process groups, a subreaper on Linux, and a cleanup of
  everything that carries the run's ID.
- Static release binaries for Linux and macOS on x86_64 and aarch64, built when a `v*` tag is pushed.
