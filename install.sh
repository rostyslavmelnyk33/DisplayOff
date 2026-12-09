#!/bin/bash
# Installs the latest DisplayOff release into /Applications:
#   curl -fsSL https://raw.githubusercontent.com/rostyslavmelnyk33/DisplayOff/main/install.sh | bash
set -euo pipefail

DMG_URL="https://github.com/rostyslavmelnyk33/DisplayOff/releases/latest/download/DisplayOff.dmg"
APP="/Applications/DisplayOff.app"

fail() { echo "Error: $1" >&2; exit 1; }

main() {
    [ "$(uname -s)" = "Darwin" ] || fail "DisplayOff is a macOS app."
    [ "$(uname -m)" = "arm64" ] || fail "a Mac with Apple silicon (M1 or later) is required."
    [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 13 ] || fail "macOS 13 or later is required."

    TMP="$(mktemp -d)"
    trap 'hdiutil detach -quiet "$TMP/mnt" 2>/dev/null || true; rm -rf "$TMP"' EXIT

    echo "Downloading…"
    curl -fL --progress-bar -o "$TMP/DisplayOff.dmg" "$DMG_URL"
    hdiutil attach -quiet -nobrowse -readonly -mountpoint "$TMP/mnt" "$TMP/DisplayOff.dmg"
    ditto "$TMP/mnt/DisplayOff.app" "$TMP/DisplayOff.app"

    # If an older copy is running, close it. Its guard process turns the displays
    # back on and then exits, so wait for that too.
    for pid in $(pgrep -x DisplayOff || true); do
        ps -o args= -p "$pid" | grep -q -- '--guard' || kill "$pid" 2>/dev/null || true
    done
    for _ in $(seq 25); do
        pgrep -x DisplayOff >/dev/null || break
        sleep 1
    done
    if pgrep -x DisplayOff >/dev/null; then
        fail "the running copy did not close. Quit it from its menu and try again."
    fi

    rm -rf "$APP"
    mv "$TMP/DisplayOff.app" "$APP"
    open "$APP"
    echo "Done. Look for the laptop icon in the menu bar."
}

main
