#!/usr/bin/env bash
set -euo pipefail

# Removes its lock on Ctrl-C only, so a TERM from a supervisor leaves the lock behind.
trap 'rm -f app.lock' INT
if [ -e app.lock ]; then
  echo "another run holds app.lock" >&2
  exit 1
fi
touch app.lock
echo "done" > result
rm -f app.lock
