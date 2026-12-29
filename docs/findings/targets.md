# Real-world targets (M7)

Install and setup scripts from the projects' own repositories, run by shellfault to find crash-recovery and
failure-handling bugs. Every target runs without root, inside a trial workspace, under `--contain unshare`
with the network off. Network calls (`curl`, `git clone`, `git fetch`) go to stand-ins in
`tests/realworld/lib/` that answer from small fixture payloads written for this repository: release
archives hold a stand-in binary that only writes what the real one would, and repositories are built from
fixture trees. No upstream release binary is downloaded or run. Only reliability is tested: what state a
crash or a failed command leaves behind, and whether running the script again recovers.

Each `tests/realworld/<name>/` directory holds the pinned script (or, for pnpm, a script that fetches it),
its license, a `SOURCE` file with the upstream URL, commit and SHA-256, the scenario (`shellfault.lua`),
the fixture, and the sources of its payloads (`payload-src/`, archives built with `lib/archive.py`).

| Name | Script (official source) | Pinned commit | License | Why it fits | Scenario |
| --- | --- | --- | --- | --- | --- |
| rustup | `rustup-init.sh` in rust-lang/rustup | `8a581713` | MIT or Apache-2.0 | POSIX sh; downloads `rustup-init` to a temporary directory and runs it | stand-in `rustup-init` writes `~/.cargo` and a line in `~/.profile`; args `-y` |
| nvm | `install.sh` in nvm-sh/nvm | `c8b4c05b` | MIT | Bash; clones into the install directory or updates it, then adds lines to `~/.bashrc` | fixture repository with tag `v0.42.0`; `npm` prints nothing |
| pyenv | `bin/pyenv-installer` in pyenv/pyenv-installer | `bdd89156` | MIT | Bash; clones pyenv and three plugins into `~/.pyenv` and refuses to run when it exists | fixture repositories; the documented refusal after a finished install passes |
| rbenv | `bin/rbenv-installer` in rbenv/rbenv-installer | `a5350919` | CC0-1.0 | Bash; `git init`, `git remote add -f`, `git checkout` into `~/.rbenv`, then ruby-build | fixture repositories; stand-in `rbenv root` |
| ohmyzsh | `tools/install.sh` in ohmyzsh/ohmyzsh | `35520679` | MIT | POSIX sh; clones into `~/.oh-my-zsh`, moves `~/.zshrc` aside and writes a new one | fixture repository and `~/.zshrc`; `zsh` only has to exist |
| deno | `install.sh` in denoland/deno_install | `41d4676f` | MIT | POSIX sh; downloads a zip into `~/.deno/bin`, unzips it, removes the zip | fixture zip with a stand-in `deno` |
| volta | `dev/unix/volta-install.sh` in volta-cli/volta | `5eedd5fb` | BSD-2-Clause | Bash; downloads a tarball, extracts it into `~/.volta/bin`, runs `volta setup` | fixture tarball; stand-in `volta setup` edits `~/.bashrc` |
| pnpm | `install.sh` in pnpm/get | `03bd13d9` | none published | POSIX sh; downloads the binary to a temporary directory and runs `pnpm setup` | `PNPM_VERSION=10.20.0` (release binary path); stand-in `pnpm setup` |
| chezmoi | `assets/scripts/install.sh` in twpayne/chezmoi | `8ad55ac0` | MIT | POSIX sh; looks up the release, downloads tarball and checksums, verifies, copies the binary | `-b $HOME/bin`; fixture release JSON, tarball and checksums |
| juliaup | `deploy/shellscript/juliaup-init.sh` in JuliaLang/juliaup | `528d252f` | MIT | POSIX sh; downloads `juliainstaller` to a temporary directory and runs it | stand-in installer writes `~/.juliaup` and a block in `~/.bashrc`; args `-y` |

POSIX `sh` scripts run under `--bash bash`, because the instrumentation needs Bash. A finding on such a
script is reproduced under `dash` by hand before it goes in a report.

## Left out

- **starship** (`install/install.sh` in starship/starship): it refuses to run under Bash unless
  `POSIXLY_CORRECT` is set, and Bash in POSIX mode does not read `BASH_ENV`, so shellfault cannot
  instrument it. juliaup, the reserve target, took its place.
- **bun** (`src/cli/install.sh` in oven-sh/bun): the script is no longer at that path.

## Environment of the recorded sessions

shellfault at the commit that records the sessions (see each `session.md`), as an unprivileged user,
`--contain unshare`, `PATH=/usr/local/bin:/usr/bin:/bin`, `LANG=C.UTF-8`, on Linux x86_64 with GNU
coreutils, git 2.x and Bash 5.2 as `bash`. Tools installed on the host (a system `rbenv`, `npm`, `pnpm`)
are left out of `PATH` or stubbed, so they do not change the installers' choices.
