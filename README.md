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
whole process group, so no trial leaves processes behind. Commands that act outside that directory, like
`curl`, `ssh` or `useradd`, are replaced by stubs that record each call instead of making it.

## What it found

Run on ten install scripts from the projects' own repositories (pinned in `tests/realworld/`, recorded in
`docs/findings/`, with the network off and every download answered by a fixture), shellfault found four
that do not recover. Each was replayed and reproduced by hand without shellfault. None has been reported
upstream yet; the drafts are in each project's `report.md`.

| Project | Script | Verdict | Effect | Upstream |
| --- | --- | --- | --- | --- |
| rbenv | `bin/rbenv-installer` | STUCK | after one network error during the first install, every re-run fails with `remote origin already exists` | not yet reported |
| Oh My Zsh | `tools/install.sh` | STUCK | an interrupted install refuses to run again; stopped after `~/.zshrc` is moved aside, it leaves no `~/.zshrc` | not yet reported |
| Volta | `dev/unix/volta-install.sh` | SILENT, DRIFT | exits 0 when the download or extraction fails; a re-run after a stop before `volta setup` never configures the profile | not yet reported |
| pyenv | `bin/pyenv-installer` | STUCK | a stop or failed clone after `~/.pyenv` exists leaves it without plugins, and re-runs refuse until it is deleted | not yet reported |

nvm, rustup, deno, chezmoi, juliaup and pnpm had no findings (each `session.md` notes the trials a
scenario accepts or that could not be compared). The targets and how they were chosen are in
`docs/findings/targets.md`.

## Install

shellfault is one static binary per platform: Linux (x86_64, aarch64, musl) and macOS (x86_64, arm64).
Release builds are attached to the GitHub releases of this repository, with a `SHA256SUMS` file. Bash must
be installed on the machine; nothing else is needed.

With Nix (flakes enabled), `nix run github:VivianSobers/shellfault -- --version` builds and runs it, and
`nix profile install github:VivianSobers/shellfault` installs it.

To build from source you need Nix with flakes enabled:

```sh
nix develop
zig build -Doptimize=ReleaseSafe
./zig-out/bin/shellfault --version
```

The dev shell pins Zig 0.17.1 and provides Bash 3.2 to 5.3, bats, ShellCheck, jq, xmllint and actionlint.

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
| `DOUBLE` | an effect the scenario marks `once` happened twice across the faulted and recovery runs | yes |
| `ESCAPED` | the trial wrote or removed something outside its workspace that the reference run did not | yes |
| `RERUN` | a second run over a finished state failed or changed it | yes |
| `DIVERGED` | the faulted run took a different path than the reference before the fault, or never reached it | no, inconclusive |
| `TIMEOUT` | a run went past its time limit | no, inconclusive |

A trial is only reported as a finding when the faulted run followed the reference run up to the fault, so
`replay` can reproduce it. Exit status: 0 with no findings, 1 with findings, 2 for usage or setup errors.

## Usage

