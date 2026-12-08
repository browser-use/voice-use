#!/bin/sh
# Daily vocabulary refresh: runs build.mjs (mines this Mac's Wispr Flow, Claude Code and Codex history).
#   sh vocab/refresh.sh               run it once now (what launchd runs at 09:00)
#   sh vocab/refresh.sh --install     opt in: a launchd agent runs it every day at 09:00, log in ~/Library/Logs/Voice Use/vocab.log
#   sh vocab/refresh.sh --uninstall   remove that agent
# The agent points at this checkout: move or delete the repo and it stops working (run --install again).
set -e
dir=$(cd "$(dirname "$0")" && pwd)
label="com.browser-use.voice-use.vocab"
plist="$HOME/Library/LaunchAgents/$label.plist"
log="$HOME/Library/Logs/Voice Use/vocab.log"

case "$1" in
  --install)
    node=$(command -v node) || { echo "node not found (need node >= 22)"; exit 1; }
    # launchd starts with a bare PATH: give it the folder node lives in now.
    path="$(dirname "$node"):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
    mkdir -p "$HOME/Library/LaunchAgents" "$(dirname "$log")"
    sed -e "s|@SCRIPT@|$dir/refresh.sh|" -e "s|@LOG@|$log|" -e "s|@PATH@|$path|" "$dir/refresh.plist.template" > "$plist"
    launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
    # bootout returns before the old job is gone; bootstrap fails (error 5) until it is.
    for i in 1 2 3 4 5 6 7 8 9 10; do
      launchctl bootstrap "gui/$(id -u)" "$plist" 2>/dev/null && break
      [ "$i" = 10 ] && { echo "launchctl bootstrap failed; it loads at next login, or run --install again"; exit 1; }
      sleep 1
    done
    echo "daily refresh at 09:00 installed ($plist), log: $log"
    ;;
  --uninstall)
    launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
    rm -f "$plist"
    echo "daily refresh removed"
    ;;
  "")
    echo "== $(date '+%F %T')"
    exec node "$dir/build.mjs"
    ;;
  *) echo "usage: sh vocab/refresh.sh [--install | --uninstall]"; exit 2 ;;
esac
