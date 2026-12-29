# ohmyzsh: recorded session

Run from `tests/realworld/ohmyzsh` with:

```bash
shellfault run --bash bash -j 4
```

- shellfault 0.2.0 at commit `e149734`, `--contain unshare`, as an unprivileged user
- Linux 6.18 x86_64 (Ubuntu 24.04), Bash 5.2.21, git 2.43.0, GNU coreutils
- `PATH=/usr/local/bin:/usr/bin:/bin`, `LANG=C.UTF-8`, nothing else from the caller's environment
- default trial selection (first and last boundary of each line), no `--sample`, so no seed

Summary as printed:

```
RERUN: second run failed (exit 1)
contain: unshare (not covered: /dev, /home, /mnt, /opt, /proc, /run, /sys)
baseline ok: 136 crash points, 4 external commands
crash: 137 trials: 107 PASS, 30 STUCK
skipped: 53 boundaries not first or last on their line, 32 ambiguous
fail (before): 16 trials: 12 PASS, 4 STUCK
skipped: 0 calls not first or last of their command on their line, 0 ambiguous
findings: 35 (cases in /home/sfuser/out/ohmyzsh/session-20261228T113537Z/cases)
```

`trials.tsv` lists every trial; `session.tsv` is the full session record.
`cases/` holds each finding without its workspaces. `shellfault replay` reruns one; every case here
was replayed and reported `REPRODUCED`.
