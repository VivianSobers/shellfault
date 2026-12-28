-- The chezmoi installer looks up the latest release, downloads the tarball and its checksums, checks the
-- tarball and copies the binary to the -b directory. curl answers from the fixture's payloads
-- (lib/curl.bash); the tarball holds a stand-in built from payload-src/chezmoi.
-- Run with --bash bash: the script is POSIX sh, and the instrumentation needs Bash.
return {
  script = "install.sh",
  args = { "-b", "$HOME/bin" },
  fixture = "fixture",
  stubs = { curl = { bash = "curl.bash" } },
  ignore = { ".sf-payloads/**" },
}
