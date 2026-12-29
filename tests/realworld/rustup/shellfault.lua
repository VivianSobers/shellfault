-- rustup-init.sh downloads the rustup-init binary into a temporary directory, runs it and removes it.
-- curl answers from the fixture's payloads (lib/curl.bash); the binary is a stand-in
-- (payload-src/rustup-init) that writes what the real one writes to ~/.cargo and ~/.profile.
-- Run with --bash bash: the script is POSIX sh, and the instrumentation needs Bash.
return {
  script = "rustup-init.sh",
  args = { "-y" },
  fixture = "fixture",
  stubs = { curl = { bash = "curl.bash" } },
  ignore = { ".sf-payloads/**" },
}
