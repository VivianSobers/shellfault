# volta-install.sh: a failed install exits 0, and a re-run never configures the profile

**Status:** draft, not yet reported upstream. **Verdict:** true bug (two effects of one cause).
**Effect:** `curl ... | bash` reports success when the download or extraction failed, so CI and setup
scripts carry on without Volta; and an install stopped before `volta setup` is never finished by running
the installer again.

## Script

`dev/unix/volta-install.sh` in volta-cli/volta at `5eedd5fb` (pinned in `tests/realworld/volta/`).

## What happens

`install_version` runs the install, then:

```bash
  if [ "$?" == 0 ]
  then
      if [ "$should_run_setup" == "true" ]; then
        info 'Finished' "installation. Updating user profile settings."
        "$install_dir"/bin/volta setup
      ...
  fi
}
```

and it is the last command of the script. When the install fails, the `if` has no `else`, so the `if`
statement and the script exit with status 0.

1. **Exit 0 after a failure.** A failed `curl` for the latest version or the archive, a failed `uname`,
   `mktemp` or `tar` all print an error and end with exit 0. A failed version lookup also goes on with
   an empty version (`Installing latest version of Volta ()`).
2. **Setup skipped on re-run.** If the run stops after the archive is extracted and before
   `volta setup`, `~/.volta/bin/volta` exists. On the next run `upgrade_is_ok` reports
   `Version 2.0.2 already installed` and returns 1, `volta setup` is skipped, and the script exits 0.
   `~/.bashrc` never gets `VOLTA_HOME` and `PATH`.

## Reproduce

```bash
export HOME="$(mktemp -d)"
mkdir -p bin && printf '#!/bin/sh\nexit 22\n' > bin/curl && chmod +x bin/curl
PATH="$PWD/bin:/usr/bin:/bin" bash volta-install.sh; echo "exit=$?"   # Error: Could not download ... exit=0
```

shellfault cases: `cases/0107-fail-curl_1-before`, `0108`/`0109-fail-uname`, `0110-fail-mktemp_1-before`,
`0111-fail-curl_2-before`, `0114-fail-tar_1-before` (`REPRODUCED: SILENT`), and
`cases/0098-crash-KILL-69` to `cases/0105-crash-KILL-76` (killed before `volta setup`,
`REPRODUCED: DRIFT`: the profile lines are missing after recovery).

## Expected

A failed install exits non-zero, and a re-run of an unfinished install runs `volta setup`. Suggested fix:
`install_release ... || exit 1` (or `else exit 1` on the `if`), and treat "already installed" as success
that still runs setup.
