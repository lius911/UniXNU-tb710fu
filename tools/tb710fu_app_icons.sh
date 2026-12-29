#!/bin/bash
# TB710FU macOS 27. Run in the desktop user's session, without sudo.
# The only persistent change is made by the user in Spotlight > Search Privacy.
set -eu
set -o pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

fail() { printf '%s\n' "$*" >&2; exit 1; }
usage() { fail "Usage: bash $0 prepare|refresh <bundle-id>"; }
[[ $# == 2 ]] || usage
mode=$1
bid=$2
case "$mode" in prepare|refresh) ;; *) usage ;; esac
[[ "$bid" =~ ^[A-Za-z0-9.-]+$ ]] || usage

# Resolve the pair on disk even when Spotlight no longer returns the inner app.
# Never infer an app's identity from a localized display name or a saved inode.
shopt -s nullglob
matches=()
for app in /Applications/*.app; do
    [[ -d "$app" && ! -L "$app" && -L "$app/WrappedBundle" ]] || continue
    [[ -d "$app/Wrapper" && ! -L "$app/Wrapper" ]] || continue
    candidates=("$app"/Wrapper/*.app)
    [[ ${#candidates[@]} == 1 ]] || continue
    part=${candidates[0]}
    [[ -d "$part" && ! -L "$part" && "$part" -ef "$app/WrappedBundle" ]] || continue
    [[ $(plutil -extract CFBundleIdentifier raw "$part/Info.plist" 2>/dev/null) == "$bid" ]] || continue
    [[ $(plutil -extract DTPlatformName raw "$part/Info.plist" 2>/dev/null) == iphoneos ]] || continue
    matches+=("$part")
done
[[ ${#matches[@]} == 1 ]] || fail "Expected one installed iOS wrapper for $bid (found ${#matches[@]})."
inner=${matches[0]}
folder=${inner%/*}
outer=${folder%/*}

# -ef also handles /System/Volumes/Data/Applications aliases. Count the two
# objects independently. Do not include unrelated installations in the repair.
counts=$(mdfind -0 "kMDItemCFBundleIdentifier == \"$bid\"" | (
    top=0 nested=0 other=0
    while IFS= read -r -d '' hit; do
        if [[ "$hit" -ef "$outer" ]]; then top=1
        elif [[ "$hit" -ef "$inner" ]]; then nested=1
        else other=$((other + 1))
        fi
    done
    printf '%s %s %s' "$top" "$nested" "$other"
))
read -r top nested other <<< "$counts"
[[ $top == 1 && $other == 0 ]] || fail "Cannot isolate this pair in Spotlight."
if [[ $mode == prepare ]]; then
    [[ $nested == 1 ]] || fail "The nested app is not in Spotlight. Nothing to exclude."
    printf 'Drag only the selected Wrapper folder into Spotlight > Search Privacy and click Done.\n'
    open 'x-apple.systempreferences:com.apple.Spotlight-Settings.extension'
    open -R "$folder"
    exit 0
fi

# This build caches the Apps view in Siri AI. Request a normal quit only
# when explicitly asked, then reopen the service and the Apps panel.
[[ $nested == 0 ]] || fail "The nested app is still indexed. Check Search Privacy first."
osascript -l JavaScript <<'JXA'
ObjC.import("AppKit")
function run() {
    const apps = $.NSRunningApplication.runningApplicationsWithBundleIdentifier("com.apple.campo")
    if (Number(apps.count) === 0) return
    const app = apps.firstObject
    if (Number(apps.count) !== 1 || app.active ||
        ObjC.unwrap(app.bundleURL.lastPathComponent) !== "Siri AI.app")
        throw Error("Close the Apps panel and finish using Siri before refreshing.")
    if (!app.terminate) throw Error("The Apps service declined the quit request.")
    for (let i = 0; i < 30 && !app.terminated; i++) delay(0.1)
}
JXA
open -g -b com.apple.campo
open /System/Applications/Apps.app
printf 'Search for the app and verify Show in Finder selects the outer app in Applications.\n'
