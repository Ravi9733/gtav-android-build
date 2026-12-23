#!/bin/bash
# Package build/android/libmain.so + the SDK's shared libraries into a debug-signed APK, without
# Gradle: javac (SDL's Java + GameActivity) -> d8 -> aapt2 link -> zip libs -> zipalign -> apksigner.
# Usage: tools/android/build_apk.sh [install]   -> build/android/apk/gtav-recomp.apk
# RELEASE=1: the public APK with no game code (build/android-dll, GTAV_GAME_DLL=ON: the libmain.so
# shim + libgtav_fast.so), not debuggable -> build/android/apk/gtav-recomp-release.apk. It carries
# the tools to build the game on the phone, as the desktop downloads do: rexglue (codegen), clang,
# lld, XenosRecomp, dxc as lib*_exe.so (an app may only execute files from its native library
# folder) and assets/kit.zip (tools/android/make_kit.sh). The player's libgtav_game.so is built on
# the phone from their own discs (SetupActivity).
set -e
source ~/android-tools/env.sh
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
APP=$ROOT/tools/android/app
OUT=$ROOT/build/android/apk
SDK_LIB=$ROOT/rexglue-sdk/out/install/android-arm64/lib
SDL_JAVA=$ROOT/rexglue-sdk/thirdparty/sdl3/android-project/app/src/main/java
BT=$ANDROID_HOME/build-tools/36.0.0
JAR=$ANDROID_HOME/platforms/android-36/android.jar
NDK_BIN=$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/${NDK_HOST_TAG:-linux-x86_64}  # env.sh: darwin-x86_64 on a Mac
NDK_LIBCXX=$NDK_BIN/sysroot/usr/lib/aarch64-linux-android/libc++_shared.so
KEY=$HOME/android-tools/debug.keystore

mkdir -p "$OUT"
cd "$OUT"
rm -rf classes stage && mkdir -p classes stage/lib/arm64-v8a

# Do not hide javac failures: a half-built classes/ directory can otherwise reach d8
# and produce an APK that installs but fails at launch.
JAVAC_LOG=$OUT/javac.log
if ! javac --release 17 -nowarn -classpath "$JAR" -d classes \
  $(find "$SDL_JAVA" "$APP/java" -name '*.java') >"$JAVAC_LOG" 2>&1; then
  cat "$JAVAC_LOG" >&2
  echo "Java compilation failed; refusing to package an incomplete APK." >&2
  exit 1
fi
sed '/^Note:/d' "$JAVAC_LOG"
"$BT/d8" --release --min-api 30 --lib "$JAR" --output stage $(find classes -name '*.class')
[ -s stage/classes.dex ] || { echo "d8 did not produce classes.dex" >&2; exit 1; }

MANIFEST=$APP/AndroidManifest.xml
NAME=gtav-recomp
# The setup screen's library (SetupActivity) is in both: it has no game code.
LIBS=("$ROOT/build/android/libmain.so" "$ROOT/build/android-dll/libgtav_setup.so")
if [ "${RELEASE:-0}" = 1 ]; then
  NAME=gtav-recomp-release
  LIBS=("$ROOT/build/android-dll/libmain.so" "$ROOT/build/android-dll/libgtav_fast.so"
        "$ROOT/build/android-dll/libgtav_setup.so")
  # KEEP_DEBUGGABLE=1: a release-layout APK that run-as can enter (phone tests only, never shipped).
  if [ "${KEEP_DEBUGGABLE:-0}" = 1 ]; then cp "$APP/AndroidManifest.xml" "$OUT/AndroidManifest.release.xml"
  else sed 's/ *android:debuggable="true"//' "$APP/AndroidManifest.xml" > "$OUT/AndroidManifest.release.xml"; fi
  MANIFEST=$OUT/AndroidManifest.release.xml
fi
ASSETS=()
if [ "${RELEASE:-0}" = 1 ]; then
  TC_LLVM=$ROOT/build/android-llvm/out TC_DXC=$ROOT/build/android-dxc/out TC_XR=$ROOT/build/android-xr/out
  for f in "$TC_LLVM/clang" "$TC_LLVM/lld" "$TC_DXC/dxc" "$TC_DXC/libdxcompiler.so" "$TC_XR/XenosRecomp" \
           "$ROOT/rexglue-sdk/out/install/android-arm64/bin/rexglue"; do
    [ -f "$f" ] || { echo "missing $f (tools/android/build_llvm.sh, build_dxc.sh, build_xr.sh, build_sdk.sh)"; exit 1; }
  done
  mkdir -p assets
  "$ROOT/tools/android/make_kit.sh" "$OUT/assets/kit.zip"
  # Fail packaging if the on-device installer would unpack an incomplete build kit. In particular,
  # shader_common.h is copied from this asset before the runtime starts XenosRecomp.
  for entry in tools/shader_common.h tools/game_dll/gtav_manifest.toml tools/game_dll/expected.txt android/interface/gtav_hooks.h; do
    unzip -Z1 "$OUT/assets/kit.zip" | grep -Fqx "$entry" || {
      echo "build kit is missing required entry: $entry" >&2
      exit 1
    }
  done
  cp "$ROOT/tools/android/legacy_shells.txt" "$OUT/assets/legacy_shells.txt"
  ASSETS=(-A "$OUT/assets")
