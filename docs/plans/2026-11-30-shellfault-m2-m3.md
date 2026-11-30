# shellfault M2 and M3 plan

> One unit per builder run, main checkout, changes left uncommitted. One behaviour plus its test per unit. RED first.

**M2:** crash mode, verdicts, case directories, `replay`. **M3:** failure-injection mode, release v0.1.
**Spec:** docs/specs/2026-11-11-shellfault-design.md: "Boundary IDs", "Runs and trials", "Crash mode",
"Failure-injection mode", "Verdicts", "State capture and comparison", "Reproducibility", "Command-line
interface", "Testing the tool". M0-M1 plan: docs/plans/2026-11-11-shellfault-m0-m1.md (conventions).

## Global constraints

- Acceptance for every unit: `nix develop -c scripts/check.sh` (Zig unit tests, bats e2e under Bash 3.2-5.3,
  ShellCheck, cross builds). Never weaken a test or drop a Bash version.
- Engine logic (selection, verdicts, case format, diffing) gets Zig unit tests; user-visible behaviour gets
  bats tests in tests/e2e against the built binary; every new corpus script gets a buggy and a fixed version.
- A session must never leave processes behind; any unit that starts processes adds or extends a leak test.
- Exit status: 0 no findings, 1 findings, 2 usage/setup errors.

## M2 units

### U2.1 `feat: arm crash fault in preload`
Preload reads `SF_FAULT=crash:<boundary-id>:<signal>` and, in the trap before that boundary (or at `end`
after the last command, before the EXIT trap), writes a fault record to the trace and signals its own
process group. Bats preload test under all Bash versions: commands before N ran, N did not.

### U2.2 `feat: escalate to kill after grace`
For TERM/INT/HUP the engine waits a grace period (default 2 s, flag later) and sends KILL to the group if
alive. Supervise test with a script that traps TERM and sleeps.

### U2.3 `feat: run crash trial and recovery`
Session: for one selected boundary, fresh workspace copy, faulted run, then recovery run with no fault, capture
end-state manifest. Zig/bats test on a 3-line script.

### U2.4 `feat: classify trial verdicts`
Pure Zig function: inputs (faulted exit, recovery exit, recovered manifest diff vs reference, timeout flags,
divergence flag) → PASS / STUCK / DRIFT / TIMEOUT / DIVERGED. Table-driven unit tests covering each row of the
spec's verdict table that applies to crash mode.

### U2.5 `feat: detect trace divergence before fault`
Compare the faulted run's trace prefix with the reference up to the fault point; mismatch → DIVERGED
(inconclusive, not a finding). Unit test with crafted traces.

### U2.6 `feat: run crash trials over selection`
`shellfault run --mode crash` iterates the default selection (first and last per source line, already in
points.zig), prints one line per trial and a summary with counts per verdict and skipped count; exit 1 if any
finding. Bats test on corpus append-twice (expects a finding) and its fixed version (expects 0).

### U2.7 `feat: add exhaustive and sampled selection`
`--exhaustive` and `--sample N --seed S` (reproducible: same seed → same boundaries). Zig tests for sampling
determinism; bats test that two runs with the same seed list identical points.

### U2.8 `feat: add signal option for crash`
`-s/--signal KILL|TERM|INT|HUP` wired to U2.1/U2.2. Corpus pair: trap-exit-not-term (cleanup on EXIT only)
buggy gets a finding under TERM, fixed passes.

### U2.9 `feat: write case directories for findings`
For each non-PASS trial write `cases/NNNN-crash-SIG-<id with / as _>/` with case.json, fixture.sha256,
trace.log, faulted.out, recovery.out, state.manifest, state.diff; `--keep` keeps workspace/. Unit test of the
directory name and file set.

### U2.10 `feat: record environment in case json`
case.json fields per spec "Reproducibility" (version, git commit, bash path/version, OS/kernel, scenario hash
or null, mode, signal, boundary id, file, line, function stack, command text, seed, limits, env snapshot) with
`*TOKEN*`, `*SECRET*`, `*PASSWORD*`, `*KEY*` redacted. Unit test for redaction and required keys.

### U2.11 `feat: replay a recorded case`
`shellfault replay CASE` rebuilds the fixture from the session, reruns the same trial, and reports
REPRODUCED or FLAKY (different verdict or diff). Bats test on a case produced by U2.6's buggy corpus script.

### U2.12 `feat: open shell in replayed workspace`
`replay --shell` opens `$SHELL` (or bash) in the workspace at the crash point or end of recovery. Bats test
using a non-interactive SHELL that prints its cwd and exits.

### U2.13 `test: add lock file corpus pair`
Corpus pair: lock file never removed after a kill (buggy STUCK), fixed uses trap/stale-lock check.

### U2.14 `test: add in place config corpus pair`
Corpus pair: config written in place (buggy DRIFT/STUCK under crash), fixed writes temp + mv.

### U2.15 `test: no process outlives a session`
Leak test: target double-forks a daemon; after `shellfault run` returns, no process with the session's
SF_RUN_ID remains (Linux via subreaper path). Bats.

### U2.16 `feat: summarize sessions with report`
`shellfault report DIR` reads a finished session dir and prints the same summary as the end of `run`. Bats.

## M3 units

### U3.1 `feat: list wrappable external calls`
From the reference trace, list external commands with call counts and absolute paths seen; `points` prints
them and the commands seen but not wrappable (via command/exec/env/xargs/find -exec). Zig + bats.

### U3.2 `feat: fail call before it runs`
Preload defines a counting wrapper for the target command (and its absolute paths from the trace); on call k
it does not run, prints an error to stderr and returns status (default 1). Preload bats under all Bash versions.

### U3.3 `feat: fail call after it runs`
`after` kind: runs the command, then returns nonzero. Preload bats.

### U3.4 `feat: run failure trials`
`--mode fail` iterates every (command, call k) from U3.1 with the default kind; faulted + recovery runs as in
crash mode. Bats on a small script.

### U3.5 `feat: report silent failures`
Verdict SILENT: faulted run exited 0 although the injected failure happened and the state was wrong. Extend
the verdict function and its table tests.

### U3.6 `test: add hidden set -e corpus pair`
Corpus pair: failure hidden by `set -e` inside `$(...)` / a function in a condition → SILENT; fixed passes.

### U3.7 `test: add unchecked download corpus pair`
Corpus pair: download piped to a file then used even if it failed (stub the download command with a local
script on PATH inside the fixture) → SILENT or DRIFT; fixed passes.

### U3.8 `feat: run both modes by default`
`--mode both` default runs crash then fail trials; summary splits by mode. Bats.

### U3.9 `test: add mkdir and ln rerun corpus`
Extend mkdir-no-p with an `ln -s` without `-f` pair; RERUN expected for buggy, PASS for fixed.

### U3.10 `docs: write usage section in readme`
README: what it does, install (nix run, release binaries), quick start on a corpus script with the real
output from running it, verdict table, limits from the spec (what is not intercepted in v1).

### U3.11 `ci: build release binaries on tag`
GitHub workflow: on tag `v*`, cross-build x86_64/aarch64 linux-musl and macOS, attach to the release with
SHA256SUMS. Validate with `actionlint` (nix) locally. Do not create a tag.
