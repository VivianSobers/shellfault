#!/usr/bin/env bash
set -euo pipefail

# Adds the port setting by appending to the live file one line at a time.
if ! grep -q '^port=' app.conf; then
  echo "# added by setup" >> app.conf
  echo "port=8080" >> app.conf
fi
