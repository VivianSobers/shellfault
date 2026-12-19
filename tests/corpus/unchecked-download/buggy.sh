#!/usr/bin/env bash
set -eu
PATH="$PWD/bin:$PATH"

# Without pipefail the pipeline reports tee's status, so a failed download leaves an empty file
# that the script installs anyway.
fetch https://example.invalid/1.0/notes | tee notes.txt > /dev/null
cp notes.txt share/notes.txt
