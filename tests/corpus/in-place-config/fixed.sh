#!/usr/bin/env bash
set -euo pipefail

# Writes the new file next to the old one and renames it into place in one step.
if ! grep -q '^port=' app.conf; then
  {
    cat app.conf
    echo "# added by setup"
    echo "port=8080"
  } > app.conf.tmp
  mv app.conf.tmp app.conf
fi
