# shellfault

shellfault crash-tests Bash scripts. It runs a script once to record a reference end state, then runs it
again many times, each time breaking it at a different point, and runs it once more to see whether it
recovers. A script that is interrupted and run again should end in the same state as one clean run.
shellfault reports the points where it does not, and saves each one as a case you can replay.

It breaks a script in two ways:

- **Crash mode** stops the script just before a command, with `SIGKILL` by default (like an OOM kill or a
  lost SSH session) or with `TERM`, `INT` or `HUP` so its own traps run.
- **Failure mode** makes one call to an external command fail, either before it runs or after it has done
  its work, and checks whether the script notices.

shellfault never edits the script. It injects its instrumentation through `BASH_ENV`, runs every trial in
its own copy of the starting directory with `HOME` and `TMPDIR` pointing inside it, and kills each run's
whole process group, so no trial leaves processes behind.

## Install

shellfault is one static binary per platform: Linux (x86_64, aarch64, musl) and macOS (x86_64, arm64).
Release builds are attached to the GitHub releases of this repository, with a `SHA256SUMS` file. Bash must
be installed on the machine; nothing else is needed.

To build from source you need Nix with flakes enabled:

```sh
nix develop
zig build -Doptimize=ReleaseSafe
./zig-out/bin/shellfault --version
```

The dev shell pins Zig 0.17.1 and provides Bash 3.2 to 5.3, bats and ShellCheck.

## Quick start

This script adds a setting to a config file by appending two lines to it in place
(`tests/corpus/in-place-config/buggy.sh`):

```bash
#!/usr/bin/env bash
set -euo pipefail

# Adds the port setting by appending to the live file one line at a time.
if ! grep -q '^port=' app.conf; then
  echo "# added by setup" >> app.conf
  echo "port=8080" >> app.conf
fi
```

The directory it starts from holds an `app.conf` with one line, `name=demo`. Run it under shellfault with
that directory as the fixture:

```console
$ shellfault run --fixture fixture setup.sh
baseline ok: 4 crash points, 1 external commands
PASS     crash KILL     1      setup.sh:2  set -euo pipefail
PASS     crash KILL     2      setup.sh:5  grep -q '^port=' app.conf
PASS     crash KILL     3      setup.sh:6  echo "# added by setup" >> app.conf
DRIFT    crash KILL     4      setup.sh:7  echo "port=8080" >> app.conf
PASS     crash KILL     end
crash: 5 trials: 4 PASS, 1 DRIFT
skipped: 0 boundaries not first or last on their line, 0 ambiguous
PASS     fail  grep#1   2      setup.sh:5  grep -q '^port=' app.conf
fail (before): 1 trial: 1 PASS
skipped: 0 calls not first or last of their command on their line, 0 ambiguous
findings: 1 (cases in /tmp/qs/shellfault-out/session-20261219T153923Z/cases)
$ echo $?
1
```

Killing the script after the comment line but before the setting leaves a file without `port=`, so the
next run appends the comment a second time. The case directory shows the difference:

```console
$ cat shellfault-out/session-*/cases/0004-crash-KILL-4/state.diff
content app.conf
--- reference/app.conf
+++ recovered/app.conf
@@ -1,3 +1,4 @@
 name=demo
 # added by setup
+# added by setup
 port=8080
$ shellfault replay shellfault-out/session-*/cases/0004-crash-KILL-4
REPRODUCED: DRIFT
```

The fixed version (`tests/corpus/in-place-config/fixed.sh`) writes the new file next to the old one and
renames it into place, and passes every trial.

## How a session runs

1. **Reference.** The script runs twice from fresh copies of the fixture. If the two end states differ,
   shellfault stops, because a script that differs from itself cannot be crash-tested.
2. **Rerun check.** The script runs again on top of a finished state. If that run fails or changes the
   state, the session reports `RERUN`: the script is not safe to run twice even without a crash.
3. **Trials.** For each selected point, a fresh copy, a faulted run, then a recovery run with no fault on
   the same directory.
4. **Verdict.** The recovered state is compared with the reference, and every trial that does not pass
   gets a case directory.

The end state is a manifest of the workspace: each path's type, mode, size, content hash and symlink
target. Modification times are left out. The run's own workspace path is replaced by a fixed token in
file contents and symlink targets, so runs in different directories compare equal.

## Verdicts

| Verdict | Meaning | Finding |
|---|---|---|
| `PASS` | the recovered state matches the reference; in failure mode the failure was also reported or handled | no |
| `SILENT` | failure mode: the faulted run exited 0 although a command failed, and its state was wrong | yes |
| `STUCK` | the recovery run exited nonzero | yes |
| `DRIFT` | the recovery run exited 0, but its state differs from the reference | yes |
| `RERUN` | a second run over a finished state failed or changed it | yes |
| `DIVERGED` | the faulted run took a different path than the reference before the fault, or never reached it | no, inconclusive |
| `TIMEOUT` | a run went past its time limit | no, inconclusive |

A trial is only reported as a finding when the faulted run followed the reference run up to the fault, so
`replay` can reproduce it. Exit status: 0 with no findings, 1 with findings, 2 for usage or setup errors.

## Usage

