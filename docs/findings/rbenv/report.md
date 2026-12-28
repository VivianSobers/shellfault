# rbenv-installer: a failed first install can never be re-run

**Status:** draft, not yet reported upstream. **Verdict:** true bug. **Effect:** after one network error
during the first install, every later run of the installer fails until the user deletes `~/.rbenv`.

## Script

`bin/rbenv-installer` in rbenv/rbenv-installer at `a5350919` (pinned in `tests/realworld/rbenv/`).

## What happens

The git install path runs, under `set -e`:

```bash
mkdir -p ~/.rbenv
cd ~/.rbenv
git init
git remote add -f -t master origin https://github.com/rbenv/rbenv.git
git checkout -b master origin/master
```

`git remote add -f` writes the remote to `.git/config` before it fetches. If the fetch fails (no network,
a proxy error, a reset connection), or the run is stopped after the remote is added, `~/.rbenv` holds a
repository with `origin` and no checkout. `~/.rbenv/bin/rbenv` does not exist, so the next run takes the
same install path again, and `git remote add` stops it:

```
Reinitialized existing Git repository in /home/user/.rbenv/.git/
error: remote origin already exists.
```

Running the installer again is what a user does after a network error, and it cannot succeed.

## Reproduce

Without the network: point git at a missing path, run the installer twice.

```bash
export HOME="$(mktemp -d)"
git config --global url.file:///nonexistent/.insteadOf https://github.com/
bash rbenv-installer   # error: Could not fetch origin (exit 1)
bash rbenv-installer   # error: remote origin already exists. (exit 3)
```

shellfault cases: `cases/0014-crash-KILL-13` (killed before `git checkout`), `cases/0045-fail-git_3-before`
(`git checkout` fails), `fail-after/cases/0004-fail-git_2-after` (the fetch in `git remote add -f` fails
after the remote is written). All three replay as `REPRODUCED: STUCK`.

## Expected

A second run finishes the install. Suggested fix: make the remote step idempotent, for example
`git remote add origin URL 2>/dev/null || git remote set-url origin URL`, then `git fetch origin master`
and `git checkout -B master origin/master`.
