-- The oh-my-zsh installer clones into ~/.oh-my-zsh, moves the user's ~/.zshrc to ~/.zshrc.pre-oh-my-zsh
-- and writes a new one. git answers from the fixture's repositories (lib/git.bash); zsh only has to exist.
-- Run with --bash bash: the script is POSIX sh, and the instrumentation needs Bash.
return {
  script = "install.sh",
  fixture = "fixture",
  stubs = {
    git = { bash = "git.bash" },
    zsh = { status = 0 },
  },
  ignore = {
    ".sf-payloads/**",
    ".sf-remotes/**",
    "**/.git/index",
    "**/.git/logs/**",
    "**/.git/FETCH_HEAD",
    "**/.git/ORIG_HEAD",
  },
  -- The installer refuses to run when ~/.oh-my-zsh exists, as documented. That refusal is only a finding
  -- when it leaves the install unfinished, so a run that had already reached the reference passes.
  check = function(trial)
    if trial.verdict == "STUCK" and #trial.diff:paths() == 0 then return "PASS" end
  end,
}
