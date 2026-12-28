# Oh My Zsh install.sh: an interrupted install refuses to re-run and can leave no ~/.zshrc

**Status:** draft, not yet reported upstream. **Verdict:** true bug for the missing `~/.zshrc`; recovery
gap for the refusal. **Effect:** a stop at any point after the clone starts leaves an installer that
will not run again; a stop or failure after `~/.zshrc` is moved aside also leaves the user with no
`~/.zshrc` (it is kept as `~/.zshrc.pre-oh-my-zsh`).

## Script

`tools/install.sh` in ohmyzsh/ohmyzsh at `35520679` (pinned in `tests/realworld/ohmyzsh/`). POSIX sh,
`set -e`. Found under Bash, and the stuck state was checked under `dash`.

## What happens

1. **Refusal.** The clone is `git init "$ZSH" && ... && git fetch && git checkout`, and its `|| { rm -rf
   "$ZSH" }` cleans up when git fails. A kill (closed terminal, Ctrl-C during a slow fetch, reboot) skips
   that cleanup. Every next run then stops at:

   ```
   The $ZSH folder already exists (/home/user/.oh-my-zsh).
   You'll need to remove it if you want to reinstall.
   ```

   The same happens for a stop anywhere later, because `~/.oh-my-zsh` exists from then on.
2. **No ~/.zshrc.** `setup_zshrc` runs `mv "$zdot/.zshrc" "$OLD_ZSHRC"`, then builds the new file with
   `sed ... > .zshrc-omztemp` and `mv -f .zshrc-omztemp .zshrc`. A stop between the two moves, or a
   failed `sed` or `mv` (which `set -e` turns into an exit), leaves no `~/.zshrc`, and because of (1) the
   installer will not put one back. zsh then starts with its new-user wizard.

## Reproduce

The state after a stop between the two moves, under dash:

```bash
export HOME="$(mktemp -d)"
mkdir -p "$HOME/.oh-my-zsh/.git" && echo '# my settings' > "$HOME/.zshrc.pre-oh-my-zsh"
dash install.sh </dev/null; echo "exit=$?"   # The $ZSH folder already exists ... exit=1
ls -A "$HOME"                                # .oh-my-zsh .zshrc.pre-oh-my-zsh   (no .zshrc)
```

(`zsh` must be on `PATH`; any executable named zsh will do.)

shellfault cases: 30 crash cases from `cases/0052-crash-KILL-51` (during the clone) to the end of
`setup_zshrc`, all `REPRODUCED: STUCK`; `cases/0151-fail-sed_1-before`, `0152-fail-sed_2-before`,
`0153-fail-mv_2-before` (`~/.zshrc` removed), and `0150-fail-mv_1-before` (the backup `mv` fails: the
user's `~/.zshrc` stays, and the refusal means the template is never installed).

## Expected

A second run finishes the install, and `~/.zshrc` is never absent. Suggested fix: write the new file
first and move it over the old one only after a copy of the old one is made (`cp` the backup, then
`mv -f` the new file, which replaces it in one step); and when `$ZSH` exists but has no `oh-my-zsh.sh`,
treat it as an unfinished install and clone again.
