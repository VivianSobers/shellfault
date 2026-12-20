# shellcheck shell=bash
# A stateful stand-in for useradd: accounts go into a passwd file in the workspace home.
useradd() {
  local name="${!#}"
  if grep -q "^${name}:" "$HOME/passwd" 2>/dev/null; then
    echo "useradd: user '${name}' already exists" >&2
    return 9
  fi
  echo "${name}:x:999:999::/nonexistent:/usr/sbin/nologin" >> "$HOME/passwd"
}
