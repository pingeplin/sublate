#!/bin/bash
# Packs the built app into a signed disk image that opens on the app beside an Applications
# shortcut, ready to be dragged across. dmgbuild writes the window layout itself, so no
# Finder scripting is involved.
# With a notarytool keychain profile, the app and the image are notarized and stapled, so
# Gatekeeper accepts them even on a Mac that is offline at first launch. The stapled app is
# also zipped beside the image, as <name>.zip: the archive the app installs updates from.
#
# usage: package.sh <app> <dmg> <signing identity> [notary profile]
set -euo pipefail

DMGBUILD_VERSION=1.6.7

app="$1" dmg="$2" identity="$3" profile="${4:-}"
here="$(cd "$(dirname "$0")" && pwd)"
name="$(basename "$app" .app)"
work="$(mktemp -d)"
staged="$work/$name.app"
archive="${dmg%.dmg}.zip"
icon_name="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIconFile" "$app/Contents/Info.plist")"
icon="$staged/Contents/Resources/${icon_name%.icns}.icns"
trap 'rm -rf "$work"' EXIT

notarize() {
    xcrun notarytool submit "$1" --keychain-profile "$profile" --wait
}

mkdir -p "$(dirname "$dmg")"
ditto "$app" "$staged"

rm -f "$archive"
if [[ -n "$profile" ]]; then
    ditto -c -k --keepParent "$staged" "$work/app.zip"
    notarize "$work/app.zip"
    xcrun stapler staple "$staged"
    ditto -c -k --keepParent "$staged" "$archive"
fi

rm -f "$dmg"
uvx --from "dmgbuild==$DMGBUILD_VERSION" dmgbuild \
    -s "$here/dmg.settings.py" -D app="$staged" -D background="$here/dmg/background.png" \
    -D icon="$icon" \
    "$name" "$dmg"
codesign --timestamp --sign "$identity" "$dmg"

if [[ -n "$profile" ]]; then
    notarize "$dmg"
    xcrun stapler staple "$dmg"
    spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"
fi
echo "Packaged $dmg"
if [[ -n "$profile" ]]; then
    echo "Packaged $archive"
fi
