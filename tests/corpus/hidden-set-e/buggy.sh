#!/usr/bin/env bash
set -euo pipefail

# set -e does not apply inside a function called as an if condition, nor to a command
# substitution inside another command's arguments, so both failures below go unnoticed.
install_config() {
  cp template.conf app.conf
  echo "configured" > status
}

if install_config; then
  echo "version=$(cat VERSION)" > release
fi
