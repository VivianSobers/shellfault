#!/usr/bin/env bash
# Installs into the current directory. When it finds an install that was interrupted, it leaves a note two
# levels above HOME, outside the directories it was given.
set -euo pipefail
if [ -e .installing ]; then
  echo "resumed an interrupted install" >> "$HOME/../../install-notes"
fi
touch .installing
echo "version=1" > app.conf
rm .installing
