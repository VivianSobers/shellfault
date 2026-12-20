-- useradd and getent act on the machine's accounts. These stand-ins keep the accounts in the workspace.
return {
  stubs = {
    useradd = { bash = "useradd.bash" },
    getent = { bash = "getent.bash" },
  },
}
