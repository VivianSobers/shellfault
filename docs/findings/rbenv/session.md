# rbenv: recorded session

Run from `tests/realworld/rbenv` with:

```bash
shellfault run -j 4
```

`fail-after/` holds a second session, `shellfault run -m fail --fail-kind after -j 4`, where each git call
runs and then reports failure, as a network error after `git remote add` has written the remote would.

- shellfault 0.2.0 at commit `e149734`, `--contain unshare`, as an unprivileged user
- Linux 6.18 x86_64 (Ubuntu 24.04), Bash 5.2.21, git 2.43.0, GNU coreutils
- `PATH=/usr/local/bin:/usr/bin:/bin`, `LANG=C.UTF-8`, nothing else from the caller's environment
- default trial selection (first and last boundary of each line), no `--sample`, so no seed

Summary as printed:

```
contain: unshare (not covered: /dev, /home, /mnt, /opt, /proc, /run, /sys)
baseline ok: 39 crash points, 5 external commands
crash: 40 trials: 39 PASS, 1 STUCK
skipped: 2 boundaries not first or last on their line, 0 ambiguous
fail (before): 10 trials: 9 PASS, 1 STUCK
skipped: 0 calls not first or last of their command on their line, 2 ambiguous
findings: 2 (cases in /home/sfuser/out/rbenv/session-20261228T113916Z/cases)
```

`trials.tsv` lists every trial; `session.tsv` is the full session record.
`cases/` holds each finding without its workspaces. `shellfault replay` reruns one; every case here
was replayed and reported `REPRODUCED`.
