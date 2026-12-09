#!/bin/bash
# Writes a version and the checksum of its disk image into the Homebrew cask.
#   scripts/update-cask.sh 1.5 build/DisplayOff.dmg
set -euo pipefail
version="$1"
sha="$(shasum -a 256 "$2" | cut -d ' ' -f 1)"
cask="$(dirname "$0")/../Casks/displayoff.rb"
perl -pi -e 's/^  version ".*"/  version "'"$version"'"/; s/^  sha256 ".*"/  sha256 "'"$sha"'"/' "$cask"
