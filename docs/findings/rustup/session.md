# rustup: recorded session

Run from `tests/realworld/rustup` with:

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
baseline ok: 227 crash points, 6 external commands
crash: 228 trials: 228 PASS
skipped: 61 boundaries not first or last on their line, 0 ambiguous
fail (before): 21 trials: 16 PASS, 5 DIVERGED
skipped: 3 calls not first or last of their command on their line, 17 ambiguous
findings: 0 (cases in /home/sfuser/out/rustup/session-20261228T113448Z/cases)
```

`trials.tsv` lists every trial; `session.tsv` is the full session record.

The five DIVERGED failure trials are not findings: failing `curl -V` makes the script choose other curl
options, so the later calls no longer line up with the reference.
