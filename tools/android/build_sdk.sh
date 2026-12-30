#!/bin/bash
# Cross-compile the ReXGlue SDK (runtime libraries) for Android arm64-v8a with the NDK.
# Usage: tools/android/build_sdk.sh [configure|build|install|all]   (default: all)
set -e
source ~/android-tools/env.sh
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
SDK=$ROOT/rexglue-sdk
# GitHub Actions checkout does not include the SDK because this project stores it as a local sibling.
# Fetch the exact SDK release expected by the v0.5.0 source, including its dependencies.
if [ ! -f "$SDK/CMakeLists.txt" ]; then
  rm -rf "$SDK"
  git clone --depth 1 --branch v0.10.0 https://github.com/rexglue/rexglue-sdk.git "$SDK"
fi
git -C "$SDK" submodule update --init --recursive --depth 1
# Android NDK libc++ does not yet expose C++20 clock_time_conversion/clock_cast.
# ReXGlue already ships a compatible fallback for Apple; enable the same fallback on Android.
python3 - "$SDK/include/rex/chrono/chrono.h" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
needle = "#ifdef __APPLE__"
replacement = "#if defined(__APPLE__) || defined(__ANDROID__)"
if needle not in s:
    raise SystemExit("Expected libc++ chrono fallback guard was not found; refusing unsafe patch")
p.write_text(s.replace(needle, replacement, 1))
PY
BUILD=$SDK/out/build/android-arm64
PREFIX=$SDK/out/install/android-arm64
JOBS=${JOBS:-4}
step=${1:-all}
if [ "$step" = configure ] || [ "$step" = all ]; then
  cmake -S "$SDK" -B "$BUILD" -G Ninja \
    -DCMAKE_TOOLCHAIN_FILE="$ANDROID_NDK_HOME/build/cmake/android.toolchain.cmake" \
    -DANDROID_ABI=arm64-v8a -DANDROID_PLATFORM=android-30 -DANDROID_STL=c++_shared \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_CXX_STANDARD=23 \
    -DCMAKE_C_FLAGS="-march=armv8.2-a+lse+rcpc+dotprod" -DCMAKE_CXX_FLAGS="-march=armv8.2-a+lse+rcpc+dotprod -fno-semantic-interposition" \
    -DCMAKE_SHARED_LINKER_FLAGS="-Wl,-Bsymbolic-functions" \
    -DCMAKE_INSTALL_PREFIX="$PREFIX" \
    -DREXGLUE_ENABLE_TRACY=OFF -DREXGLUE_BUILD_TESTS=OFF \
    -DSDL_X11=OFF -DSDL_WAYLAND=OFF
fi
if [ "$step" = build ] || [ "$step" = all ]; then
  cmake --build "$BUILD" -j"$JOBS"
fi
if [ "$step" = install ] || [ "$step" = all ]; then
  cmake --install "$BUILD"
  # The install registers its prefix in ~/.cmake/packages; a host configure must never find it.
  grep -l "android-arm64" ~/.cmake/packages/rexglue/* 2>/dev/null | xargs -r -I{} mv {} "$BUILD/registry-entry"
fi
