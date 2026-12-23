#!/bin/bash
# XenosRecomp for the phone (the on-device shader translation runs it, as on the desktop), cross-built
# with the NDK for aarch64-linux-android30, libc++ static, linked against the phone's
# libdxcompiler.so from tools/android/build_dxc.sh (found through LD_LIBRARY_PATH: both sit in the APK native
# library folder). The APK carries it as lib/arm64-v8a/libxenosrecomp_exe.so.
#   tools/android/build_xr.sh [JOBS]   -> build/android-xr/out/XenosRecomp
set -e
source ~/android-tools/env.sh
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
JOBS=${1:-4}
W=$ROOT/build/android-xr
XR=$ROOT/thirdparty/XenosRecomp
DXC_LIB=$ROOT/build/android-dxc/out/libdxcompiler.so
[ -f "$DXC_LIB" ] || { echo "no $DXC_LIB (tools/android/build_dxc.sh first)"; exit 1; }
mkdir -p "$W/wrap"
# XenosRecomp's own CMake takes dxc from its prebuilt dxc-bin (no Android build there): define the
# target first, pointing at ours, then add XenosRecomp and its other third-party libraries.
cat > "$W/wrap/CMakeLists.txt" <<EOF
cmake_minimum_required(VERSION 3.20)
project(XenosRecompAndroid C CXX)
set(CMAKE_CXX_STANDARD 17)
add_library(Microsoft::DirectXShaderCompiler SHARED IMPORTED GLOBAL)
set_target_properties(Microsoft::DirectXShaderCompiler PROPERTIES
  IMPORTED_LOCATION "$DXC_LIB" IMPORTED_NO_SONAME OFF
  INTERFACE_INCLUDE_DIRECTORIES "$XR/thirdparty/dxc-bin/inc")
set(XENOS_RECOMP_THIRDPARTY_ROOT "$XR/thirdparty")
add_subdirectory("$XR/thirdparty" thirdparty)
add_subdirectory("$XR/XenosRecomp" XenosRecomp)
EOF
cmake -S "$W/wrap" -B "$W/android" -G Ninja \
  -DCMAKE_TOOLCHAIN_FILE="$ANDROID_NDK_HOME/build/cmake/android.toolchain.cmake" \
  -DANDROID_ABI=arm64-v8a -DANDROID_PLATFORM=android-30 -DANDROID_STL=c++_static \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_EXE_LINKER_FLAGS="-static-libstdc++ -Wl,-z,max-page-size=16384"
nice cmake --build "$W/android" -j"$JOBS" --target XenosRecomp
mkdir -p "$W/out"
NDK_BIN=$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/${NDK_HOST_TAG:-linux-x86_64}
READELF=$NDK_BIN/bin/llvm-readelf
"$NDK_BIN/bin/llvm-strip" -o "$W/out/XenosRecomp" "$W/android/XenosRecomp/XenosRecomp"

# Fail here, rather than at first game launch, if the shader translator is not a
# 64-bit Android PIE, is incompatible with 16 KiB pages, or lost its DXC dependency.
BIN=$W/out/XenosRecomp
"$READELF" -h "$BIN" | grep -q 'Machine:.*AArch64' || { echo "XenosRecomp is not AArch64"; exit 1; }
"$READELF" -h "$BIN" | grep -q 'Type:.*DYN' || { echo "XenosRecomp is not a PIE executable"; exit 1; }
LOADS=$("$READELF" -l "$BIN" | awk '$1 == "LOAD" { print $NF }')
[ -n "$LOADS" ] || { echo "XenosRecomp has no ELF LOAD segments"; exit 1; }
while IFS= read -r align; do
  [ -n "$align" ] || continue
  [ "$((align))" -ge 16384 ] || { echo "XenosRecomp LOAD segment is not 16 KiB aligned: $align"; exit 1; }
done <<< "$LOADS"
"$READELF" -d "$BIN" | grep -Fq 'Shared library: [libdxcompiler.so]' || {
  echo "XenosRecomp is not dynamically linked to the bundled libdxcompiler.so"; exit 1;
}
ls -la "$W/out"
