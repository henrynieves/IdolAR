#!/bin/zsh
# Compile-and-link check of the IdolAR app for iPhone, without signing.
HERE="$(cd "$(dirname "$0")" && pwd)"
LOGDIR="$HERE/logs"; mkdir -p "$LOGDIR"
LOG="$LOGDIR/build_app.log"; STATUS="$LOGDIR/build_app.status"
echo running > "$STATUS"
cd "$HERE/../app"
xcodebuild -project IdolAR.xcodeproj -target IdolAR -configuration Debug -sdk iphoneos -arch arm64 \
  CODE_SIGNING_ALLOWED=NO build > "$LOG" 2>&1
code=$?
grep -E "error:|Undefined symbol|ld: |BUILD (SUCCEEDED|FAILED)" "$LOG" | sort -u | head -80 > "$LOGDIR/build_app.errors"
if [ $code -eq 0 ]; then echo ok > "$STATUS"; else echo "failed $code" > "$STATUS"; fi
cat "$LOGDIR/build_app.errors"
