#!/bin/zsh
# Signed build + install + launch on the connected iPhone. Needs your Apple ID added in Xcode (Settings → Accounts).
HERE="$(cd "$(dirname "$0")" && pwd)"
LOGDIR="$HERE/logs"; mkdir -p "$LOGDIR"
LOG="$LOGDIR/install_app.log"; STATUS="$LOGDIR/install_app.status"
exec > >(tee "$LOG") 2>&1
echo running > "$STATUS"
cd "$HERE/../app"
TEAM="${TEAM:-$(security find-certificate -a -c "Apple Development" -p 2>/dev/null | openssl x509 -noout -subject 2>/dev/null | sed -n 's/.*OU *= *\([A-Z0-9]\{10\}\).*/\1/p' | head -1)}"
echo "team: ${TEAM:-<none>}"
if [ -z "$TEAM" ]; then echo "no signing team: add your Apple ID in Xcode → Settings → Accounts" ; echo "failed no-team" > "$STATUS"; exit 1; fi
DEVICE=$(xcrun devicectl list devices 2>/dev/null | grep -i iphone | grep -E "available|connected" | grep -oE "[0-9A-F]{8}-[0-9A-F]{16}|[0-9A-F]{8}-([0-9A-F]{4}-){3}[0-9A-F]{12}" | head -1)
echo "device: ${DEVICE:-<none>}"
xcrun devicectl list devices
set -e
xcodebuild -project IdolAR.xcodeproj -target IdolAR -configuration Debug -sdk iphoneos -arch arm64 \
  -allowProvisioningUpdates -allowProvisioningDeviceRegistration DEVELOPMENT_TEAM="$TEAM" CODE_SIGN_STYLE=Automatic build > "$LOGDIR/install_build.log" 2>&1 || true
grep -E "error:|warning: .*(sign|provision)|BUILD|^  \"" "$LOGDIR/install_build.log" | head -40
grep -q "BUILD SUCCEEDED" "$LOGDIR/install_build.log" || { echo "failed build" > "$STATUS"; exit 1; }
APP="$(pwd)/build/Debug-iphoneos/IdolAR.app"
[ -d "$APP" ] || { echo "no app built"; echo "failed build" > "$STATUS"; exit 1; }
[ -n "$DEVICE" ] || { echo "iPhone not found: plug it in and unlock it"; echo "failed no-device" > "$STATUS"; exit 1; }
xcrun devicectl device install app --device "$DEVICE" "$APP"
echo ok > "$STATUS"
# Relaunch with the app's console captured for 15 minutes (logs/device/console.log).
mkdir -p "$LOGDIR/device"
xcrun devicectl device process launch --device "$DEVICE" --terminate-existing --console com.henrynieves.IdolAR > "$LOGDIR/device/console.log" 2>&1 &
CPID=$!
sleep 900
kill $CPID 2>/dev/null