```
shellfault run [options] [SCRIPT] [-- ARGS...]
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
    -f, --scenario FILE      Lua scenario (default ./shellfault.lua when it exists)
        --allow CMD          run CMD for real instead of its stub (repeatable; git or git:push)
        --contain BACKEND    none | unshare | container | sandbox (default unshare on Linux,
                             sandbox on macOS)
        --image IMAGE        container image for --contain container
        --unsafe             allow running as root without containment
    -j, --jobs N             run N trials at a time (default 1)
        --format FORMAT      text | tap | junit | json (default text)
shellfault points [options] SCRIPT [-- ARGS...]
                             list the crash points and external calls of a reference run
shellfault replay CASE [--shell[=crash|recovery]]
                             run a recorded case again and check that it reproduces
shellfault report [--format FORMAT] DIR
                             print a finished session again (DIR is a session or an output directory)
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
| `effects.log` | calls to stubbed commands in both runs, when there were any |
| `escaped.txt` | paths the trial wrote or removed outside its workspace, for `ESCAPED` |
| `state.manifest` | the recovered end state |
| `state.diff` | what differs from the reference, with a unified diff for small text files |
| `reference.manifest`, `reference.trace`, `reference.stable` | the reference, so the case replays on its own |
| `workspace/` | the recovered workspace, with `--keep` |

Environment variables whose names contain `TOKEN`, `SECRET`, `PASSWORD` or `KEY` are written as
`[redacted]`, because cases are meant to be attached to bug reports.

`shellfault replay CASE` checks the fixture hash and the scenario's hash, runs the same trial in a fresh copy, and prints
`REPRODUCED` (exit 0) when the verdict and the changed paths match, or `FLAKY` (exit 1) when they do not.
`--shell` opens `$SHELL` in the workspace at the end of the recovery run, and `--shell=crash` opens it at
the crash point, before recovery.

## Scenarios

A scenario is a Lua file that tells shellfault how to set up, run and judge a script. shellfault loads the
file given with `-f`, or `./shellfault.lua` when there is one. Every key is optional, and an unknown key is
a usage error.

```lua
return {
  script  = "install.sh",
  args    = { "--prefix", "$HOME/.local" },

  fixture = function(sf)
    sf.mkdir("etc")
    sf.copy("fixtures/app.conf", "etc/app.conf")
    sf.write("bin/tool", "#!/bin/sh\n")
    sf.chmod("bin/tool", "755")
  end,

  ignore    = { "var/log/*", "*.pid" },
  normalize = {
    ["etc/app.conf"] = function(text) return (text:gsub("generated=[^\n]*", "generated=X")) end,
  },
  probes    = { db = "sqlite3 var/lib/app/db.sqlite .dump" },

  stubs     = {
    useradd = { bash = "stubs/useradd.bash" },
    curl    = { stdout = "ok\n", status = 0 },
  },
  once      = { { cmd = "curl", match = "hooks%.example%.com/deploy" } },
  optional  = { { cmd = "curl", match = "stats%.example%.com" } },

  select = function(points, calls)
    return points:first_and_last_per_line(), calls:named("cp")
  end,

  check = function(trial)
    if trial.verdict == "DRIFT" and trial.diff:only("cache/*") then return "PASS" end
  end,
}
```

| Key | Meaning |
|---|---|
| `script`, `args` | the script, relative to the scenario file, and its arguments, used when the command line gives none. `$HOME` in an argument becomes the run's home directory. |
| `fixture` | the starting directory: a path relative to the scenario file, or a function that builds it with `sf.mkdir`, `sf.copy` (source inside the scenario's directory), `sf.write(path, text)` and `sf.chmod(path, "755")`. Paths with `..` or a leading `/` are refused. `--fixture` on the command line wins. |
| `ignore` | glob patterns of paths left out of every comparison, besides the built-in ones. |
| `normalize` | `path = function(text)`: the file's content goes through the function before it is compared, for timestamps and generated IDs. An error in the function is a setup error. |
| `probes` | `name = "command"`: the command runs in the workspace after each run, and its output (and exit status, when nonzero) is compared like a file called `probe:name`. Use it for state that is not a file, like a database dump. |
| `stubs` | replace a command: `stdout` and `status` script what it prints and returns, or `bash = "file"` sources a file that defines a function with the command's name. A Bash stub can keep its state in the workspace, so it behaves like the real command across runs. |
| `once` | effects that must not happen twice: a stubbed command and a Lua pattern matched against its arguments. If the faulted and recovery runs of a trial make such a call more than once in total, the verdict is `DOUBLE`. |
| `optional` | calls whose failure the script may tolerate: in failure trials on a matching call the faulted run is not judged, so `SILENT` is not reported, but the recovery run still has to reach the reference. |
| `select` | `select(points, calls)` returns the crash points and the calls to fail. Both lists have the methods `all()`; points also have `first_and_last_per_line()` and `in_file(name)`, and calls have `named(cmd)`. Each point has `id`, `file`, `line`, `funcs` and `command`; the end of the script is the point with id `end`. Each call has `command`, `call` (its number), `id`, `file` and `line`. Return `nil` for a list to keep the command line's choice. |
| `check` | `check(trial)` sees `verdict`, `mode`, `boundary` (a point), `command` (in failure trials) and `diff`, which has `paths()` and `only(glob)`. A returned verdict name replaces the verdict; returning nothing keeps it. |

Patterns in `once` and `optional` are Lua patterns, so `.` in a host name is written `%.`.

### Stubs

Commands that act outside the workspace never run during a session. Each run replaces them with a
function that appends the call to an effects journal (command, arguments, working directory, and a checksum
of piped input) and returns 0. The default list:

`curl wget ssh scp sftp systemctl service launchctl apt-get apt dpkg dnf yum rpm zypper pacman apk brew
port snap flatpak docker podman kubectl helm useradd userdel usermod groupadd groupdel passwd chpasswd
crontab sudo su doas mount umount reboot shutdown halt poweroff`, plus `rsync` to a remote target
(`host:path`), `git push`, `npm publish`, `twine upload`, `gem push` and `cargo publish`.

A call through `command curl` reaches the stub too, and `command -v curl` prints the path curl has without
its stub. Calls through `env`, `exec` or `xargs` reach the real command; containment keeps those off the
network and out of the machine.

A default stub applies only to a command that is installed, so a script that checks for one (`type -p
brew`) takes the same branch as without shellfault; a scenario's stub applies whether or not the command is
installed.

`--allow curl` lets curl run for real; `--allow git` does the same for `git push`. A scenario's `stubs`
entry replaces the default stub for that command. Case directories hold the journal of both runs in
`effects.log`.

The Lua state is sandboxed: there is no `io`, `require`, `package` or `debug`, `os` keeps only `time`,
`clock`, `date`, `difftime` and `getenv`, `load` takes text chunks only, and `dofile` reads files inside the
scenario's directory only.

## Containment

The workspace and the stubs cover scripts that stay in their working directory, `HOME` and `TMPDIR`. A
containment backend covers the rest of the machine.

| Backend | Platform | What it does |
|---|---|---|
| `unshare` | Linux, default | each run gets new user, mount and network namespaces. Every top-level directory except the one holding the output directory is mounted as an overlay, so writes outside the workspace land in an upper layer inside the session. They never reach the machine, and a trial that makes them is `ESCAPED`, with the exact paths. Only the loopback network exists. |
| `sandbox` | macOS, default | each run goes through `sandbox-exec` with a profile that denies writes outside the run's directory and all network access. Such writes fail with `Operation not permitted`, so the script sees an error rather than shellfault reporting `ESCAPED`. |
| `container` | Linux, macOS | each run is a Docker or Podman container from `--image`, with the session mounted at the same path, no network, and the image's own Bash. Paths `docker diff` shows as added or removed outside the session are reported as `ESCAPED`. Use it for scripts that need a real package manager. |
| `none` | any | the workspace and the stubs only. |

Every backend also reports a write next to the workspace, such as one through `"$HOME/../.."`, as
`ESCAPED`; those paths start with `<run>/`. When the reference run itself writes outside the workspace,
shellfault reports that once at the start and trials only report other paths.

At startup shellfault checks the backend. If the check fails it warns and runs with `none`:

```
shellfault: warning: containment unshare is not available (cannot create user and mount namespaces (on Ubuntu, AppArmor may restrict unprivileged user namespaces)); running without containment
```

On Ubuntu 23.10 and later this usually means AppArmor restricts unprivileged user namespaces. Either allow
them for shellfault with a profile in `/etc/apparmor.d/shellfault`, then run
`sudo apparmor_parser -r /etc/apparmor.d/shellfault`:

```
abi <abi/4.0>,
include <tunables/global>

