# pyenv: recorded session

Run from `tests/realworld/pyenv` with:

```bash
shellfault run -j 4
```

- shellfault 0.2.0 at commit `e149734`, `--contain unshare`, as an unprivileged user
- Linux 6.18 x86_64 (Ubuntu 24.04), Bash 5.2.21, git 2.43.0, GNU coreutils
- `PATH=/usr/local/bin:/usr/bin:/bin`, `LANG=C.UTF-8`, nothing else from the caller's environment
- default trial selection (first and last boundary of each line), no `--sample`, so no seed

Summary as printed:

```
RERUN: second run failed (exit 1)
contain: unshare (not covered: /dev, /home, /mnt, /opt, /proc, /run, /sys)
baseline ok: 32 crash points, 2 external commands
crash: 33 trials: 25 PASS, 8 STUCK
skipped: 8 boundaries not first or last on their line, 0 ambiguous
fail (before): 4 trials: 1 PASS, 3 STUCK
skipped: 4 calls not first or last of their command on their line, 2 ambiguous
findings: 12 (cases in /home/sfuser/out/pyenv/session-20261228T113405Z/cases)
```

`trials.tsv` lists every trial; `session.tsv` is the full session record.
`cases/` holds each finding without its workspaces. `shellfault replay` reruns one; every case here
was replayed and reported `REPRODUCED`.
