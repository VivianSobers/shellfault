# pnpm: recorded session

Run from `tests/realworld/pnpm` with:

```bash
PNPM_VERSION=10.20.0 shellfault run --bash bash -j 4
```

Fetch the script first with `tests/realworld/pnpm/fetch.bash`.

- shellfault 0.2.0 at commit `e149734`, `--contain unshare`, as an unprivileged user
- Linux 6.18 x86_64 (Ubuntu 24.04), Bash 5.2.21, git 2.43.0, GNU coreutils
- `PATH=/usr/local/bin:/usr/bin:/bin`, `LANG=C.UTF-8`, nothing else from the caller's environment
- default trial selection (first and last boundary of each line), no `--sample`, so no seed

Summary as printed:

```
contain: unshare (not covered: /dev, /home, /mnt, /opt, /proc, /run, /sys)
baseline ok: 236 crash points, 11 external commands
crash: 237 trials: 237 PASS
skipped: 87 boundaries not first or last on their line, 18 ambiguous
fail (before): 18 trials: 18 PASS
skipped: 3 calls not first or last of their command on their line, 1 ambiguous
not wrappable: realpath via command (9 calls)
findings: 0
```

`trials.tsv` lists every trial; `session.tsv` is the full session record.
