#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tag=${1:?expected vX.Y.Z or vX.Y.Z-beta.N}
[[ "$tag" =~ ^v([0-9]+\.[0-9]+\.[0-9]+)(-beta\.[0-9]+)?$ ]] || exit 2
export OPENDIVE_VERSION="${BASH_REMATCH[1]}"
[[ $(uname -m) == arm64 ]] || exit 2
git diff --quiet HEAD
app=build/OpenDive.app
out=build/release
name="OpenDive-${tag#v}-arm64"
rm -rf "$out"
mkdir -p "$out"
OPENDIVE_SIGN_IDENTITY=- scripts/build.sh
lipo "$app/Contents/MacOS/OpenDive" -verify_arch arm64
test -s "$app/Contents/Resources/LICENSE"
test -s "$app/Contents/Resources/THIRD_PARTY_NOTICES.md"
if find "$app" -name '.env*' -o -name '*.p12' | grep -q .; then exit 1; fi
if [[ ${OPENDIVE_NOTARIZE:-0} == 1 ]]; then
  scripts/notarize.sh "$app"
else
  name="$name-unnotarized"
fi
codesign --verify --strict --deep "$app"
ditto -c -k --keepParent "$app" "$out/$name.zip"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
ditto -x -k "$out/$name.zip" "$work"
codesign --verify --strict --deep "$work/OpenDive.app"
ln -s /Applications "$work/Applications"
hdiutil create -quiet -volname OpenDive -srcfolder "$work" -format UDZO "$out/$name.dmg"
if [[ ${OPENDIVE_NOTARIZE:-0} == 1 ]]; then scripts/notarize.sh "$out/$name.dmg"; fi
hdiutil verify "$out/$name.dmg"
cd "$out"
shasum -a 256 *.zip *.dmg > SHA256SUMS.txt
shasum -a 256 -c SHA256SUMS.txt
