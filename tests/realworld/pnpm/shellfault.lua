-- The pnpm installer downloads the pnpm binary into a temporary directory and runs `pnpm setup`, which
-- copies it to PNPM_HOME and edits ~/.bashrc. Fetch the script first with fetch.bash. Run with
-- PNPM_VERSION=10.20.0, which downloads a release binary: pnpm 12 checks npm registry signatures that a
-- fixture cannot sign. curl answers from the fixture's payloads (lib/curl.bash); the binary is a stand-in
-- (payload-src/pnpm). Run with --bash bash: the script is POSIX sh, and the instrumentation needs Bash.
return {
  script = "install.sh",
  fixture = "fixture",
  stubs = { curl = { bash = "curl.bash" } },
  ignore = { ".sf-payloads/**" },
}
