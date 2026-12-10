#!/bin/zsh
# Removes Auto Audio Switch: the app, its settings and its log.
# If you turned on "Open at Login", turn it off in the menu first
# (or remove it in System Settings > General > Login Items).
set -uo pipefail

pkill -x AutoAudioSwitch 2>/dev/null
for dir in "${INSTALL_DIR:-$HOME/Applications}" "$HOME/Applications" "/Applications"; do
  if [[ -d "$dir/Auto Audio Switch.app" ]]; then
    rm -rf "$dir/Auto Audio Switch.app" && echo "Removed: $dir/Auto Audio Switch.app"
  fi
done
defaults delete io.github.wakeupjeff-ai.auto-audio-switch 2>/dev/null && echo "Removed settings"
rm -f "$HOME/Library/Logs/AutoAudioSwitch.log"
echo "Done."