```
shellfault run [options] SCRIPT [-- ARGS...]
    -m, --mode MODE          crash | fail | both (default both)
    -s, --signal SIG         KILL | TERM | INT | HUP (crash mode, default KILL)
        --fail-kind KIND     before | after (failure mode, default before)
        --fixture DIR        starting directory, copied for every run (default: empty)
        --exhaustive         try every point, not the first and last per source line
        --sample N --seed S  try a reproducible random subset of N points
        --timeout SECONDS    limit per run (default 60)
        --bash PATH          Bash used to run the script (default: from the shebang)
    -o, --out DIR            where sessions go (default ./shellfault-out)
        --keep               keep the recovered workspace in each case directory
shellfault points [options] SCRIPT [-- ARGS...]
                             list the crash points and external calls of a reference run
shellfault replay CASE [--shell[=crash|recovery]]
                             run a recorded case again and check that it reproduces
shellfault report DIR        print a finished session again (DIR is a session or an output directory)
```

### Choosing points

Loops repeat lines, so one source line can produce thousands of crash points. By default shellfault tries
the first and last occurrence of each source line, plus one point after the last command (`end`), and
says how many it skipped. `--exhaustive` tries all of them, and `--sample N --seed S` tries the same random
subset every time for the same seed. Failure mode picks calls the same way: the first and last call of each
command on each source line.

Crash points are named by lineage: `14` is the 14th command of the script, and `14/3` is the third command
inside a command substitution or subshell started by command 14. Commands that run concurrently, such as
compound commands in a pipeline or in the background, are counted as ambiguous and never become a finding.

### Signals

```sh
shellfault run -m crash -s TERM cleanup.sh
```

With `TERM`, `INT` or `HUP` the script's own traps run, which tests cleanup handlers. If the script is
still running two seconds after the signal, its whole process group is killed. Bash also runs `EXIT`
handlers when it is terminated by a signal, so a cleanup that only traps `INT` leaves its lock file behind
under `TERM` while one on `EXIT` does not (`tests/corpus/cleanup-int-only`).

### Failure mode

```sh
shellfault run -m fail --fail-kind after deploy.sh
```

For a failure trial on call k of `cp`, shellfault defines a function `cp` (and `/bin/cp` and any other
path the script used for it) that counts calls. Call k fails: with `before` it does not run and returns 1
with a message on stderr; with `after` it runs and then returns 1, like a command that did its work but
reported an error.

### Case directories

Every trial that does not pass writes `cases/NNNN-MODE-WHAT-POINT/`:

| File | Content |
|---|---|
| `case.json` | the trial: mode, signal or failed call, boundary, file, line, function stack, command, exit statuses, script and arguments, fixture, seed, time limits, shellfault version and commit, Bash path and version, OS and kernel, and the environment |
| `fixture.sha256` | hash of the starting directory, checked by `replay` |
| `trace.log` | the faulted run's command trace, up to the fault |
| `faulted.out`, `recovery.out` | stdout and stderr of both runs |
| `state.manifest` | the recovered end state |
| `state.diff` | what differs from the reference, with a unified diff for small text files |
| `reference.manifest`, `reference.trace`, `reference.stable` | the reference, so the case replays on its own |
| `workspace/` | the recovered workspace, with `--keep` |

Environment variables whose names contain `TOKEN`, `SECRET`, `PASSWORD` or `KEY` are written as
`[redacted]`, because cases are meant to be attached to bug reports.

`shellfault replay CASE` checks the fixture hash, runs the same trial in a fresh copy, and prints
`REPRODUCED` (exit 0) when the verdict and the changed paths match, or `FLAKY` (exit 1) when they do not.
`--shell` opens `$SHELL` in the workspace at the end of the recovery run, and `--shell=crash` opens it at
the crash point, before recovery.

## Limits

- Bash only. The preload works with Bash 3.2 (the macOS system Bash) to 5.3.
- shellfault stops scripts between commands, never in the middle of one, and killing a process keeps the
  page cache, so it cannot find missing `fsync` bugs.
- Pipeline elements and background jobs are not crash points of their own; they are killed with their
  process group. Bash scripts started by the script count as one external command.
- Failure wrappers only catch calls the traced Bash makes by name or path. Calls through `command`,
  `exec`, `env`, `xargs` or `find -exec`, and calls made by programs that are not the traced Bash, are not
  intercepted. `shellfault points` and failure mode list the ones they saw as `not wrappable`. Calls whose
  command name is computed at run time (`$cmd args`) are not failed either.
- A script that replaces the `DEBUG` trap stops being traced from there on; `shellfault points` says where.
- Lua scenarios (stubs for network and system commands, ignore rules, normalizers, probes), containment
  backends, parallel trials and machine-readable reports are planned in
  `docs/plans/2026-11-30-shellfault-m4-m7.md`. Until then, scripts that reach outside their working
  directory, `HOME` or `TMPDIR` really do so during trials, so run shellfault only on scripts that are safe
  to run on the machine.

## Development

```sh
nix develop -c scripts/check.sh
```

runs everything CI runs: the Zig unit tests (`zig build test`), the end-to-end tests against the built
binary (`zig build e2e`, bats), the preload tests under every Bash in `SF_TEST_BASHES`
(`bats tests/preload`), ShellCheck on every shell file, and cross builds for Linux and macOS.

`tests/corpus` holds small scripts with known bugs, each paired with a fixed version; the end-to-end tests
check that each buggy one gets its verdict and each fixed one passes. The design is in
`docs/specs/2026-11-11-shellfault-design.md` and the plans in `docs/plans/`.

Releases are built by `.github/workflows/release.yml` when a `v*` tag is pushed.
