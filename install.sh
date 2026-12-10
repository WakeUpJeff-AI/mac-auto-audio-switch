#!/bin/zsh
# Builds Auto Audio Switch on this Mac, installs it and starts it.
#
#   ./install.sh                      install to ~/Applications
#   INSTALL_DIR=/Applications ./install.sh
#   NO_LAUNCH=1 ./install.sh          install without starting it
set -euo pipefail
cd "${0:A:h}"

INSTALL_DIR="${INSTALL_DIR:-$HOME/Applications}"
TARGET="$INSTALL_DIR/Auto Audio Switch.app"

./build.sh

# Quit a running copy before replacing it.
pkill -x AutoAudioSwitch 2>/dev/null || true
mkdir -p "$INSTALL_DIR"
rm -rf "$TARGET"
ditto "build/Auto Audio Switch.app" "$TARGET"
echo "Installed: $TARGET"

if [[ "${NO_LAUNCH:-0}" != "1" ]]; then
  open "$TARGET"
  echo "Started. Look for the speaker or headphones icon in the menu bar,"
  echo "then pick your headset under \"Which device is the headset\" (耳机是哪个)."
fi
