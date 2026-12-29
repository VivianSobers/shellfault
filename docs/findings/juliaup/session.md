# juliaup: recorded session

Run from `tests/realworld/juliaup` with:

```bash
shellfault run --bash bash -j 4
```

- shellfault 0.2.0 at commit `e149734`, `--contain unshare`, as an unprivileged user
- Linux 6.18 x86_64 (Ubuntu 24.04), Bash 5.2.21, git 2.43.0, GNU coreutils
- `PATH=/usr/local/bin:/usr/bin:/bin`, `LANG=C.UTF-8`, nothing else from the caller's environment
- default trial selection (first and last boundary of each line), no `--sample`, so no seed

Summary as printed:

```
contain: unshare (not covered: /dev, /home, /mnt, /opt, /proc, /run, /sys)
baseline ok: 198 crash points, 5 external commands
crash: 199 trials: 199 PASS
skipped: 69 boundaries not first or last on their line, 0 ambiguous
fail (before): 17 trials: 12 PASS, 5 DIVERGED
skipped: 3 calls not first or last of their command on their line, 16 ambiguous
findings: 0 (cases in /home/sfuser/out/juliaup/session-20261228T113716Z/cases)
```

`trials.tsv` lists every trial; `session.tsv` is the full session record.

The DIVERGED failure trials are not findings, for the same reason as in rustup: failing `curl -V`
changes which calls follow.
