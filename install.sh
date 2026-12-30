#!/bin/sh
set -eu
source_app="$1"
app="$HOME/Applications/KeyCat Stats.app"
label=com.local.keycatstats.daily
agents="$HOME/Library/LaunchAgents"
logs="$HOME/Library/Logs/KeyCatStats"
domain="gui/$(id -u)"
job="$agents/$label.plist"

codesign --verify --strict "$source_app"
mkdir -p "$HOME/Applications" "$agents" "$logs"
if [ -e "$app" ] || [ -e "$job" ]; then
    echo "已有 KeyCat Stats 安装，停止以保留现有版本。" >&2
    exit 1
fi
ditto "$source_app" "$app"
codesign --verify --strict "$app"
/opt/homebrew/bin/python3 - "$job" "$app" "$logs" "$label" <<'PY'
import plistlib
import sys
from pathlib import Path
job, app, logs = map(Path, sys.argv[1:4])
with job.open("xb") as out:
    plistlib.dump({
        "Label": sys.argv[4],
        "ProgramArguments": ["/opt/homebrew/bin/python3",
                             str(app / "Contents/Resources/stats.py"),
                             "backup", "--completed-only"],
        "RunAtLoad": True,
        "StartInterval": 3600,
        "LimitLoadToSessionType": "Aqua",
        "Umask": 63,
        "StandardOutPath": str(logs / "backup.log"),
        "StandardErrorPath": str(logs / "backup-errors.log"),
    }, out)
PY
plutil -lint "$job"
launchctl enable "$domain/$label"
launchctl bootstrap "$domain" "$job"

sh "$(dirname "$0")/install-clipboard.sh" "$app"
