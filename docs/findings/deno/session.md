# deno: recorded session

Run from `tests/realworld/deno` with:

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
baseline ok: 30 crash points, 7 external commands
crash: 31 trials: 31 PASS
skipped: 1 boundary not first or last on their line, 0 ambiguous
fail (before): 7 trials: 7 PASS
skipped: 0 calls not first or last of their command on their line, 2 ambiguous
findings: 0
```

`trials.tsv` lists every trial; `session.tsv` is the full session record.
