#!/bin/sh
# Show a macOS notification as aVi: notify.sh <path of aVi.app> <message>
# macOS refuses notifications from an app under /tmp. The app is made the first time, and again when what it is made from changes.
set -eu
app=$1 message=$2
scripts=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
icon=$scripts/../assets/notifier-icon.icns
plist=$app/Contents/Info.plist

if [ ! -e "$plist" ] || [ "$icon" -nt "$plist" ] || [ "$scripts/notifier.applescript" -nt "$plist" ] ||
  [ "$scripts/notify.sh" -nt "$plist" ]; then
  build=$(mktemp -d)
  trap 'rm -rf "$build"' EXIT
  new=$build/aVi.app
  osacompile -o "$new" "$scripts/notifier.applescript"
  cp "$icon" "$new/Contents/Resources/applet.icns"
  # The stock icon in here would win over the .icns.
  rm -f "$new/Contents/Resources/Assets.car"
  plutil -remove CFBundleIconName "$new/Contents/Info.plist" || true
  plutil -replace CFBundleIdentifier -string avi.notifications "$new/Contents/Info.plist"
  plutil -replace LSUIElement -bool true "$new/Contents/Info.plist" # no Dock icon
  codesign --force --sign - "$new"
  rm -rf "$app"
  mv "$new" "$app"
fi

# Under tmux the environment names the terminal tmux was first started from;
# the one to go back to is where it was last used.
terminal=${__CFBundleIdentifier:-}
if [ -n "${TMUX:-}" ]; then
  client=$(tmux list-clients -t "${TMUX_PANE:-}" -F '#{client_activity} #{client_pid}' | sort -rn | sed -n '1s/.* //p')
  terminal=$(ps eww -o command= -p "$client" | tr ' ' '\n' | sed -n 's/^__CFBundleIdentifier=//p' | tail -1)
fi
printf %s "$terminal" > "$(dirname -- "$app")/notifier-terminal"
open -n -g --env "AVI_NOTIFY=$message" "$app"
