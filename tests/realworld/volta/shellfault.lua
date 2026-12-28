-- The volta installer downloads a release tarball, extracts it into ~/.volta/bin and runs `volta setup`,
-- which edits the shell profile. curl answers from the fixture's payloads (lib/curl.bash); the tarball
-- holds stand-ins built from payload-src/volta.
return {
  script = "volta-install.sh",
  fixture = "fixture",
  stubs = { curl = { bash = "curl.bash" } },
  ignore = { ".sf-payloads/**" },
}
