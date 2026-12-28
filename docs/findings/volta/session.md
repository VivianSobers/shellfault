# volta: recorded session

Run from `tests/realworld/volta` with:

```bash
shellfault run -j 4
```

- shellfault 0.2.0 at commit `e149734`, `--contain unshare`, as an unprivileged user
- Linux 6.18 x86_64 (Ubuntu 24.04), Bash 5.2.21, git 2.43.0, GNU coreutils
- `PATH=/usr/local/bin:/usr/bin:/bin`, `LANG=C.UTF-8`, nothing else from the caller's environment
- default trial selection (first and last boundary of each line), no `--sample`, so no seed

Summary as printed:

```
contain: unshare (not covered: /dev, /home, /mnt, /opt, /proc, /run, /sys)
baseline ok: 105 crash points, 6 external commands
crash: 106 trials: 98 PASS, 8 DRIFT
skipped: 17 boundaries not first or last on their line, 0 ambiguous
fail (before): 8 trials: 2 PASS, 6 SILENT
skipped: 0 calls not first or last of their command on their line, 2 ambiguous
findings: 14 (cases in /home/sfuser/out/volta/session-20261228T113419Z/cases)
```

`trials.tsv` lists every trial; `session.tsv` is the full session record.
`cases/` holds each finding without its workspaces. `shellfault replay` reruns one; every case here
was replayed and reported `REPRODUCED`.
