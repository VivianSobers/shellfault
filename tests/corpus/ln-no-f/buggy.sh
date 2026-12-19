#!/usr/bin/env bash
set -euo pipefail

# When current already links to a directory, ln -s follows it and creates a second link inside the
# release directory instead of failing.
mkdir -p releases/1.0
ln -s releases/1.0 current
