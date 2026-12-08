#!/bin/sh
# Hands the Fn key from Wispr Flow to Voice Use: quits Wispr Flow, stops it from starting at login, and
# makes a lone Fn press do nothing (so releasing Fn after a dictation never opens the emoji picker). Nothing is deleted.
# `--fn-only` does just the Fn part (the installer always runs that). Undo: ~/.config/voice-use/undo-wispr.sh. The Fn
# value is recorded the first time only (the original state); each Wispr Flow part is added when it happens, once.
set -e
fn_only=0; [ "$1" = "--fn-only" ] && fn_only=1
undo="$HOME/.config/voice-use/undo-wispr.sh"
mkdir -p "$(dirname "$undo")"; chmod 700 "$(dirname "$undo")"
if [ -f "$undo" ]; then
  echo "undo file $undo exists: keeping its Fn value, adding any new Wispr Flow step to it"
else
  fn_before=$(defaults read com.apple.HIToolbox AppleFnUsageType 2>/dev/null || echo unset)
  {
    echo "#!/bin/sh"
    echo "# Puts Wispr Flow back the way replace-wispr.sh found it on $(date +%F)."
    if [ "$fn_before" = unset ]; then echo "defaults delete com.apple.HIToolbox AppleFnUsageType 2>/dev/null || true"
    else echo "defaults write com.apple.HIToolbox AppleFnUsageType -int $fn_before"; fi
  } > "$undo"
  chmod 700 "$undo"
fi
record() { grep -qxF "$1" "$undo" || printf '%s\n' "$1" >> "$undo"; }

if [ "$fn_only" = 0 ] && pgrep -xq "Wispr Flow"; then
  osascript -e 'tell application "Wispr Flow" to quit' 2>/dev/null || pkill -x "Wispr Flow" || true
  echo "quit Wispr Flow"
fi
# Login item (System Settings > General > Login Items) and any launch agent it installed.
if [ "$fn_only" = 0 ] && osascript -e 'tell application "System Events" to get the name of every login item' 2>/dev/null | grep -q "Wispr Flow"; then
  wispr_path=$(osascript -e 'tell application "System Events" to get path of login item "Wispr Flow"' 2>/dev/null || echo "/Applications/Wispr Flow.app")
  osascript -e 'tell application "System Events" to delete login item "Wispr Flow"' && echo "removed the Wispr Flow login item"
  record "osascript -e 'tell application \"System Events\" to make login item at end with properties {path:\"$wispr_path\", hidden:false}'"
fi
for plist in "$HOME"/Library/LaunchAgents/*ispr*.plist; do
  [ -f "$plist" ] && [ "$fn_only" = 0 ] || continue
  launchctl bootout "gui/$(id -u)" "$plist" 2>/dev/null || true
  mv "$plist" "$plist.disabled" && echo "disabled $plist"
  record "mv '$plist.disabled' '$plist' && launchctl bootstrap gui/\$(id -u) '$plist'"
done
# The Globe/Fn key alone does nothing (default is the emoji picker or input-source switch). Fn+Space is Voice Use's.
defaults write com.apple.HIToolbox AppleFnUsageType -int 0
echo "Fn key alone: do nothing. Undo with $undo"
