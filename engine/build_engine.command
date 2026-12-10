#!/bin/zsh
# Builds the on-device Idol engine for iPhone:
#   MLX + mlx-c (static, iOS arm64, Metal)  +  mlx-serve's engine as libmlxserve.a (Idol plugin included)
# Outputs land in ~/Developer/idolar-engine/out, the log in ~/Documents/IdolAR/engine/logs/.
# Safe to re-run: every stage skips itself when its output already exists.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
LOGDIR="$HERE/logs"; mkdir -p "$LOGDIR"
LOG="$LOGDIR/build_engine.log"
STATUS="$LOGDIR/build_engine.status"
exec > >(tee "$LOG") 2>&1
echo "running" > "$STATUS"
trap 'echo "failed at line $LINENO" > "$STATUS"' ERR
set -e
caffeinate -dimsu -w $$ &

MLXSERVE_COMMIT=7d20315d643e38a030dd3917e994fd018f710091
WORK="$HOME/Developer/idolar-engine"
SRC="$WORK/mlx-serve"
OUT="$WORK/out"
STAGE="$WORK/mlx-ios"
mkdir -p "$WORK" "$OUT/lib"
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"

step() { echo; echo "=== $(date '+%H:%M:%S') $* ==="; }

step "toolchain"
xcode-select -p
IOS_SDK="$(xcrun --sdk iphoneos --show-sdk-path)"; echo "iOS SDK: $IOS_SDK ($(xcrun --sdk iphoneos --show-sdk-version))"
if ! xcrun -sdk iphoneos metal --version >/dev/null 2>&1; then
  echo "Metal toolchain missing; downloading it (one time)"
  xcodebuild -downloadComponent MetalToolchain
fi
xcrun -sdk iphoneos metal --version | head -1
if ! command -v cmake >/dev/null 2>&1; then
  command -v uv >/dev/null 2>&1 || curl -LsSf https://astral.sh/uv/install.sh | sh
  uv tool install cmake
fi
cmake --version | head -1
NCPU="$(sysctl -n hw.ncpu)"

step "source (mlx-serve @ ${MLXSERVE_COMMIT:0:12})"
if [ ! -d "$SRC/.git" ]; then
  git clone https://github.com/ddalcu/mlx-serve "$SRC"
fi
cd "$SRC"
if [ "$(git rev-parse HEAD)" != "$MLXSERVE_COMMIT" ]; then
  git fetch --depth 1 origin "$MLXSERVE_COMMIT" 2>/dev/null || git fetch origin
  git checkout -f "$MLXSERVE_COMMIT"
fi
git submodule update --init --depth 1 lib/mlx-src lib/mlxc-src lib/ds4
# IdolAR's two-line fix to the iOS build graph (idempotent).
git checkout -- build/ios.zig build/config.zig src/plugins/idol/idol.zig src/ios_lib.zig
git apply "$HERE/mlx-serve-ios.patch"
# mlx-serve's own MLX patches, as scripts/build-mlx.sh applies them.
while read -r dir patch; do
  case "$dir" in ''|\#*) continue ;; esac
  files=$(git -C "$dir" apply --numstat -p1 "$SRC/$patch" | cut -f3)
  git -C "$dir" checkout -- $=files
  git -C "$dir" apply -p1 "$SRC/$patch"
done < scripts/build-mlx-patches.txt

step "MLX for iOS (static + metallib) — the slow part"
if [ ! -f "$STAGE/lib/libmlx.a" ] || [ ! -f "$STAGE/lib/mlx.metallib" ]; then
  cmake -S lib/mlx-src -B "$WORK/build/mlx" \
    -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=iphoneos -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=26.2 -DCMAKE_BUILD_TYPE=Release \
    -DBUILD_SHARED_LIBS=OFF -DMLX_BUILD_TESTS=OFF -DMLX_BUILD_EXAMPLES=OFF -DMLX_BUILD_BENCHMARKS=OFF \
    -DMLX_BUILD_PYTHON_BINDINGS=OFF -DMLX_BUILD_GGUF=OFF -DMLX_USE_CCACHE=OFF \
    -DCMAKE_INSTALL_PREFIX="$STAGE"
  cmake --build "$WORK/build/mlx" -j "$NCPU"
  cmake --install "$WORK/build/mlx"
fi
ls -la "$STAGE/lib"

step "mlx-c for iOS (static)"
if [ ! -f "$STAGE/lib/libmlxc.a" ]; then
  find "$STAGE" -name "*.cmake" | head
  rm -rf "$WORK/build/mlxc"
  cmake -S lib/mlxc-src -B "$WORK/build/mlxc" \
    -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=iphoneos -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=26.2 -DCMAKE_BUILD_TYPE=Release \
    -DBUILD_SHARED_LIBS=OFF -DMLX_C_USE_SYSTEM_MLX=ON -DMLX_C_BUILD_EXAMPLES=OFF \
    -DCMAKE_PREFIX_PATH="$STAGE" -DCMAKE_FIND_ROOT_PATH="$STAGE" \
    -DMLX_DIR="$(dirname "$(find "$STAGE" -name 'MLXConfig.cmake' | head -1)")" \
    -DCMAKE_INSTALL_PREFIX="$STAGE"
  cmake --build "$WORK/build/mlxc" -j "$NCPU"
  cmake --install "$WORK/build/mlxc"
fi

step "Zig toolchain"
bash scripts/fetch-zig.sh
ZIG="$SRC/.zig-toolchain/zig"; "$ZIG" version

step "mlx-serve engine for iOS (libmlxserve.a, Idol plugin included)"
"$ZIG" build ios-lib -Didolar-ios-only=true -Dios-include="$STAGE/include" --summary failures

step "collect"
cp -f zig-out/ios/iphoneos/lib/libmlxserve.a "$OUT/lib/"
cp -f "$STAGE/lib/libmlx.a" "$STAGE/lib/libmlxc.a" "$OUT/lib/"
cp -f "$STAGE/lib/mlx.metallib" "$OUT/"
# any extra static deps MLX installed (fmt, gguf…)
for a in "$STAGE"/lib/*.a; do cp -f "$a" "$OUT/lib/"; done
ls -la "$OUT" "$OUT/lib"
nm -gU "$OUT/lib/libmlxserve.a" 2>/dev/null | grep -c " T " || true
nm -gU "$OUT/lib/libmlxserve.a" 2>/dev/null | grep mlxserve_ || true
echo "ok" > "$STATUS"
step "done — rebuilding and installing the app"
exec "$HERE/install_app.command"
