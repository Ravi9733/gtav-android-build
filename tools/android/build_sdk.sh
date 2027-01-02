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

# Log the exact guest file and offset when the title's file read fails. The generic
# dirty-disc dialog hides this information; keep these diagnostics in Android logs.
python3 - "$SDK/src/kernel/xboxkrnl/xboxkrnl_io.cpp" "$SDK/src/xam/xam_file.cpp" <<'PY'
import pathlib, sys
krnl = pathlib.Path(sys.argv[1])
s = krnl.read_text()
needle = """    result = file->Read(kernel::GetCurrent(), buffer.GetGuestAddress(), buffer_length,
                        byte_offset_ptr ? static_cast<u64>(*byte_offset_ptr) : -1, &bytes_read,
                        apc_context.GetGuestAddress());
    pending = CompletesPending(*file, result);
"""
replacement = """    result = file->Read(kernel::GetCurrent(), buffer.GetGuestAddress(), buffer_length,
                        byte_offset_ptr ? static_cast<u64>(*byte_offset_ptr) : -1, &bytes_read,
                        apc_context.GetGuestAddress());
    if (IsErrorStatus(result)) {
      REXKRNL_ERROR("NtReadFile FAILED path='{}' offset={} length={} bytes={} status={:#x}",
                    file->GetAbsolutePath(),
                    byte_offset_ptr ? static_cast<u64>(*byte_offset_ptr) : file->GetPosition(),
                    static_cast<u32>(buffer_length), bytes_read, result);
    }
    pending = CompletesPending(*file, result);
"""
if needle not in s:
    raise SystemExit("NtReadFile diagnostic anchor missing; refusing unsafe patch")
if 'NtReadFile FAILED path=' not in s:
    krnl.write_text(s.replace(needle, replacement, 1))

xam = pathlib.Path(sys.argv[2])
s = xam.read_text()
needle = """  X_STATUS status =
      file->Read(lpBuffer.GetGuestAddress(), nNumberOfBytesToRead, offset, &bytes_read, 0);

  if (lpOverlapped) {
"""
replacement = """  X_STATUS status =
      file->Read(lpBuffer.GetGuestAddress(), nNumberOfBytesToRead, offset, &bytes_read, 0);
  if (kernel::XFAILED(status)) {
    REXXAM_ERROR("ReadFile FAILED path='{}' offset={} length={} bytes={} status={:#x}",
                 file->GetAbsolutePath(), offset == static_cast<u64>(-1) ? 0 : offset,
                 static_cast<u32>(nNumberOfBytesToRead), bytes_read, status);
  }

  if (lpOverlapped) {
"""
if needle not in s:
    raise SystemExit("XAM ReadFile diagnostic anchor missing; refusing unsafe patch")
if 'ReadFile FAILED path=' not in s:
    xam.write_text(s.replace(needle, replacement, 1))
PY
# Android apps do not have an executable beside /system/bin: load the GPU
# plugin by soname so Bionic resolves it from the app's native library directory.
python3 - "$SDK/src/system/gpu_plugin_loader.cpp" <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
if 'REX_PLATFORM_ANDROID' in s and 'PluginFileName(name)' in s:
    # The SDK source can change whitespace between patch revisions. Verify that
    # the Android-specific branch already exists before treating it as patched.
    if re.search(r'#if\s+REX_PLATFORM_ANDROID[\s\S]{0,250}PluginFileName\(name\)', s):
        raise SystemExit(0)
pattern = r'auto\s+path\s*=\s*rex::filesystem::GetExecutableFolder\(\)\s*/\s*PluginFileName\(name\)\s*;'
replacement = '''#if REX_PLATFORM_ANDROID
  // dlopen resolves this soname in the application's native-library namespace.
  auto path = std::filesystem::path(PluginFileName(name));
#else
  auto path = rex::filesystem::GetExecutableFolder() / PluginFileName(name);
#endif'''
s, count = re.subn(pattern, replacement, s, count=1)
if count != 1:
    raise SystemExit("GPU plugin loader path expression not found exactly once")
pattern = r'\s*if\s*\(!std::filesystem::exists\(path\)\)\s*\{[\s\S]*?\n\s*\}'
s, count = re.subn(pattern, lambda m: '\n#if !REX_PLATFORM_ANDROID' + m.group(0) + '\n#endif', s, count=1)
if count != 1:
    raise SystemExit("GPU plugin existence-check block not found exactly once")
p.write_text(s)
PY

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

