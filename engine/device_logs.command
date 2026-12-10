#!/bin/zsh
# Pull IdolAR crash / jetsam reports off the iPhone, then relaunch the app with its console captured for 10 minutes.
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$HERE/logs/device"; mkdir -p "$OUT"
exec > >(tee "$HERE/logs/device_logs.log") 2>&1
DEVICE=$(xcrun devicectl list devices 2>/dev/null | grep -i iphone | grep -E "available|connected" | grep -oE "[0-9A-F]{8}-[0-9A-F]{16}|[0-9A-F]{8}-([0-9A-F]{4}-){3}[0-9A-F]{12}" | head -1)
echo "device: $DEVICE"
rm -rf "$OUT/crashes"; mkdir -p "$OUT/crashes"
xcrun devicectl device copy from --device "$DEVICE" --domain-type systemCrashLogs --source / --destination "$OUT/crashes" 2>&1 | tail -3
echo "--- recent reports:"
ls -t "$OUT/crashes" | grep -iE "idolar|jetsam|ExcResource" | head -20
echo "console-start" > "$HERE/logs/device_console.status"
xcrun devicectl device process launch --device "$DEVICE" --terminate-existing --console com.henrynieves.IdolAR > "$OUT/console.log" 2>&1 &
PID=$!
sleep 600
kill $PID 2>/dev/null
echo "console-done" > "$HERE/logs/device_console.status"
