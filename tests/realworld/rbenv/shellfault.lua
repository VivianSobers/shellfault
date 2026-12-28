-- rbenv-installer clones rbenv and ruby-build into ~/.rbenv. git answers from the fixture's
-- repositories (lib/git.bash), so nothing leaves the workspace.
return {
  script = "rbenv-installer",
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
}
