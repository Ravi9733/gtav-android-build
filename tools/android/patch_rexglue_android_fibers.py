#!/usr/bin/env python3
"""Patch ReXGlue v0.10.0 to use an AArch64 context switch on Android.

Bionic does not provide the getcontext/makecontext/swapcontext APIs used by
ReXGlue's POSIX fiber backend. This backend saves the AAPCS64 callee-saved
integer and floating-point registers and switches stacks directly.
"""
from pathlib import Path

root = Path("rexglue-sdk")
header = root / "include/rex/thread/fiber.h"
cmake = root / "src/core/CMakeLists.txt"

s = header.read_text()
old = """#if REX_PLATFORM_LINUX || REX_PLATFORM_MAC
#if REX_PLATFORM_MAC && !defined(_XOPEN_SOURCE)
"""
new = """#if (REX_PLATFORM_LINUX && !REX_PLATFORM_ANDROID) || REX_PLATFORM_MAC
#if REX_PLATFORM_MAC && !defined(_XOPEN_SOURCE)
"""
assert s.count(old) == 1, "fiber.h platform include block changed"
# Keep the existing POSIX block intact; add a separate Android context layout.
old2 = """#include <cstdint>
#include <vector>
#endif

namespace rex::thread {
"""
new2 = """#include <cstdint>
#include <vector>
#elif REX_PLATFORM_ANDROID
#include <cstdint>
#include <vector>
#endif

namespace rex::thread {
"""
assert s.count(old2) == 1, "fiber.h include terminator changed"
s = s.replace(old2, new2, 1)
old3 = """#elif REX_PLATFORM_LINUX || REX_PLATFORM_MAC
  ucontext_t context_{};
  std::vector<uint8_t> stack_;
  void (*entry_)(void*) = nullptr;
  void* arg_ = nullptr;
  bool is_thread_fiber_ = false;

  static void Trampoline();
#endif
"""
new3 = """#elif (REX_PLATFORM_LINUX && !REX_PLATFORM_ANDROID) || REX_PLATFORM_MAC
  ucontext_t context_{};
  std::vector<uint8_t> stack_;
  void (*entry_)(void*) = nullptr;
  void* arg_ = nullptr;
  bool is_thread_fiber_ = false;

  static void Trampoline();
#elif REX_PLATFORM_ANDROID
  // AAPCS64 context: x19-x30, SP, and the callee-saved d8-d15 registers.
  struct Context {
    uint64_t x19_x30[12]{};
    uint64_t sp = 0;
    uint64_t d8_d15[8]{};
  } context_{};
  std::vector<uint8_t> stack_;
  void (*entry_)(void*) = nullptr;
  void* arg_ = nullptr;
  bool is_thread_fiber_ = false;

  static void Trampoline();
#endif
"""
assert s.count(old3) == 1, "fiber.h context block changed"
s = s.replace(old3, new3, 1)
header.write_text(s)

cm = cmake.read_text()
old4 = """        filesystem_posix.cpp
        fiber_posix.cpp
        mapped_memory_posix.cpp
"""
new4 = """        filesystem_posix.cpp
        mapped_memory_posix.cpp
"""
assert cm.count(old4) == 1, "core CMake POSIX source list changed"
cm = cm.replace(old4, new4, 1)
anchor = """endif()

# Xenos data-format layer"""
replacement = """endif()

if(ANDROID)
    target_sources(rexcore PRIVATE fiber_android.cpp)
elseif(UNIX)
    target_sources(rexcore PRIVATE fiber_posix.cpp)
endif()

# Xenos data-format layer"""
assert cm.count(anchor) == 1, "core CMake platform section changed"
cm = cm.replace(anchor, replacement, 1)
cmake.write_text(cm)

