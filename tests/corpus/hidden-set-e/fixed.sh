#!/usr/bin/env bash
set -euo pipefail

# Each failure stops the script: the function returns its error and is called on its own, and the
# substitution is a plain assignment.
install_config() {
  cp template.conf app.conf || return 1
  echo "configured" > status
}

install_config
version="$(cat VERSION)"
echo "version=$version" > release
