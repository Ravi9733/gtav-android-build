#!/bin/bash
# Cross-compile the game (libmain.so) for Android arm64-v8a against the Android SDK install
# (tools/android/build_sdk.sh). Usage: tools/android/build_game.sh [configure|build|all]
# GAME_DLL=1: the public shell with no game code (-DGTAV_GAME_DLL=ON, build/android-dll), the input
# of RELEASE=1 build_apk.sh.
set -e
source ~/android-tools/env.sh
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
BUILD=$ROOT/build/android
GAME_DLL_FLAG=()
if [ "${GAME_DLL:-0}" = 1 ]; then
  BUILD=$ROOT/build/android-dll
  GAME_DLL_FLAG=(-DGTAV_GAME_DLL=ON)
fi
JOBS=${JOBS:-4}
step=${1:-all}
if [ "$step" = configure ] || [ "$step" = all ]; then
  cmake -S "$ROOT/gtav" -B "$BUILD" -G Ninja \
    -DCMAKE_TOOLCHAIN_FILE="$ANDROID_NDK_HOME/build/cmake/android.toolchain.cmake" \
    -DANDROID_ABI=arm64-v8a -DANDROID_PLATFORM=android-30 -DANDROID_STL=c++_shared \
    -DCMAKE_BUILD_TYPE=Release "${GAME_DLL_FLAG[@]}" \
    # libmain, libgtav_fast and libgtav_setup must also support 16 KiB Android pages.
    -DCMAKE_SHARED_LINKER_FLAGS="-Wl,-z,max-page-size=16384" \
    -DCMAKE_MODULE_LINKER_FLAGS="-Wl,-z,max-page-size=16384" \
    -DCMAKE_EXE_LINKER_FLAGS="-Wl,-z,max-page-size=16384" \
    -DCMAKE_FIND_ROOT_PATH="$ROOT/rexglue-sdk/out/install/android-arm64" \
    -Drexglue_DIR="$ROOT/rexglue-sdk/out/install/android-arm64/lib/cmake/rexglue" \
    -DSDL3_DIR="$ROOT/rexglue-sdk/out/install/android-arm64/lib/cmake/SDL3" \
    -DCMAKE_FIND_PACKAGE_NO_PACKAGE_REGISTRY=ON
fi
if [ "$step" = build ] || [ "$step" = all ]; then
  cmake --build "$BUILD" -j"$JOBS"
fi