profile shellfault /usr/local/bin/shellfault flags=(unconfined) {
  userns,
}
```

or allow them for every program with `sudo sysctl kernel.apparmor_restrict_unprivileged_userns=0`.

shellfault refuses to run as root without containment, because a script run as root can change the whole
machine. `--unsafe` overrides that.

Known gaps of `unshare`: directories that are themselves special mounts (such as `/opt` or `/mnt` on some
systems) cannot be overlaid and are listed as not covered on the `contain:` line. When shellfault does not
run as root, writes into world-writable directories owned by root, like `/var/tmp`, fail with a permission
error, and writes into the top level of an overlaid directory, like `/etc`, succeed inside the trial
although they would fail on the machine; both are reported.

## Reports and CI

`--format tap`, `--format junit` and `--format json` print a machine-readable report at the end of the
run instead of the text lines, and `shellfault report --format ...` prints one for any recorded session.
Each report has two checks for the session (the rerun check and writes outside the workspace by the
reference run) and one test per trial. Findings fail; `DIVERGED` and `TIMEOUT` are skipped. The JSON
report is described by `docs/report.schema.json`.

`-j N` runs N trials at a time, each in its own workspace and worker process. The output, the trial
numbers and the case directory names are the same as with `-j 1`.

In GitHub Actions:

```yaml
- uses: VivianSobers/shellfault@v0.2.0
  with:
    version: v0.2.0
    script: install.sh
    args: --mode crash -j 4
```

The action installs the release binary for the runner, runs `shellfault run`, and, when there are
findings, uploads the session directory as an artifact and fails the step (`fail-on-findings: "false"`
keeps the job going). Its outputs are `exit-code` and `session`.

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
- Stubs only replace commands the traced Bash runs by name or path, like failure wrappers. A program that
  is not the traced Bash (a Python script, `make`) can still reach the network or the system unless a
  containment backend stops it. With `--contain none`, run shellfault only on scripts that are safe to run
  on the machine apart from the stubbed commands.

## Development

```sh
nix develop -c scripts/check.sh
```

runs everything CI runs: the Zig unit tests (`zig build test`), the end-to-end tests against the built
binary (`zig build e2e`, bats), the preload tests under every Bash in `SF_TEST_BASHES`
(`bats tests/preload`), ShellCheck on every shell file, actionlint on the workflows, and cross builds for
Linux and macOS.

`tests/corpus` holds small scripts with known bugs, each paired with a fixed version; the end-to-end tests
check that each buggy one gets its verdict and each fixed one passes. The design is in
`docs/specs/2026-11-11-shellfault-design.md` and the plans in `docs/plans/`.

Releases are built by `.github/workflows/release.yml` when a `v*` tag is pushed.
