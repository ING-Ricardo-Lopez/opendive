#!/bin/bash
# Build build/OpenDive.app.
#   scripts/build.sh          build + sign
#   scripts/build.sh --run    also (re)launch
#
# Signs with a stable Apple Development identity: macOS ties the Accessibility and
# Screen Recording grants to the signature, and ad-hoc signatures change on every build.
set -euo pipefail
cd "$(dirname "$0")/.."
BUNDLE_ID="${OPENDIVE_BUNDLE_ID:-io.opendive.agent}"
# Use fingerprints to disambiguate renewed certificates with the same name.
# Only retry another certificate for the same identity, never another team.
IDENTITIES="${OPENDIVE_SIGN_IDENTITY:-$(security find-identity -v -p codesigning |
  awk -F'"' '/Apple Development/ {if (!name) name=$2; if ($2==name) {split($1,a," "); print a[2]}}')}"
IDENTITIES="${IDENTITIES:--}"

# Fail loudly: never package a stale binary left over from an earlier successful build.
if ! LOG=$(swift build -c release --product OpenDive 2>&1); then
  echo "$LOG" | grep -E 'error' >&2 || echo "$LOG" >&2
  echo "build failed" >&2; exit 1
fi
echo "$LOG" | grep -E 'warning: unre' || true
BIN=$(swift build -c release --product OpenDive --show-bin-path)/OpenDive
[ -x "$BIN" ] || { echo "build failed: no binary" >&2; exit 1; }
GIT_REV=$(git rev-parse --short HEAD 2>/dev/null || echo unknown)
git diff --quiet HEAD 2>/dev/null || GIT_REV="$GIT_REV-dirty"

APP=build/OpenDive.app; C=$APP/Contents
[ "${1:-}" = "--run" ] && { pkill -x OpenDive 2>/dev/null || true; sleep 0.5; }
rm -rf "$APP"; mkdir -p "$C/MacOS" "$C/Resources"
cp "$BIN" "$C/MacOS/OpenDive"
cp Resources/OpenDiveMark.png Resources/OpenDiveIcon.png "$C/Resources/"
cp -R Resources/Onboarding "$C/Resources/"
if [ ! -f build/OpenDive.icns ] || [ Resources/OpenDiveIcon.png -nt build/OpenDive.icns ]; then
  rm -rf build/icon.iconset; mkdir -p build/icon.iconset
  for s in 16 32 128 256 512; do
    sips -z $s $s Resources/OpenDiveIcon.png --out build/icon.iconset/icon_${s}x${s}.png >/dev/null
    sips -z $((s*2)) $((s*2)) Resources/OpenDiveIcon.png --out build/icon.iconset/icon_${s}x${s}@2x.png >/dev/null
  done
  iconutil --convert icns --output build/OpenDive.icns build/icon.iconset
fi
cp LICENSE THIRD_PARTY_NOTICES.md "$C/Resources/"
cp build/OpenDive.icns "$C/Resources/OpenDive.icns"
cat > "$C/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleExecutable</key><string>OpenDive</string>
  <key>CFBundleName</key><string>OpenDive</string>
  <key>CFBundleIconFile</key><string>OpenDive.icns</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${OPENDIVE_VERSION:-0.1.0}</string>
  <key>CFBundleVersion</key><string>$(date +%Y%m%d%H%M)</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>OpenDive listens while you talk to it.</string>
  <key>NSScreenCaptureUsageDescription</key><string>OpenDive looks at your screen to operate your Mac for you.</string>
  <key>CFBundleURLTypes</key><array><dict>
    <key>CFBundleURLName</key><string>$BUNDLE_ID</string>
    <key>CFBundleURLSchemes</key><array><string>opendive</string></array>
  </dict></array>
</dict></plist>
PLIST
SIGNED=false
while IFS= read -r IDENTITY; do
  if LOG=$( { codesign --force --sign "$IDENTITY" --timestamp=none --identifier "$BUNDLE_ID" "$APP" &&
               codesign --verify --strict "$APP"; } 2>&1); then
    SIGNED=true
    break
  fi
  echo "$LOG" >&2
  [[ "$LOG" == *CSSMERR_TP_CERT_REVOKED* ]] || exit 1
done <<< "$IDENTITIES"
$SIGNED || exit 1
LSREG=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
$LSREG -f "$APP"
if [ "$IDENTITY" = "-" ]; then
  echo "Built $APP (ad-hoc signature, permissions may reset after rebuilding)"
else
  SIGNER=$(codesign -dv --verbose=2 "$APP" 2>&1 | awk -F= '/^Authority=/ && !found {print $2; found=1}')
  echo "Built $APP (signed: ${SIGNER:-$IDENTITY})"
fi
[ "${1:-}" = "--run" ] && open "$APP"
true
