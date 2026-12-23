#!/bin/bash
set -euo pipefail
item=$1
: "${DEVELOPER_ID:?Developer ID Application identity required}" "${NOTARY_PROFILE:?notarytool profile required}"
codesign --force --options runtime --timestamp --sign "$DEVELOPER_ID" "$item"
payload=$item
if [[ $item == *.app ]]; then
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  payload="$work/app.zip"
  ditto -c -k --keepParent "$item" "$payload"
fi
xcrun notarytool submit "$payload" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$item"
xcrun stapler validate "$item"
if [[ $item == *.app ]]; then spctl -a -t exec -vv "$item"; fi
