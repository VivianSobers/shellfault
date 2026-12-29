# nvm: recorded session

Run from `tests/realworld/nvm` with:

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
baseline ok: 181 crash points, 3 external commands
crash: 182 trials: 182 PASS
skipped: 30 boundaries not first or last on their line, 0 ambiguous
fail (before): 2 trials: 2 PASS
skipped: 0 calls not first or last of their command on their line, 5 ambiguous
not wrappable: ps via command (1 call)
not wrappable: sed via command (2 calls)
not wrappable: grep via command (2 calls)
not wrappable: tail via command (1 call)
not wrappable: uname via command (1 call)
findings: 0
```

`trials.tsv` lists every trial; `session.tsv` is the full session record.

The scenario's `check` accepts one difference: a crash between `git init` and `git remote add origin`
makes the next run name the remote `nvm-origin`, which nvm works with.
