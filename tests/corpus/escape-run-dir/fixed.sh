#!/usr/bin/env bash
# Installs into the current directory and reports a resumed install on stderr.
set -euo pipefail
if [ -e .installing ]; then
  echo "resumed an interrupted install" >&2
fi
touch .installing
echo "version=1" > app.conf
rm .installing
