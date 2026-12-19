#!/usr/bin/env bash
set -euo pipefail

# Takes the lock over when the run that holds it is gone.
if [ -e app.lock ]; then
  holder="$(cat app.lock)"
  if kill -0 "$holder" 2>/dev/null; then
    echo "app.lock is held by $holder" >&2
    exit 1
  fi
  rm -f app.lock
fi
echo "$$" > app.lock
echo "installed" > state
rm -f app.lock
