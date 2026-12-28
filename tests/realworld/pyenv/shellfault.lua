-- pyenv-installer clones pyenv and three plugins into ~/.pyenv. git answers from the fixture's
-- repositories (lib/git.bash), so nothing leaves the workspace.
return {
  script = "pyenv-installer",
  fixture = "fixture",
  stubs = { git = { bash = "git.bash" } },
  ignore = {
    ".sf-payloads/**",
    ".sf-remotes/**",
    "**/.git/index",
    "**/.git/logs/**",
    "**/.git/FETCH_HEAD",
    "**/.git/ORIG_HEAD",
  },
  -- The installer refuses to run when ~/.pyenv exists, as documented. That refusal is only a finding when
  -- it leaves the install unfinished, so a run that had already reached the reference passes.
  check = function(trial)
    if trial.verdict == "STUCK" and #trial.diff:paths() == 0 then return "PASS" end
  end,
}