# ReXGlue v0.10.0's SDL entry source calls GetWindowedAppCreator(), while
# windowed_app.h switches Android to the multi-app registry and removes that API.
# This single-game Android APK uses the normal one-app creator contract, so keep
# the creator declaration/REX_DEFINE_APP implementation consistent with the entry source.
python3 - "$SDK/include/rex/ui/windowed_app.h" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
old = """#if REX_PLATFORM_ANDROID
// Multiple apps in a single library instead of separate executables.
#define XE_UI_WINDOWED_APPS_IN_LIBRARY 1
#endif"""
if old not in s:
    raise SystemExit("Expected Android multi-app creator switch missing; refusing unsafe patch")
p.write_text(s.replace(old, "", 1))
PY

# ReXGlue v0.10.0 references the Android API-level helper through an application
# header that is not part of the SDK release. Provide the small NDK-backed shim.
mkdir -p "$SDK/include/rex"
cat > "$SDK/include/rex/main_android.h" <<'EOF'
#pragma once
#include <android/api-level.h>
namespace rex {
inline int GetAndroidApiLevel() { return android_get_device_api_level(); }
}
EOF
# android_get_device_api_level is provided by libandroid. memory_posix.cpp
# uses this helper but, unlike threading_posix.cpp, does not include its declaration.
python3 - "$SDK/src/core/memory_posix.cpp" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
needle = '#include <rex/platform.h>\n'
if needle not in s:
    raise SystemExit("Could not find platform include in memory_posix.cpp")
if '#include <rex/main_android.h>' not in s:
    p.write_text(s.replace(needle, needle + '#if REX_PLATFORM_ANDROID\n#include <rex/main_android.h>\n#endif\n', 1))
PY
# Android codegen can enter Runtime::Setup before AndroidInitialize().
# Make the shared-memory factory safe to call before that optional init hook.
python3 - "$SDK/src/core/memory_posix.cpp" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
signature = "FileMappingHandle CreateFileMappingHandle("
fn = s.find(signature)
if fn < 0:
    raise SystemExit("CreateFileMappingHandle definition not found")
branch_start = s.find("#if REX_PLATFORM_ANDROID", fn)
branch_end = s.find("#else", branch_start)
if branch_start < 0 or branch_end < 0:
    raise SystemExit("Android/POSIX mapping branch boundaries not found")
android = """#if REX_PLATFORM_ANDROID
  // Resolve the API lazily: codegen may reach this before AndroidInitialize().
  if (!android_ASharedMemory_create_) {
    if (!libandroid_) libandroid_ = dlopen("libandroid.so", RTLD_NOW | RTLD_LOCAL);
    if (libandroid_) {
      android_ASharedMemory_create_ = reinterpret_cast<decltype(android_ASharedMemory_create_)>(
          dlsym(libandroid_, "ASharedMemory_create"));
    }
  }
  if (android_ASharedMemory_create_) {
    int fd = android_ASharedMemory_create_(path.c_str(), length);
    if (fd >= 0) return static_cast<FileMappingHandle>(fd);
  }
  // Compatibility fallback for older Android versions.
  int ashmem_fd = open("/" ASHMEM_NAME_DEF, O_RDWR);
  if (ashmem_fd < 0) return kFileMappingHandleInvalid;
  char ashmem_name[ASHMEM_NAME_LEN];
  strlcpy(ashmem_name, path.c_str(), rex::countof(ashmem_name));
  if (ioctl(ashmem_fd, ASHMEM_SET_NAME, ashmem_name) < 0 ||
      ioctl(ashmem_fd, ASHMEM_SET_SIZE, length) < 0) {
    close(ashmem_fd);
    return kFileMappingHandleInvalid;
  }
  return static_cast<FileMappingHandle>(ashmem_fd);
"""
s = s[:branch_start] + android + s[branch_end:]
p.write_text(s)
PY

# Bionic NDK does not expose the robust pthread mutex APIs used by this
# upstream Linux backend. Keep the standard std::mutex path on Android.
python3 - "$SDK/src/core/threading_posix.cpp" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
old = """#if REX_PLATFORM_LINUX
    // Use robust mutexes so waits can recover if owner thread terminates."""
new = """#if REX_PLATFORM_LINUX && !REX_PLATFORM_ANDROID
    // Use robust mutexes so waits can recover if owner thread terminates."""
if old not in s:
    raise SystemExit("Robust mutex constructor anchor missing")