fi
# Launcher icon: tools/android/app/res/mipmap-*/ic_launcher.png (any density, xxxhdpi 192x192 is the
# one that matters). No ic_launcher.png, no icon.
RESOURCES=()
if compgen -G "$APP/res/mipmap-*/ic_launcher.png" >/dev/null; then
  rm -f res.zip
  "$BT/aapt2" compile --dir "$APP/res" -o res.zip
  RESOURCES=(res.zip)
  sed 's|<application|<application android:icon="@mipmap/ic_launcher"|' "$MANIFEST" > "$OUT/AndroidManifest.icon.xml"
  MANIFEST=$OUT/AndroidManifest.icon.xml
fi
"$BT/aapt2" link -o base.apk --manifest "$MANIFEST" -I "$JAR" "${ASSETS[@]}" "${RESOURCES[@]}" \
  --min-sdk-version 30 --target-sdk-version 34

cp "${LIBS[@]}" "$SDK_LIB/librexruntime.so" "$SDK_LIB/librexgpu-xenos.so" \
   "$NDK_LIBCXX" stage/lib/arm64-v8a/
if [ "${RELEASE:-0}" = 1 ]; then
  L=stage/lib/arm64-v8a
  cp "$TC_LLVM/clang" $L/libclang_exe.so
  cp "$TC_LLVM/lld" $L/liblld_exe.so
  cp "$TC_DXC/dxc" $L/libdxc_exe.so
  cp "$TC_DXC/libdxcompiler.so" $L/libdxcompiler.so
  cp "$TC_XR/XenosRecomp" $L/libxenosrecomp_exe.so
  cp "$ROOT/rexglue-sdk/out/install/android-arm64/bin/rexglue" $L/librexglue_exe.so
  # The shader translator and the on-device compiler are executed directly from nativeLibraryDir.
  # Preserve executable mode explicitly: llvm-strip/zip must not leave a valid ELF that cannot exec.
  chmod 755 "$L/libclang_exe.so" "$L/liblld_exe.so" "$L/libdxc_exe.so" \
            "$L/libxenosrecomp_exe.so" "$L/librexglue_exe.so"
