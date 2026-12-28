# pyenv-installer: an interrupted install leaves ~/.pyenv half made and refuses to run again

**Status:** draft, not yet reported upstream. **Verdict:** recovery gap (behaves as written; the installer
tells the user what to do). **Effect:** a network error or interruption after the first clone leaves
pyenv without its plugins, and the user has to delete `~/.pyenv` by hand before the installer runs again.

## Script

`bin/pyenv-installer` in pyenv/pyenv-installer at `bdd89156` (pinned in `tests/realworld/pyenv/`).

## What happens

The installer clones four repositories: pyenv into `$PYENV_ROOT`, then pyenv-doctor, pyenv-update and
pyenv-virtualenv into `$PYENV_ROOT/plugins/`. `checkout()` already skips a directory that exists, so the
clones could resume. But the script stops first, at the top, when `$PYENV_ROOT` exists at all:

```
WARNING: Can not proceed with installation. Kindly remove the '/home/user/.pyenv' directory first.
```

So once the first clone has made `~/.pyenv`, a failed plugin clone (`failed_checkout` exits) or a stopped
run leaves an install with no plugins, and the next run refuses. A user who does not re-run sees no
error later: pyenv itself works, `pyenv update` and `pyenv virtualenv` are missing.

## Reproduce

Without the network: serve pyenv from a local bare repository and make the pyenv-doctor URL fail.

```bash
export HOME="$(mktemp -d)"
git config --global url."file://$PWD/remotes/".insteadOf https://github.com/   # holds pyenv/pyenv.git
git config --global url.file:///nonexistent/.insteadOf https://github.com/pyenv/pyenv-doctor
git config --global protocol.file.allow always
bash pyenv-installer   # Failed to git clone https://github.com/pyenv/pyenv-doctor.git (exit 255)
bash pyenv-installer   # Kindly remove the '.../.pyenv' directory first. (exit 1)
```

shellfault cases: `cases/0015-crash-KILL-15` to `cases/0022-crash-KILL-30` (killed between the first clone
and the last plugin), `cases/0035-fail-git_2-before`, `cases/0036-fail-git_7-before`,
`cases/0037-fail-git_8-before` (a clone or its `git config` fails). All replay as `REPRODUCED: STUCK`.

## Expected

A second run finishes the plugins. Suggested fix: check for an existing install by its result (for
example `$PYENV_ROOT/bin/pyenv` and all plugins present) rather than by the directory, or remove
`$PYENV_ROOT` in `failed_checkout` when this run created it.