s = s.replace(old, new, 1)
old = """#if REX_PLATFORM_LINUX
    auto native_mutex = static_cast<pthread_mutex_t*>(mutex_.native_handle());"""
new = """#if REX_PLATFORM_LINUX && !REX_PLATFORM_ANDROID
    auto native_mutex = static_cast<pthread_mutex_t*>(mutex_.native_handle());"""
if old not in s:
    raise SystemExit("Robust mutex Wait anchor missing")
s = s.replace(old, new, 1)
old = """#if REX_PLATFORM_LINUX
        auto native_mutex = static_cast<pthread_mutex_t*>(handles[i]->mutex_.native_handle());"""
new = """#if REX_PLATFORM_LINUX && !REX_PLATFORM_ANDROID
        auto native_mutex = static_cast<pthread_mutex_t*>(handles[i]->mutex_.native_handle());"""
if old not in s:
    raise SystemExit("Robust mutex WaitMultiple anchor missing")
s = s.replace(old, new, 1)
p.write_text(s)
PY

python3 - "$SDK/src/core/CMakeLists.txt" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
needle = "add_library(rex::core ALIAS rexcore)\n"
replacement = needle + "\nif(ANDROID)\n    target_link_libraries(rexcore PRIVATE android)\nendif()\n"
if needle not in s:
    raise SystemExit("Could not locate rexcore CMake target anchor")
if "target_link_libraries(rexcore PRIVATE android)" not in s:
    p.write_text(s.replace(needle, replacement, 1))
PY

# ReXGlue declares Android content-URI support but v0.10.0 omits its implementation.
# Bridge SAF content URIs through Android ContentResolver and detach the returned fd.
cat > "$SDK/src/core/filesystem_android.cpp" <<'EOF'
#include <rex/filesystem.h>
#include <SDL3/SDL_system.h>
#include <jni.h>
#include <string>

namespace rex::filesystem {
bool IsAndroidContentUri(const std::string_view source) {
  return source.starts_with("content://");
}
int OpenAndroidContentFileDescriptor(const std::string_view uri, const char* mode) {
  auto* env = static_cast<JNIEnv*>(SDL_GetAndroidJNIEnv());
  jobject activity = static_cast<jobject>(SDL_GetAndroidActivity());
  if (!env || !activity || !IsAndroidContentUri(uri) || !mode) return -1;
  int fd = -1;
  jclass activity_cls = env->GetObjectClass(activity);
  jmethodID resolver_mid = activity_cls ? env->GetMethodID(
      activity_cls, "getContentResolver", "()Landroid/content/ContentResolver;") : nullptr;
  jobject resolver = resolver_mid ? env->CallObjectMethod(activity, resolver_mid) : nullptr;
  jclass uri_cls = env->FindClass("android/net/Uri");
  jmethodID parse_mid = uri_cls ? env->GetStaticMethodID(
      uri_cls, "parse", "(Ljava/lang/String;)Landroid/net/Uri;") : nullptr;
  jstring uri_str = env->NewStringUTF(std::string(uri).c_str());
  jobject parsed_uri = (parse_mid && uri_str) ? env->CallStaticObjectMethod(
      uri_cls, parse_mid, uri_str) : nullptr;
  jclass resolver_cls = resolver ? env->GetObjectClass(resolver) : nullptr;
  jmethodID open_mid = resolver_cls ? env->GetMethodID(
      resolver_cls, "openFileDescriptor",
      "(Landroid/net/Uri;Ljava/lang/String;)Landroid/os/ParcelFileDescriptor;") : nullptr;
  jstring java_mode = env->NewStringUTF(mode);
  jobject pfd = (open_mid && parsed_uri && java_mode) ? env->CallObjectMethod(
      resolver, open_mid, parsed_uri, java_mode) : nullptr;
  jclass pfd_cls = pfd ? env->GetObjectClass(pfd) : nullptr;
  jmethodID detach_mid = pfd_cls ? env->GetMethodID(pfd_cls, "detachFd", "()I") : nullptr;
  if (detach_mid) fd = env->CallIntMethod(pfd, detach_mid);
  if (env->ExceptionCheck()) {
    env->ExceptionClear();
    fd = -1;
  }
  if (pfd_cls) env->DeleteLocalRef(pfd_cls);
  if (pfd) env->DeleteLocalRef(pfd);
  if (java_mode) env->DeleteLocalRef(java_mode);
  if (resolver_cls) env->DeleteLocalRef(resolver_cls);
  if (parsed_uri) env->DeleteLocalRef(parsed_uri);
  if (uri_str) env->DeleteLocalRef(uri_str);
  if (uri_cls) env->DeleteLocalRef(uri_cls);
  if (resolver) env->DeleteLocalRef(resolver);
  if (activity_cls) env->DeleteLocalRef(activity_cls);
  env->DeleteLocalRef(activity);
  return fd;
}
}  // namespace rex::filesystem
EOF
python3 - "$SDK/src/core/CMakeLists.txt" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
anchor = "add_library(rex::core ALIAS rexcore)\n"
addition = """if(ANDROID)
    target_sources(rexcore PRIVATE filesystem_android.cpp)
endif()
"""
if "target_sources(rexcore PRIVATE filesystem_android.cpp)" not in s:
    if anchor not in s: raise SystemExit("rexcore target anchor missing for Android filesystem source")
    s = s.replace(anchor, anchor + addition, 1)