android_cpp = r'''#include <rex/platform.h>
#if REX_PLATFORM_ANDROID && REX_ARCH_ARM64

#include <rex/thread/fiber.h>

#include <cassert>
#include <cstdint>
#include <cstdlib>

namespace rex::thread {

thread_local Fiber* Fiber::tls_current_ = nullptr;

extern "C" __attribute__((naked)) void rex_fiber_swap(Fiber::Context*, Fiber::Context*) {
  __asm__ volatile(
      // Save AAPCS64 callee-saved x19-x30 and the current stack pointer.
      "stp x19, x20, [x0, #0]\n"
      "stp x21, x22, [x0, #16]\n"
      "stp x23, x24, [x0, #32]\n"
      "stp x25, x26, [x0, #48]\n"
      "stp x27, x28, [x0, #64]\n"
      "stp x29, x30, [x0, #80]\n"
      "mov x9, sp\n"
      "str x9, [x0, #96]\n"
      // Save callee-saved SIMD registers d8-d15.
      "stp d8, d9, [x0, #104]\n"
      "stp d10, d11, [x0, #120]\n"
      "stp d12, d13, [x0, #136]\n"
      "stp d14, d15, [x0, #152]\n"
      // Restore target SIMD registers and stack.
      "ldp d8, d9, [x1, #104]\n"
      "ldp d10, d11, [x1, #120]\n"
      "ldp d12, d13, [x1, #136]\n"
      "ldp d14, d15, [x1, #152]\n"
      "ldr x9, [x1, #96]\n"
      "mov sp, x9\n"
      // Restore target callee-saved integer registers and return into it.
      "ldp x19, x20, [x1, #0]\n"
      "ldp x21, x22, [x1, #16]\n"
      "ldp x23, x24, [x1, #32]\n"
      "ldp x25, x26, [x1, #48]\n"
      "ldp x27, x28, [x1, #64]\n"
      "ldp x29, x30, [x1, #80]\n"
      "ret\n");
}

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
  const uintptr_t stack_top =
      reinterpret_cast<uintptr_t>(f->stack_.data() + f->stack_.size());
  f->context_.sp = stack_top & ~uintptr_t{15};
  f->context_.x19_x30[11] = reinterpret_cast<uintptr_t>(&Fiber::Trampoline);
  return f;
}

void Fiber::Trampoline() {
  Fiber* f = tls_current_;
  assert(f && f->entry_);
  f->entry_(f->arg_);
  // A fiber entry must explicitly switch back to its scheduler; returning
  // would leave no valid continuation on this newly-created stack.
  std::abort();
}

void Fiber::SwitchTo(Fiber* target) {
  assert(target && "SwitchTo requires a valid target fiber");
  Fiber* from = tls_current_;
  assert(from && "ConvertCurrentThread must be called before SwitchTo");
  tls_current_ = target;
  rex_fiber_swap(&from->context_, &target->context_);
}

void Fiber::Destroy() {
  if (is_thread_fiber_) {
    tls_current_ = nullptr;
  } else {
    assert(this != tls_current_ && "Destroy called on the currently running fiber");
  }
  delete this;
}

}  // namespace rex::thread

#endif  // REX_PLATFORM_ANDROID && REX_ARCH_ARM64
'''
# Make the assembly source a standalone C++ translation unit. The context type
# is private, so the assembly bridge takes opaque pointers instead.
android_cpp = android_cpp.replace(
    'extern "C" __attribute__((naked)) void rex_fiber_swap(Fiber::Context*, Fiber::Context*) {',
    'extern "C" __attribute__((naked)) void rex_fiber_swap(void*, void*) {'
)
android_cpp = android_cpp.replace(
    'extern "C" __attribute__((naked)) void rex_fiber_swap(void*, void*) {',
    'extern "C" __attribute__((naked)) void rex_fiber_swap(void*, void*) {'
)
(root / "src/core/fiber_android.cpp").write_text(android_cpp)
print("Applied Android AArch64 fiber backend")
# ReXGlue's POSIX memory backend uses this Android-only API-level query.
# The APK targets Android 11 (API 30) or newer, so the API-26 branch is
# guaranteed at compile time; avoid a nonexistent rex::GetAndroidApiLevel().
memory = root / "src/core/memory_posix.cpp"
ms = memory.read_text()
old_api = "if (rex::GetAndroidApiLevel() >= 26) {"
new_api = "if (__ANDROID_API__ >= 26) {"
assert ms.count(old_api) == 1, "memory_posix.cpp Android API-level check changed"
memory.write_text(ms.replace(old_api, new_api, 1))
print("Patched Android API-level check for API 30+")
# The v0.10.0 POSIX threading unit includes a project-local Android header
# that is not part of the pinned SDK. NDK provides the equivalent public API.
threading = root / "src/core/threading_posix.cpp"
ts = threading.read_text()
old_include = "#include <rex/main_android.h>"
new_include = "#include <android/api-level.h>"
assert ts.count(old_include) == 1, "threading_posix.cpp Android header include changed"
ts = ts.replace(old_include, new_include, 1)
old_level = "rex::GetAndroidApiLevel()"
new_level = "android_get_device_api_level()"
assert ts.count(old_level) == 1, "threading_posix.cpp Android API-level call changed"
threading.write_text(ts.replace(old_level, new_level, 1))
print("Patched Android threading to use NDK API-level API")
# Android bionic does not expose the robust-mutex API used by the Linux
# implementation. Use the portable std::mutex path on Android instead.
ts = threading.read_text()
robust_guards = [
    ("#if REX_PLATFORM_LINUX\n    // Use robust mutexes so waits can recover if owner thread terminates.",
     "#if REX_PLATFORM_LINUX && !REX_PLATFORM_ANDROID\n    // Use robust mutexes so waits can recover if owner thread terminates."),
    ("#if REX_PLATFORM_LINUX\n    auto native_mutex = static_cast<pthread_mutex_t*>(mutex_.native_handle());",
     "#if REX_PLATFORM_LINUX && !REX_PLATFORM_ANDROID\n    auto native_mutex = static_cast<pthread_mutex_t*>(mutex_.native_handle());"),
    ("#if REX_PLATFORM_LINUX\n        auto native_mutex = static_cast<pthread_mutex_t*>(handles[i]->mutex_.native_handle());",
     "#if REX_PLATFORM_LINUX && !REX_PLATFORM_ANDROID\n        auto native_mutex = static_cast<pthread_mutex_t*>(handles[i]->mutex_.native_handle());"),
]
for old_guard, new_guard in robust_guards:
    assert ts.count(old_guard) == 1, "threading_posix.cpp robust mutex guard changed"
    ts = ts.replace(old_guard, new_guard, 1)
