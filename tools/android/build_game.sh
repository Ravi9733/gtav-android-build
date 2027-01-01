#!/bin/bash
# Cross-compile the game (libmain.so) for Android arm64-v8a against the Android SDK install
# (tools/android/build_sdk.sh). Usage: tools/android/build_game.sh [configure|build|all]
set -e
source ~/android-tools/env.sh
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
# Keep the release/game-DLL build separate from the regular shell build.
# build_apk.sh RELEASE=1 packages libmain.so/libgtav_fast.so and reads the
# generated interface from build/android-dll, so the producer must use that
# exact directory whenever GAME_DLL=1.
if [ "${GAME_DLL:-0}" = 1 ]; then
  BUILD=$ROOT/build/android-dll
else
  BUILD=$ROOT/build/android
fi
PLUME=$ROOT/thirdparty/plume
# Plume is an upstream pinned dependency, not a submodule in this fork.
# The Android game CMake unconditionally adds thirdparty/plume, so prepare
# the exact tested source revision and its recursive dependencies before configure.
if [ ! -f "$PLUME/CMakeLists.txt" ] || ! git -C "$PLUME" rev-parse --verify HEAD >/dev/null 2>&1; then
  rm -rf "$PLUME"
  mkdir -p "$(dirname "$PLUME")"
  git clone --no-checkout https://github.com/renderbag/plume.git "$PLUME"
fi
git -C "$PLUME" fetch --depth 1 origin 0ce184b19270e49236afbb74052a6b267494b86b
git -C "$PLUME" checkout --detach FETCH_HEAD
git -C "$PLUME" submodule update --init --recursive --depth 1
if git -C "$PLUME" apply --check "$ROOT/plume-gtav.patch" >/dev/null 2>&1; then
  git -C "$PLUME" apply "$ROOT/plume-gtav.patch"
elif ! git -C "$PLUME" apply --reverse --check "$ROOT/plume-gtav.patch" >/dev/null 2>&1; then
  echo "Plume source does not match plume-gtav.patch; refusing to build an unpatched renderer"
  exit 1
fi
JOBS=${JOBS:-4}
step=${1:-all}
if [ "$step" = configure ] || [ "$step" = all ]; then
  cmake -S "$ROOT/gtav" -B "$BUILD" -G Ninja \
    -DCMAKE_TOOLCHAIN_FILE="$ANDROID_NDK_HOME/build/cmake/android.toolchain.cmake" \
    -DANDROID_ABI=arm64-v8a -DANDROID_PLATFORM=android-30 -DANDROID_STL=c++_shared \
    -DCMAKE_BUILD_TYPE=Release \
    -DGTAV_GAME_DLL=ON \
    -DCMAKE_FIND_ROOT_PATH="$ROOT/rexglue-sdk/out/install/android-arm64" \
    -Drexglue_DIR="$ROOT/rexglue-sdk/out/install/android-arm64/lib/cmake/rexglue" \
    -DSDL3_DIR="$ROOT/rexglue-sdk/out/install/android-arm64/lib/cmake/SDL3" \
    -DCMAKE_FIND_PACKAGE_NO_PACKAGE_REGISTRY=ON
fi
if [ "$step" = build ] || [ "$step" = all ]; then
  cmake --build "$BUILD" -j"$JOBS"
fi
