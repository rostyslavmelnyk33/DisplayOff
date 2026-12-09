#!/bin/bash
# Runs the logic tests against a pretend set of displays. Works on macOS and Linux.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
for test in core_test arrange_test; do
    cc -g -Wall -Wno-unused-function -fsanitize=address,undefined -o "build/$test" "tests/$test.c" -lm
    "build/$test"
done