fi
"$NDK_BIN/bin/llvm-strip" --strip-debug stage/lib/arm64-v8a/*.so
if [ "${RELEASE:-0}" = 1 ]; then
  # Stripping must preserve the executable bit too; enforce it again on the final packaged files.
  chmod 755 "$LIBDIR/libclang_exe.so" "$LIBDIR/liblld_exe.so" "$LIBDIR/libdxc_exe.so" \
            "$LIBDIR/libxenosrecomp_exe.so" "$LIBDIR/librexglue_exe.so"
  for f in libclang_exe.so liblld_exe.so libdxc_exe.so libxenosrecomp_exe.so librexglue_exe.so; do
    [ -x "$LIBDIR/$f" ] || { echo "tool is not executable in APK staging: $f" >&2; exit 1; }
  done
fi

# Catch the class of release failure reported for v0.6.0: a shader tool is present but
# one of its ELF shared-library dependencies is absent from the APK. Check every packaged
# native object (including the executable tools renamed to *.so) before signing.
READELF="$NDK_BIN/bin/llvm-readelf"
LIBDIR=stage/lib/arm64-v8a
for f in "$LIBDIR"/*.so; do
  [ -s "$f" ] || { echo "empty native library: $f" >&2; exit 1; }
  "$READELF" -h "$f" | grep -q 'Machine:.*AArch64' || {
    echo "not an AArch64 ELF: $f" >&2; exit 1;
  }
  # APK zip alignment alone does not make ELF LOAD segments 16 KiB compatible.
  # All app-bundled native objects must have been linked with max-page-size=16384.
  LOADS=$("$READELF" -l "$f" | awk '$1 == "LOAD" { print $NF }')
  [ -n "$LOADS" ] || { echo "no ELF LOAD segments found: $f" >&2; exit 1; }
  while IFS= read -r align; do
    [ -n "$align" ] || continue
    value=$((align))
    [ "$value" -ge 16384 ] || {
      echo "ELF LOAD segment is not 16 KiB aligned ($align): $f" >&2
      exit 1
    }
  done <<< "$LOADS"
done
# Use the NDK's API-level metadata, not every library in the sysroot: the latter also
# contains stubs introduced after minSdkVersion 30 and could hide an unavailable DT_NEEDED.
SYSTEM_LIBS_JSON="$ANDROID_NDK_HOME/meta/system_libs.json"
[ -s "$SYSTEM_LIBS_JSON" ] || { echo "missing NDK system library metadata: $SYSTEM_LIBS_JSON" >&2; exit 1; }
SYSTEM_LIBS=$(python3 - "$SYSTEM_LIBS_JSON" 30 <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    libs = json.load(f)
minimum = int(sys.argv[2])
for name, first_api in sorted(libs.items()):
    if int(first_api) <= minimum:
        print(name)
PY
)
SYSTEM_LIBS=$(printf '%s\n' "$SYSTEM_LIBS" | tr '\n' ' ')
for f in "$LIBDIR"/*.so; do
  DYNAMIC=$("$READELF" -d "$f") || { echo "cannot read ELF dynamic section: $f" >&2; exit 1; }
  while IFS= read -r dep; do
    [ -n "$dep" ] || continue
    case "$dep" in
      */*) echo "invalid path in DT_NEEDED: $dep (required by $f)" >&2; exit 1 ;;
    esac
    [ -f "$LIBDIR/$dep" ] && continue
    case " $SYSTEM_LIBS " in
      *" $dep "*) continue ;;
    esac
    echo "unresolved DT_NEEDED dependency: $dep (required by $f)" >&2
    exit 1
  done < <(printf '%s\n' "$DYNAMIC" | sed -n 's/.*Shared library: \[\([^]]*\)\].*/\1/p')
done
# The runtime is required in both layouts; shader tools are required in the public release.
for f in librexruntime.so librexgpu-xenos.so libc++_shared.so; do
  [ -s "$LIBDIR/$f" ] || { echo "missing runtime component: $f" >&2; exit 1; }
done
if [ "${RELEASE:-0}" = 1 ]; then
  for f in libxenosrecomp_exe.so libdxc_exe.so libdxcompiler.so; do
    [ -s "$LIBDIR/$f" ] || { echo "missing shader translator component: $f" >&2; exit 1; }
  done
fi
cp base.apk unaligned.apk
(cd stage && zip -q -X ../unaligned.apk classes.dex && zip -q -X -0 -r ../unaligned.apk lib)

"$BT/zipalign" -f -P 16 4 unaligned.apk aligned.apk
if [ ! -f "$KEY" ]; then
  keytool -genkeypair -keystore "$KEY" -storepass android -keypass android -alias androiddebugkey \
    -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=Android Debug,O=Android,C=US" >/dev/null
fi
"$BT/apksigner" sign --ks "$KEY" --ks-pass pass:android --key-pass pass:android \
  --out "$NAME.apk" aligned.apk
# Verify the signed artifact, including 16 KiB native-library alignment, before reporting success.
"$BT/zipalign" -c -P 16 4 "$NAME.apk"
"$BT/apksigner" verify --verbose "$NAME.apk"
[ -s "$NAME.apk" ] || { echo "APK output is missing or empty: $NAME.apk" >&2; exit 1; }
# Inspect the signed ZIP, not just the staging directory: ensure the release tools and shader
# runtime really made it into the artifact that will be installed on the phone.
if [ "${RELEASE:-0}" = 1 ]; then
  APK_ENTRIES=$(unzip -Z1 "$NAME.apk")
  for f in libmain.so libgtav_fast.so libgtav_setup.so librexruntime.so librexgpu-xenos.so \
           libc++_shared.so libclang_exe.so liblld_exe.so libdxc_exe.so libdxcompiler.so \
           libxenosrecomp_exe.so librexglue_exe.so; do
    printf '%s\\n' "$APK_ENTRIES" | grep -Fqx "lib/arm64-v8a/$f" || {
      echo "signed APK is missing lib/arm64-v8a/$f" >&2
      exit 1
    }
  done
  for f in kit.zip legacy_shells.txt recipe.txt; do
    printf '%s\\n' "$APK_ENTRIES" | grep -Fqx "assets/$f" || {
      echo "signed APK is missing assets/$f" >&2
      exit 1
    }
  done
fi
rm -f unaligned.apk aligned.apk base.apk res.zip
ls -lh "$NAME.apk"
if [ "$1" = install ]; then
  adb install -r $NAME.apk
fi
