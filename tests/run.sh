#!/bin/sh
# Run rift's tests headlessly. Pass a filter to run matching tests only.
cd "$(dirname "$0")/.." || exit 1
exec nvim --headless --clean -l tests/run.lua "$@"
