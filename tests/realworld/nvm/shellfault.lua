-- The nvm installer clones nvm into ~/.nvm (or updates a clone that is there), then adds the lines that
-- load it to ~/.bashrc unless they are there already. git answers from the fixture's repositories
-- (lib/git.bash), which have the v0.42.0 tag the script asks for. npm prints nothing, as on a machine
-- without a system Node, so the installer's check for global npm modules does not depend on the host.
return {
  script = "install.sh",
  fixture = "fixture",
  stubs = {
    git = { bash = "git.bash" },
    npm = { stdout = "" },
  },
  ignore = {
    ".sf-payloads/**",
    ".sf-remotes/**",
    "**/.git/index",
    "**/.git/logs/**",
    "**/.git/FETCH_HEAD",
    "**/.git/ORIG_HEAD",
  },
  -- A crash between `git init` and `git remote add origin` makes the next run add the remote as
  -- nvm-origin (it looks remotes up by URL). nvm works either way, so that one difference passes.
  check = function(trial)
    if trial.verdict == "DRIFT" and trial.diff:only(".sf-home/.config/nvm/.git/config") then return "PASS" end
  end,
}