if "REX_ANDROID_SDL3_INCLUDE" not in s:
    s = s.replace(anchor + addition, anchor + addition + """if(ANDROID)
    target_include_directories(rexcore PRIVATE "${CMAKE_SOURCE_DIR}/thirdparty/sdl3/include")
endif()
""", 1)
p.write_text(s)
PY

# Bionic provides pthread and clock APIs through libc; Android NDK has no
# separate -lpthread or -lrt libraries. Keep those flags for desktop Unix only.
python3 - "$SDK/src/core/CMakeLists.txt" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
old = "elseif(UNIX)\n    target_link_libraries(rexcore PRIVATE pthread rt dl)\nendif()"
new = "elseif(UNIX AND NOT ANDROID)\n    target_link_libraries(rexcore PRIVATE pthread rt dl)\nelseif(ANDROID)\n    target_link_libraries(rexcore PRIVATE dl)\nendif()"
if old not in s:
    raise SystemExit("Could not locate Unix rexcore link flags")
p.write_text(s.replace(old, new, 1))
PY

# Bionic deliberately omits the deprecated ucontext API. ReXGlue's POSIX fiber backend
# therefore cannot compile on Android; use the AArch64 AAPCS64 stack-switch backend.
python3 - "$SDK/include/rex/thread/fiber.h" "$SDK/src/core/fiber_posix.cpp" <<'PY'
import pathlib, sys
header = pathlib.Path(sys.argv[1])
source = pathlib.Path(sys.argv[2])
h = header.read_text()
old = """#elif REX_PLATFORM_LINUX || REX_PLATFORM_MAC
  ucontext_t context_{};
  std::vector<uint8_t> stack_;"""
new = """#elif REX_PLATFORM_LINUX || REX_PLATFORM_MAC
#if REX_PLATFORM_ANDROID
  // Bionic has no ucontext API; Android switches AArch64 callee-saved state directly.
  void* sp_ = nullptr;
#else
  ucontext_t context_{};
#endif
  std::vector<uint8_t> stack_;"""
if old not in h:
    raise SystemExit("Expected Fiber layout not found; refusing unsafe Android patch")
header.write_text(h.replace(old, new, 1))

s = source.read_text()
marker = "thread_local Fiber* Fiber::tls_current_ = nullptr;\n"
if marker not in s:
    raise SystemExit("Expected Fiber implementation marker not found; refusing unsafe Android patch")
if "#if REX_PLATFORM_ANDROID" in s:
    raise SystemExit("Android fiber backend already appears patched; refusing duplicate patch")
