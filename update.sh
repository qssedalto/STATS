#!/bin/sh
set -eu
new_app="$1"
app="$HOME/Applications/KeyCat Stats.app"
label=com.local.keycatstats.clipboard
domain="gui/$(id -u)"
codesign --verify --strict "$new_app"
test -d "$app"
stage="$(mktemp -d "$HOME/Applications/.keycat-stats-update.XXXXXX")"
trap 'if [ -d "$stage/previous.app" ] && [ ! -d "$app" ]; then mv "$stage/previous.app" "$app"; fi' EXIT
ditto "$new_app" "$stage/next.app"
codesign --verify --strict "$stage/next.app"
if launchctl print "$domain/$label" >/dev/null 2>&1; then
    launchctl bootout "$domain/$label"
fi
mv "$app" "$stage/previous.app"
mv "$stage/next.app" "$app"
codesign --verify --strict "$app"
sh "$(dirname "$0")/install-clipboard.sh" "$app"
printf 'Previous app: %s\n' "$stage/previous.app"
