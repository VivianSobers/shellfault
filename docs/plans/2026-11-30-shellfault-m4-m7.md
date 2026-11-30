# shellfault M4 to M7 plan

> One unit per builder run, main checkout, changes left uncommitted. One behaviour plus its test per unit. RED first.

**M4:** Lua scenarios. **M5:** containment backends. **M6:** parallel trials, report formats, GitHub Action,
release v0.2. **M7:** real-world scripts and findings.
**Spec:** docs/specs/2026-11-11-shellfault-design.md: "Isolation and side effects", "Scenarios (Lua)",
"Reproducibility", "Command-line interface", "Testing the tool", "Distribution". Conventions and global
constraints: docs/plans/2026-11-30-shellfault-m2-m3.md (they all apply here).

## Global constraints

- Acceptance for every unit: `nix develop -c scripts/check.sh`. Never weaken a test or drop a Bash version.
- The Lua state is sandboxed: no `os.execute`, `io.popen`, binary chunk `load`, `require` of C modules, or
  file access outside the scenario's directory. Any unit that adds a Lua API function adds a sandbox test.
- Effects outside the workspace never run for real unless `--allow` names the command.
- A backend that fails its startup check falls back to `none` with a warning, except where the spec says it
  refuses.

## M4 units

### U4.1 `feat: load scenario file in sandbox`
Load `-f FILE` or `./shellfault.lua`; the chunk must return a table; unknown top-level keys are a usage error
(exit 2). Sandbox tests: `os.execute`, `io.popen`, `load` of a binary chunk, `dofile` outside the scenario
directory all fail.

### U4.2 `feat: take script and args from scenario`
`script` and `args` (with `$HOME` expanded to the workspace home) used when the command line gives none;
the command line wins when both are present. Bats test.

### U4.3 `feat: build fixture from scenario`
`fixture` as a directory path (copied) or a function receiving `sf` with `mkdir`, `copy` (source inside the
scenario directory only), `write(path, text)`, `chmod`. Zig tests for path escapes (`..`, absolute paths)
rejected; bats test on a corpus script.

### U4.4 `feat: ignore paths from scenario`
`ignore` glob list applied to manifests and diffs. Unit tests for the glob matcher; bats test where a
pid file difference is ignored.

### U4.5 `feat: normalize file contents before compare`
`normalize[path] = function(text)` applied before hashing for comparison; errors in the function are setup
errors with the Lua message. Unit + bats test.

### U4.6 `feat: capture probe output as state`
`probes[name] = "command"` run in the workspace after each run; output becomes a manifest entry
`probe:<name>` compared like a file. Bats test with a probe that prints a counter file.

### U4.7 `feat: stub effectful commands by default`
Default deny list (spec Layer 2 list plus `scp`, `rsync` to remote targets, `npm publish`, `pip upload`) as
preload functions that append argv, cwd and stdin hash to `effects.log` and return 0. `--allow CMD` passes
through. Preload bats under all Bash versions; e2e test that `curl` in a corpus script is journaled, not
run.

### U4.8 `feat: script stub output and bash stubs`
Scenario `stubs[cmd] = { stdout = ..., status = ... }` or `{ bash = "file" }` (a function definition sourced
by the preload, keeping state in the workspace). Corpus pair: script running `useradd` twice after a crash
with a stateful fake; buggy gets a finding, fixed passes.

### U4.9 `feat: report double effects marked once`
`once` entries (cmd plus Lua pattern on the joined argv); if a match appears more than once across faulted
plus recovery runs the verdict is `DOUBLE`. Extend the verdict function and its table tests. Corpus pair:
webhook POST sent before and after a crash point (buggy DOUBLE, fixed uses a marker file).

### U4.10 `feat: skip judging optional call failures`
`optional` entries: the faulted run of a failure trial on a matching call is not judged (`SILENT` not
reported); recovery must still reach the reference. Table tests plus bats.

### U4.11 `feat: select faults from scenario`
`select(points, calls)` returning point and call lists; expose `points:first_and_last_per_line()`,
`points:all()`, `points:in_file(f)`, `calls:all()`, `calls:named(cmd)`. Unit tests for the Lua bindings;
bats test that a scenario selecting one line runs exactly those trials.

### U4.12 `feat: override verdicts with scenario check`
`check(trial)` gets verdict, mode, boundary, and a `diff` object with `only(glob)` and `paths()`; a returned
string replaces the verdict (validated against the verdict set). Unit + bats test.

