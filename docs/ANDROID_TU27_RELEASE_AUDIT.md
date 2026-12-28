# Android TU27 v0.6.0 release audit

This audit records the source state used for the Android arm64 release build.

- Trainer: trainer implementation and menu sources are absent from the release source tree; do not reintroduce them.
- Cutscene audio: the pinned ReXGlue v0.10.0 integration patch defines `xma_flush_tail` enabled by default. The implementation flushes the final carried XMA samples when a context is kicked with no input remaining, preventing cutscene channels from ending short.
- Android performance: the release source already enables the Android renderer's two frame-record workers, big-core affinity for renderer/record workers, mobile texture rechecks, and mobile buffer-cache budget. The Android game code is compiled for armv8.2-a with LSE/RCpc/dotprod and local symbol binding. These settings are retained rather than applying unmeasured changes that could regress rendering or stability.

This is a source/build audit only. Actual gameplay audio and frame-rate validation still requires running the APK on device.
