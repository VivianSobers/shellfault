#!/usr/bin/env bash
set -euo pipefail
PATH="$PWD/bin:$PATH"

# The download lands in a temporary file and is moved into place only when it succeeded.
fetch https://example.invalid/1.0/notes > notes.tmp
mv notes.tmp notes.txt
cp notes.txt share/notes.txt