threading.write_text(ts)
print("Disabled Linux robust-mutex extensions on Android")

# ReXGlue v0.10.0 currently treats every non-Windows/non-Apple target as
# desktop Linux in its SDL window backend. Android uses SDL's native window;
# it must not include X11 headers or compile the XCB/Wayland surface backend.
ui_cmake = root / "src/ui/CMakeLists.txt"
uc = ui_cmake.read_text()
old_platform = """elseif(APPLE)
    set(REXUI_PLATFORM_SOURCES
        surface_mac.cpp
    )
else()
    set(REXUI_PLATFORM_SOURCES
        surface_gnulinux.cpp
    )
endif()"""
new_platform = """elseif(APPLE)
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
assert uc.count(old_platform) == 1, "ReXGlue UI platform source selection changed"
uc = uc.replace(old_platform, new_platform, 1)
ui_cmake.write_text(uc)

window = root / "src/ui/window_sdl.cpp"
ws = window.read_text()
old_include = """#elif REX_PLATFORM_MAC
#include <CoreFoundation/CoreFoundation.h>
#include <SDL3/SDL_metal.h>

#include <rex/ui/surface_mac.h>
#else
#include <X11/Xlib-xcb.h>
#include <rex/ui/surface_gnulinux.h>
#endif"""
new_include = """#elif REX_PLATFORM_MAC
#include <CoreFoundation/CoreFoundation.h>
#include <SDL3/SDL_metal.h>

#include <rex/ui/surface_mac.h>
#elif REX_PLATFORM_LINUX
#include <X11/Xlib-xcb.h>
#include <rex/ui/surface_gnulinux.h>
#endif"""
assert ws.count(old_include) == 1, "ReXGlue SDL window platform includes changed"
ws = ws.replace(old_include, new_include, 1)
old_surface = """#else
  SDL_PropertiesID props = SDL_GetWindowProperties(sdl_window_);
  if (allowed_types & Surface::kTypeFlag_WaylandSurface) {"""
new_surface = """#elif REX_PLATFORM_LINUX
  SDL_PropertiesID props = SDL_GetWindowProperties(sdl_window_);
  if (allowed_types & Surface::kTypeFlag_WaylandSurface) {"""
assert ws.count(old_surface) == 1, "ReXGlue SDL window surface backend changed"
ws = ws.replace(old_surface, new_surface, 1)
window.write_text(ws)
print("Excluded desktop X11/Wayland surface backend from Android UI build")

# REX_PLATFORM_LINUX is also true on Android; X11 is only for GNU/Linux.
ws = window.read_text()
assert ws.count("#elif REX_PLATFORM_LINUX") == 2, "Expected two GNU/Linux-only SDL window branches"
ws = ws.replace("#elif REX_PLATFORM_LINUX", "#elif REX_PLATFORM_GNU_LINUX")
window.write_text(ws)
print("Restricted X11 SDL window code to GNU/Linux (not Android)")