### U4.13 `test: add once effect corpus pair`
The spec's "non-idempotent effect that should be marked once" corpus pair with its scenario file.

### U4.14 `docs: document scenario files`
README section with the spec's example scenario adjusted to the real API names, and each hook's meaning.
Plain style.

## M5 units

### U5.1 `feat: check containment backend at startup`
`--contain none|unshare|container|sandbox`, default by platform, startup self-check per backend, fallback to
`none` with a warning; refuse to run as root with `none` unless `--unsafe`. Unit tests for the decision
table; bats for the root refusal (simulated through an env hook used only in tests).

### U5.2 `feat: run trials in user namespaces`
Linux `unshare` backend: user, mount and network namespaces via `unshare(2)` in the engine, overlay of `/`
with a writable upper dir per trial, workspace bind-mounted. Bats test on Linux (skipped elsewhere): the
target cannot reach the network and its writes outside the workspace do not appear on the host.

### U5.3 `feat: report writes escaping the workspace`
After a contained run, list files in the overlay upper layer outside the workspace; any entry gives verdict
`ESCAPED` with exact paths in the case. Corpus pair: script writing `~/../etc-like` absolute path vs fixed
writing under `$HOME`.

### U5.4 `feat: run trials in containers`
`container` backend with `--image`: Docker or Podman, workspace mounted, network off, the preload and bash
from the image. Bats test gated on a working Docker or Podman (skip otherwise).

### U5.5 `feat: sandbox trials on macos`
`sandbox` backend generating an `sandbox-exec` profile denying writes outside the workspace and network.
Zig unit test of the generated profile text; bats test runs only on macOS (CI runner).

### U5.6 `test: no leaks under every backend`
Extend the process leak test (U2.15) to run under each available backend.

### U5.7 `docs: document containment backends`
README section: table of backends, defaults, fallbacks, the Ubuntu 24.04 AppArmor note with the exact
error users see and what to do. Plain style.

## M6 units

### U6.1 `feat: run trials in parallel`
`-j N`: trials in parallel, each in its own workspace; output order and case numbering identical to `-j 1`.
Bats test compares `-j 1` and `-j 4` summaries and case directory names on a corpus script.

### U6.2 `feat: write tap reports`
`--format tap`. Bats test against a golden file.

### U6.3 `feat: write junit reports`
`--format junit`; validate structure with a schema test (xmllint from the dev shell if present).

### U6.4 `feat: write json reports`
`--format json` with a documented schema `docs/report.schema.json`; Zig test validates output against the
field list.

### U6.5 `ci: add github action wrapper`
`action.yml` (composite): installs the release binary for the runner OS, runs `shellfault run` with inputs,
uploads the session directory as an artifact on findings. A workflow in this repo uses the local action on a
corpus script. Validate with actionlint.

### U6.6 `chore: prepare release v0.2`
Version bump to 0.2.0 in the build and CLI `--version`, CHANGELOG entries for v0.1 and v0.2 from the git
history. Do not tag.

## M7 units

M7 runs the tool on real projects' install and setup scripts. Filing anything upstream is outward facing and
is done only by the owner. Builders write findings and draft reports into `docs/findings/`, nothing else
leaves the machine.

### U7.1 `exp: choose real world target scripts`
Pick 8 to 12 widely used open-source install or setup scripts that run without root inside a workspace
(for example language toolchain installers and dotfile bootstrap scripts). For each: upstream URL, pinned
commit or release, license, why it is a fit. Store pinned copies under `tests/realworld/<name>/` only when
the license allows redistribution; otherwise store a fetch script with the pinned URL and checksum.

### U7.2 `test: scenarios for real world scripts`
A scenario file per target with stubs for its network calls (scripted output from recorded responses stored
in the repo), fixture, ignores and normalizers so the reference run is deterministic (`RERUN` passes).

### U7.3 `exp: run shellfault on real scripts`
Run `--mode both` on each target; save sessions under `docs/findings/<name>/` (summary plus case directories
of findings, with workspaces omitted). Record exact versions, command and seed.

### U7.4 `docs: triage real world findings`
For each finding: replay it (must reproduce), minimize to the smallest trial, decide true bug vs scenario
gap, and write a draft upstream report in `docs/findings/<name>/report.md`. Fix the scenario for false
positives and rerun.

### U7.5 `docs: lead readme with findings`
README opens with the confirmed findings table (project, script, verdict, one-line effect, upstream status
"not yet reported" until the owner files them). Plain style.
