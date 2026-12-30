#!/bin/sh
set -eu
app="$1"
label=com.local.keycatstats.clipboard
domain="gui/$(id -u)"
job="$HOME/Library/LaunchAgents/$label.plist"
logs="$HOME/Library/Logs/KeyCatStats"
spool="$HOME/Library/Application Support/KeyCat Stats/Clipboard"
test -x "$app/Contents/MacOS/ClipboardAgent"
mkdir -p "$HOME/Library/LaunchAgents"
mkdir -p -m 700 "$spool" "$logs"
if launchctl print "$domain/$label" >/dev/null 2>&1; then
    launchctl bootout "$domain/$label"
fi
umask 077
/opt/homebrew/bin/python3 - "$job" "$app" "$spool" "$logs" "$label" <<'PY'
import os
import plistlib
import sys
import tempfile
from pathlib import Path
job, app, spool, logs = map(Path, sys.argv[1:5])
arguments = [str(app / "Contents/MacOS/ClipboardAgent"), "watch", str(spool)]
if original := os.environ.get("KEYCAT_CLIPBOARD_ORIGINALS"):
    arguments.append(original)
fd, stage = tempfile.mkstemp(dir=job.parent, prefix=".clipboard-agent-")
with os.fdopen(fd, "wb") as out:
    plistlib.dump({
        "Label": sys.argv[5],
        "ProgramArguments": arguments,
        "RunAtLoad": True,
        "KeepAlive": True,
        "LimitLoadToSessionType": "Aqua",
        "ThrottleInterval": 10,
        "Umask": 63,
        "StandardOutPath": str(logs / "clipboard.log"),
        "StandardErrorPath": str(logs / "clipboard-errors.log"),
    }, out)
os.replace(stage, job)
PY
plutil -lint "$job"
launchctl enable "$domain/$label"
launchctl bootstrap "$domain" "$job"