android = r'''
#if REX_PLATFORM_ANDROID
// AAPCS64 fiber context switch: preserve x19-x30 and d8-d15 on each fiber stack.
extern "C" void rex_fiber_switch(void** from_sp, void* to_sp);
extern "C" void rex_fiber_start();
asm(R"(
  .text
  .p2align 2
  .globl rex_fiber_switch
  .type rex_fiber_switch, %function
rex_fiber_switch:
  sub sp, sp, #160
  stp x29, x30, [sp, #0]
  stp x19, x20, [sp, #16]
  stp x21, x22, [sp, #32]
  stp x23, x24, [sp, #48]
  stp x25, x26, [sp, #64]
  stp x27, x28, [sp, #80]
  stp d8, d9, [sp, #96]
  stp d10, d11, [sp, #112]
  stp d12, d13, [sp, #128]
  stp d14, d15, [sp, #144]
  mov x2, sp
  str x2, [x0]
  mov sp, x1
  ldp x29, x30, [sp, #0]
  ldp x19, x20, [sp, #16]
  ldp x21, x22, [sp, #32]
  ldp x23, x24, [sp, #48]
  ldp x25, x26, [sp, #64]
  ldp x27, x28, [sp, #80]
  ldp d8, d9, [sp, #96]
  ldp d10, d11, [sp, #112]
  ldp d12, d13, [sp, #128]
  ldp d14, d15, [sp, #144]
  add sp, sp, #160
  ret
  .size rex_fiber_switch, . - rex_fiber_switch
  .globl rex_fiber_start
  .type rex_fiber_start, %function
rex_fiber_start:
  mov x29, #0
  blr x19
  brk #0
  .size rex_fiber_start, . - rex_fiber_start
)");

Fiber* Fiber::ConvertCurrentThread() {
  auto* f = new Fiber();
  f->is_thread_fiber_ = true;
  tls_current_ = f;
  return f;
}

Fiber* Fiber::Create(size_t stack_size, void (*entry)(void*), void* arg) {
  auto* f = new Fiber();
  f->entry_ = entry;
  f->arg_ = arg;
  f->stack_.resize(stack_size);
  uintptr_t top = (reinterpret_cast<uintptr_t>(f->stack_.data()) + f->stack_.size()) & ~uintptr_t(15);
  auto* frame = reinterpret_cast<uint64_t*>(top - 160);
  for (int i = 0; i < 20; ++i) frame[i] = 0;
  frame[1] = reinterpret_cast<uint64_t>(&rex_fiber_start);
  frame[2] = reinterpret_cast<uint64_t>(&Fiber::Trampoline);
  f->sp_ = frame;
  return f;
}

void Fiber::Trampoline() {
  Fiber* f = tls_current_;
  f->entry_(f->arg_);
}

void Fiber::SwitchTo(Fiber* target) {
  Fiber* from = tls_current_;
  tls_current_ = target;
  rex_fiber_switch(&from->sp_, target->sp_);
}
#else
'''
s = s.replace(marker, marker + android, 1)
end = "  swapcontext(&from->context_, &target->context_);\n}\n"
if end not in s:
    raise SystemExit("Expected POSIX SwitchTo ending not found; refusing unsafe Android patch")
s = s.replace(end, end + "#endif  // REX_PLATFORM_ANDROID\n", 1)
source.write_text(s)
PY
# ReXGlue v0.10.0 also selects the GNU/Linux XCB surface translation unit
# and pkg-config desktop dependencies for Android (CMAKE_SYSTEM_NAME is Linux).
# Android's SDL/Vulkan path does not use that XCB surface backend.
python3 - "$SDK/src/ui/CMakeLists.txt" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
old = """elseif(APPLE)
    set(REXUI_PLATFORM_SOURCES
        surface_mac.cpp
    )
else()
    set(REXUI_PLATFORM_SOURCES
        surface_gnulinux.cpp
    )
endif()"""
new = """elseif(APPLE)
    set(REXUI_PLATFORM_SOURCES
        surface_mac.cpp
    )
elseif(ANDROID)
    set(REXUI_PLATFORM_SOURCES)
else()
    set(REXUI_PLATFORM_SOURCES
        surface_gnulinux.cpp
    )
endif()"""
if old not in s:
    raise SystemExit("Could not locate ReXGlue UI platform source selection")
s = s.replace(old, new, 1)
s = s.replace("if(UNIX AND NOT APPLE)\n    find_package(PkgConfig REQUIRED)", "if(UNIX AND NOT APPLE AND NOT ANDROID)\n    find_package(PkgConfig REQUIRED)", 1)
p.write_text(s)
PY

