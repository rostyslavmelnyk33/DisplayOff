#!/bin/bash
# Packs build/DisplayOff.app into build/DisplayOff.dmg. Needs dmgbuild (pip install dmgbuild).
set -euo pipefail
cd "$(dirname "$0")/.."
rm -f build/DisplayOff.dmg
dmgbuild -s scripts/dmg-settings.py DisplayOff build/DisplayOff.dmg
