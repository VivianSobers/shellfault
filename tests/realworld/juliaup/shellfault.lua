-- juliaup-init.sh downloads the juliainstaller binary into a temporary directory, runs it and removes it.
-- curl answers from the fixture's payloads (lib/curl.bash); the binary is a stand-in
-- (payload-src/juliainstaller) that writes what the real one writes to ~/.juliaup and ~/.bashrc.
-- Run with --bash bash: the script is POSIX sh, and the instrumentation needs Bash.
return {
  script = "juliaup-init.sh",
  args = { "-y" },
  fixture = "fixture",
  stubs = { curl = { bash = "curl.bash" } },
  ignore = { ".sf-payloads/**" },
}