# ReXGlue v0.10.0 references an Android Vulkan surface type but omits its
# surface class and SDL Android-window extraction. Supply the small SDL3/NDK
# implementation required by the existing vkCreateAndroidSurfaceKHR path.
python3 - "$SDK/include/rex/ui/surface_android.h" "$SDK/src/ui/window_sdl.cpp" <<'PY'
import pathlib, sys
header = pathlib.Path(sys.argv[1])
header.write_text(r'''#pragma once
#include <android/native_window.h>
#include <rex/ui/surface.h>
namespace rex::ui {
class AndroidNativeWindowSurface final : public Surface {
 public:
  explicit AndroidNativeWindowSurface(ANativeWindow* window) : window_(window) {}
  ANativeWindow* window() const { return window_; }
  TypeIndex GetType() const override { return kTypeIndex_AndroidNativeWindow; }
 protected:
  bool GetSizeImpl(uint32_t& width, uint32_t& height) const override {
    if (!window_) { width = height = 0; return false; }
    int w = ANativeWindow_getWidth(window_);
    int h = ANativeWindow_getHeight(window_);
    width = w > 0 ? static_cast<uint32_t>(w) : 0;
    height = h > 0 ? static_cast<uint32_t>(h) : 0;
    return width && height;
  }
 private:
  ANativeWindow* window_;
};
}  // namespace rex::ui
''')
p = pathlib.Path(sys.argv[2])
s = p.read_text()
needle = '#include <rex/ui/surface_gnulinux.h>\n'
if '#include <rex/ui/surface_android.h>' not in s:
    s = s.replace(needle, '#include <rex/ui/surface_android.h>\n' + needle, 1)
needle = '''#elif REX_PLATFORM_MAC
  if (allowed_types & Surface::kTypeFlag_CAMetalLayer) {'''
if needle not in s:
    raise SystemExit("WindowSDL platform branch anchor missing")
# Add Android-specific branch before Mac; Android must not fall through to desktop X11/Wayland.
s = s.replace(needle, '''#elif REX_PLATFORM_ANDROID
  if (allowed_types & Surface::kTypeFlag_AndroidNativeWindow) {
    SDL_PropertiesID props = SDL_GetWindowProperties(sdl_window_);
    auto* window = static_cast<ANativeWindow*>(
        SDL_GetPointerProperty(props, SDL_PROP_WINDOW_ANDROID_WINDOW_POINTER, nullptr));
    if (window) return std::make_unique<AndroidNativeWindowSurface>(window);
  }
#elif REX_PLATFORM_MAC
  if (allowed_types & Surface::kTypeFlag_CAMetalLayer) {''', 1)
p.write_text(s)
PY

# ReXGlue v0.10.0's SDL window backend treats Android as generic Linux.
# Replace the upstream desktop-only include block with an explicit Android path.
python3 - "$SDK/src/ui/window_sdl.cpp" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
start = s.find("#if REX_PLATFORM_WIN32", s.find("#include <rex/ui/sdl_virtual_key.h>"))
end_marker = "\n#endif"
end = s.find(end_marker, start)
if start < 0 or end < 0:
    raise SystemExit("Could not locate SDL platform include block")
block = """#if REX_PLATFORM_WIN32
#include <rex/ui/surface_win.h>
#elif REX_PLATFORM_ANDROID
#include <rex/ui/surface_android.h>
#elif REX_PLATFORM_MAC
#include <CoreFoundation/CoreFoundation.h>
#include <SDL3/SDL_metal.h>
#include <rex/ui/surface_mac.h>
#elif REX_PLATFORM_LINUX
#include <X11/Xlib-xcb.h>
#include <rex/ui/surface_gnulinux.h>
#endif"""
s = s[:start] + block + s[end + len(end_marker):]
# Make the matching surface factory dispatch explicitly Android, and never let
# Android fall through into the X11/Wayland implementation.
anchor = "#elif REX_PLATFORM_MAC\n  if (allowed_types & Surface::kTypeFlag_CAMetalLayer) {"
android_branch = """#elif REX_PLATFORM_ANDROID
  if (allowed_types & Surface::kTypeFlag_AndroidNativeWindow) {
    SDL_PropertiesID props = SDL_GetWindowProperties(sdl_window_);
    auto* window = static_cast<ANativeWindow*>(
        SDL_GetPointerProperty(props, SDL_PROP_WINDOW_ANDROID_WINDOW_POINTER, nullptr));
    if (window) return std::make_unique<AndroidNativeWindowSurface>(window);
  }
"""
if "#elif REX_PLATFORM_ANDROID\n  if (allowed_types & Surface::kTypeFlag_AndroidNativeWindow)" not in s:
    if anchor not in s:
        raise SystemExit("SDL surface factory Mac branch anchor missing")
    s = s.replace(anchor, android_branch + anchor, 1)
# The generic desktop branch must be Linux-only, not Android.
s = s.replace("\n#else\n  SDL_PropertiesID props = SDL_GetWindowProperties(sdl_window_);",
              "\n#elif REX_PLATFORM_LINUX\n  SDL_PropertiesID props = SDL_GetWindowProperties(sdl_window_);", 1)
p.write_text(s)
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