# ReXGlue v0.10.0 references AndroidNativeWindowSurface from the Vulkan
# presenter, but the pinned SDK tag does not ship its declaration or SDL
# window adapter. Supply the small SDL3/ANativeWindow bridge required by the
# already-present VK_ANDROID_surface path.
android_surface_header = root / "include/rex/ui/surface_android.h"
android_surface_header.write_text(r"""#pragma once

#include <android/native_window.h>

#include <rex/ui/surface.h>

namespace rex::ui {

class AndroidNativeWindowSurface final : public Surface {
 public:
  explicit AndroidNativeWindowSurface(ANativeWindow* window) : window_(window) {
    if (window_) {
      ANativeWindow_acquire(window_);
    }
  }

  ~AndroidNativeWindowSurface() override {
    if (window_) {
      ANativeWindow_release(window_);
    }
  }

  TypeIndex GetType() const override { return kTypeIndex_AndroidNativeWindow; }
  ANativeWindow* window() const { return window_; }

 protected:
  bool GetSizeImpl(uint32_t& width_out, uint32_t& height_out) const override {
    if (!window_) {
      width_out = height_out = 0;
      return false;
    }
    width_out = static_cast<uint32_t>(ANativeWindow_getWidth(window_));
    height_out = static_cast<uint32_t>(ANativeWindow_getHeight(window_));
    return width_out != 0 && height_out != 0;
  }

 private:
  ANativeWindow* window_ = nullptr;
};

}  // namespace rex::ui
""")

ws = window.read_text()
android_include = """#if REX_PLATFORM_ANDROID
#include <rex/ui/surface_android.h>
#endif
"""
if android_include not in ws:
    include_anchor = '#include <rex/ui/window_sdl.h>\n'
    assert ws.count(include_anchor) == 1, "window_sdl.h include anchor changed"
    ws = ws.replace(include_anchor, include_anchor + "\n" + android_include, 1)

old_android_branch = """#elif REX_PLATFORM_GNU_LINUX
  SDL_PropertiesID props = SDL_GetWindowProperties(sdl_window_);
  if (allowed_types & Surface::kTypeFlag_WaylandSurface) {"""
new_android_branch = """#elif REX_PLATFORM_ANDROID
  SDL_PropertiesID props = SDL_GetWindowProperties(sdl_window_);
  if (allowed_types & Surface::kTypeFlag_AndroidNativeWindow) {
    auto* native_window = static_cast<ANativeWindow*>(
        SDL_GetPointerProperty(props, SDL_PROP_WINDOW_ANDROID_WINDOW_POINTER, nullptr));
    if (native_window) {
      return std::make_unique<AndroidNativeWindowSurface>(native_window);
    }
  }
#elif REX_PLATFORM_GNU_LINUX
  SDL_PropertiesID props = SDL_GetWindowProperties(sdl_window_);
  if (allowed_types & Surface::kTypeFlag_WaylandSurface) {"""
assert ws.count(old_android_branch) == 1, "SDL Android surface insertion point changed"
ws = ws.replace(old_android_branch, new_android_branch, 1)
window.write_text(ws)
print("Added missing Android ANativeWindow Vulkan surface adapter")







# ReXGlue v0.10.0 declares Android content-URI helpers and calls the file
# descriptor opener from mapped_memory_posix.cpp, but the Android implementation
# is absent from this tag. Provide the safe no-JNI fallback: ordinary filesystem
# paths continue to work; content:// URIs are identified but not opened here.
filesystem_android = root / "src/core/filesystem_android.cpp"
filesystem_android.write_text(r'''#include <rex/platform.h>
#if REX_PLATFORM_ANDROID

#include <rex/filesystem.h>

#include <string_view>

namespace rex::filesystem {

void AndroidInitialize() {}

void AndroidShutdown() {}

bool IsAndroidContentUri(const std::string_view source) {
  return source.starts_with("content://");
}

int OpenAndroidContentFileDescriptor(const std::string_view uri,
                                     const char* mode) {
  (void)uri;
  (void)mode;
  return -1;
}

}  // namespace rex::filesystem

#endif  // REX_PLATFORM_ANDROID
''')
core_cmake = cmake.read_text()
android_source_anchor = 'if(ANDROID)\n    target_sources(rexcore PRIVATE fiber_android.cpp)'
assert core_cmake.count(android_source_anchor) == 1, "Android core source insertion point changed"
core_cmake = core_cmake.replace(
    android_source_anchor,
    'if(ANDROID)\n    target_sources(rexcore PRIVATE fiber_android.cpp filesystem_android.cpp)',
    1,
)
cmake.write_text(core_cmake)
print("Added missing Android content-URI filesystem symbols")
