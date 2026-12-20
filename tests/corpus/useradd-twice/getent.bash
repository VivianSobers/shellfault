# shellcheck shell=bash
# Looks accounts up in the passwd file the useradd stand-in writes.
getent() {
  [ "$1" = passwd ] || return 1
  grep "^$2:" "$HOME/passwd" 2>/dev/null
}
