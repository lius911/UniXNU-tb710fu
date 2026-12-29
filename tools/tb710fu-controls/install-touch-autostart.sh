#!/bin/bash
# Restore desktop login for the existing per-user app without reinstalling it.
# Run as the signed-in user, never from the boot image or as a system agent.
set -euo pipefail
uid="$(id -u)"
[[ "$uid" -ge 500 && "$uid" = "$(stat -f %u /dev/console)" ]]
app="$HOME/Applications/OPDTouchControl.app"
exe="$app/Contents/MacOS/OPDTouchControl"
label=org.unixnu.opd-touch-ui
template="$(dirname "$0")/../tb710fu-touch-suite/OPDTouchControl/$label.plist"
agents="$HOME/Library/LaunchAgents"
target="$agents/$label.plist"

[[ -x "$exe" && "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" = org.unixnu.OPDTouchControl ]]
codesign --verify --deep --strict "$app"
if [[ -e "/Library/LaunchAgents/$label.plist" ]]; then
    echo "System agent already owns $label" >&2
    exit 1
fi
if [[ -e "$target" ]]; then
    if [[ "$(plutil -extract Label raw "$target")" = "$label" &&
          "$(plutil -extract ProgramArguments.0 raw "$target")" = "$exe" ]]; then
        echo "Existing user agent retained. Check its state after login."
        exit 0
    fi
    echo "A different user agent already occupies $target" >&2
    exit 1
fi
if launchctl print "gui/$uid/$label" >/dev/null 2>&1; then
    echo "A loaded agent already owns $label. Check its source before installing." >&2
    exit 1
fi

# The app may already be open manually. Let the next Aqua login start it once.
mkdir -p "$agents"
staged="$(mktemp "$agents/.$label.XXXXXXXX")"
trap 'rm -f "$staged"' EXIT
cp "$template" "$staged"
plutil -replace ProgramArguments.0 -string "$exe" "$staged"
plutil -replace LimitLoadToSessionType -string Aqua "$staged"
plutil -lint "$staged"
chmod 644 "$staged"
ln "$staged" "$target"
echo "User agent installed for the next desktop login. Current session unchanged."
