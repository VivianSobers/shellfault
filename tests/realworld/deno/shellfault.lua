-- The deno installer downloads a zip into ~/.deno/bin, unzips it and removes the zip. curl answers from
-- the fixture's payloads (lib/curl.bash); the zip holds a stand-in built from payload-src/deno.
-- Run with --bash bash: the script is POSIX sh, and the instrumentation needs Bash.
return {
  script = "install.sh",
  fixture = "fixture",
  stubs = { curl = { bash = "curl.bash" } },
  ignore = { ".sf-payloads/**" },
}
