#!/bin/bash
# Builds an .ipa of OpenMotion.
#
#   scripts/build-ipa.sh             signed IPA for your own devices (needs your Team ID in Config/Local.xcconfig)
#   scripts/build-ipa.sh --unsigned  unsigned IPA, for sideloading tools that re-sign it (AltStore, SideStore, Sideloadly)
#
# Output: dist/OpenMotion.ipa
set -euo pipefail
cd "$(dirname "$0")/.."

MODE=signed
[ "${1:-}" = "--unsigned" ] && MODE=unsigned

command -v xcodegen >/dev/null || { echo "Install XcodeGen first: brew install xcodegen"; exit 1; }
xcodegen generate

ARCHIVE=build/OpenMotion.xcarchive
OUT=dist
rm -rf "$ARCHIVE" "$OUT/Payload" "$OUT/OpenMotion.ipa"
mkdir -p "$OUT"

if [ "$MODE" = unsigned ]; then
  xcodebuild archive -project OsmoAIDirector.xcodeproj -scheme OsmoAIDirector \
    -destination 'generic/platform=iOS' -archivePath "$ARCHIVE" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" | tail -5
  mkdir -p "$OUT/Payload"
  cp -R "$ARCHIVE/Products/Applications/"*.app "$OUT/Payload/"
  (cd "$OUT" && zip -qry OpenMotion.ipa Payload) && rm -rf "$OUT/Payload"
else
  TEAM=$(sed -n 's/^DEVELOPMENT_TEAM[[:space:]]*=[[:space:]]*\([A-Z0-9]\{10\}\).*/\1/p' Config/Local.xcconfig 2>/dev/null | tail -1)
  [ -n "$TEAM" ] || { echo "Set DEVELOPMENT_TEAM in Config/Local.xcconfig (copy Config/Local.xcconfig.example)"; exit 1; }
  cat > build/ExportOptions.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>debugging</string>
  <key>teamID</key><string>$TEAM</string>
  <key>signingStyle</key><string>automatic</string>
  <key>stripSwiftSymbols</key><true/>
  <key>thinning</key><string>&lt;none&gt;</string>
</dict></plist>
PLIST
  xcodebuild archive -project OsmoAIDirector.xcodeproj -scheme OsmoAIDirector \
    -destination 'generic/platform=iOS' -archivePath "$ARCHIVE" -allowProvisioningUpdates | tail -5
  xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$OUT" \
    -exportOptionsPlist build/ExportOptions.plist -allowProvisioningUpdates | tail -5
  # xcodebuild names the file after the target; use one stable name.
  mv "$OUT"/*.ipa "$OUT/OpenMotion.ipa" 2>/dev/null || true
fi

ls -la "$OUT/OpenMotion.ipa"
