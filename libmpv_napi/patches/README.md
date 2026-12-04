# Upstream Native Patches & Rebuild Guide (`libmpv` / `FFmpeg` / `dav1d` / `libplacebo`)

Because `libmpv_napi/src/main/cpp/mpv-sdk/` and `ffmpeg-sdk/` are gitignored out-of-tree binaries (built via [`mpv-ohos/libmpv-ohos-build`](https://github.com/mpv-ohos/libmpv-ohos-build), see `libmpv_napi/AGENTS.md §4`), all native source changes required by this PR are exported here as clean `git apply` patches matching `libmpv-ohos-build/patches/<dep>/`.

> **Graceful degradation**: Even before rebuilding `libmpv.so.2`, the ArkTS + `libmpv_napi` C++ code in this PR builds and runs cleanly against an older `libmpv.so.2` (`vo=ohos-direct,gpu-next` falls back to `gpu-next`; FASTKit uses runtime `dlopen`). Rebuilding with the patches below unlocks the full QoS, Maleoon HEBC, `vo_ohos_direct`, `OH_MD_KEY_FRAME_RATE`, `dav1d` `max_frame_delay`, and optional PGO + ThinLTO gains.

---

## 1. Patch Inventory & Base Revisions

Base checkout from `mpv-ohos/libmpv-ohos-build`:

| Directory | Base Commit / Tag | Patch File | What It Changes |
| :--- | :--- | :--- | :--- |
| `libmpv/ffmpeg` | `7dddf74` (`feat-ohos-n8.0`) | `ffmpeg/01-ohos-perf-qos-dav1d-fps.patch` | Pass `OH_MD_KEY_FRAME_RATE` to OHCodec VDEC (`ohdec.c`); raise `dav1d` `max_frame_delay` to `5` on `>=1440p` AV1 (`libdav1d.c`); set `QOS_USER_INTERACTIVE` on FFmpeg frame & slice worker threads (`pthread_frame.c`, `slicethread.c`). |
| `libmpv/dav1d` | `42b2b24` (`1.5.1`) | `dav1d/01-ohos-worker-qos.patch` | Set `QOS_USER_INTERACTIVE` on `dav1d_worker_task` (`src/thread_task.c`). |
| `libmpv/libplacebo` | `cee9b07` (`v7.360.1` + existing `libmpv-ohos-build` patches) | `libplacebo/99-ohos-maleoon-hebc.patch` | Omit `VK_IMAGE_USAGE_STORAGE_BIT` from Vulkan swapchain creation on `__OHOS__` (`src/vulkan/swapchain.c`) so Huawei Maleoon GPUs keep HEBC lossless framebuffer compression enabled for both SDR RGBA8 and 10-bit HDR swapchains. |
| `libmpv/mpv` | `6edeee0` (`feat-ohos-0.41.0`) | `mpv/01-ohos-perf-qos-and-direct-vo.patch` | Set `SET_SOURCE_TYPE=OH_SURFACE_SOURCE_VIDEO` & `OH_SCALING_MODE_SCALE_TO_WINDOW_V2` (`ohos_common.c`); add `OH_QoS_SetThreadQoS` on `vo_thread` (`vo.c`), `core_thread` (`client.c`), `ao_ohaudio` callback (`ao_ohaudio.c`), `demux_thread` (`demux.c`); register zero-GPU direct output backend `vo_ohos_direct.c` (NV12/P010 NEON packer, HiSilicon gralloc stride/UV quirks, geometry guard); link `qos` & `hilog_ndk.z` (`meson.build`). Note: deliberately does **not** call `SET_BUFFER_GEOMETRY` in `vulkan/context_ohos.c` (avoids BufferQueue lock on rotation). |

---

## 2. Standard Rebuild Steps (WSL / macOS / Linux)

Assuming `$BUILD_ROOT` is your `libmpv-ohos-build` checkout (already downloaded & patched via `./download.sh && ./patch.sh`) and `$TUDOUPI` is this repo:

### Step 1 — Apply the patches

```bash
# Apply directly to each sub-repo inside $BUILD_ROOT/libmpv/
git -C "$BUILD_ROOT/libmpv/ffmpeg"     apply "$TUDOUPI/libmpv_napi/patches/ffmpeg/01-ohos-perf-qos-dav1d-fps.patch"
git -C "$BUILD_ROOT/libmpv/dav1d"      apply "$TUDOUPI/libmpv_napi/patches/dav1d/01-ohos-worker-qos.patch"
git -C "$BUILD_ROOT/libmpv/libplacebo" apply "$TUDOUPI/libmpv_napi/patches/libplacebo/99-ohos-maleoon-hebc.patch"
git -C "$BUILD_ROOT/libmpv/mpv"        apply "$TUDOUPI/libmpv_napi/patches/mpv/01-ohos-perf-qos-and-direct-vo.patch"
```

*(Alternatively, copy `ffmpeg/`, `dav1d/`, `libplacebo/`, `mpv/` into `$BUILD_ROOT/patches/` before running `./patch.sh` on a fresh checkout.)*

### Step 2 — Link `-lqos` when configuring FFmpeg

Because `libdav1d.a` now calls `OH_QoS_SetThreadQoS`, add `--extra-libs="-lqos"` to `$BUILD_ROOT/scripts/ffmpeg.sh` (right next to `--extra-ldflags="-L$DEST/lib"`), otherwise FFmpeg's `configure` check for `dav1d >= 0.5.0` will fail linking `OH_QoS_SetThreadQoS`.

### Step 3 — Rebuild in dependency order

```bash
cd "$BUILD_ROOT"
./scripts/dav1d.sh clean      && ./scripts/dav1d.sh build
./scripts/ffmpeg.sh clean     && ./scripts/ffmpeg.sh build
./scripts/libplacebo.sh clean && ./scripts/libplacebo.sh build
./scripts/mpv.sh clean        && ./scripts/mpv.sh build
```

> **macOS host note**: Always run builds through `./scripts/*.sh` (which sources `env.sh` and pins `PKG_CONFIG_LIBDIR` to the OHOS NDK sysroot). Verify there are no leaked host symbols:
> ```bash
> $OHOS_NDK_HOME/native/llvm/bin/llvm-nm -D --undefined-only "$BUILD_ROOT/libmpv/arm64-build/libmpv.so" | grep -i jpeg
> # Must print nothing
> ```

### Step 4 — Sync outputs back into Tudoupi

```bash
DEST="$BUILD_ROOT/libmpv/arm64-build"

cp -f "$DEST/libmpv.so" \
      "$TUDOUPI/libmpv_napi/src/main/cpp/mpv-sdk/lib/arm64-v8a/libmpv.so.2"

for lib in libavformat.a libavcodec.a libavutil.a libswresample.a libdav1d.a; do
  cp -f "$DEST/lib/$lib" \
        "$TUDOUPI/libmpv_napi/src/main/cpp/ffmpeg-sdk/lib/arm64-v8a/$lib"
done

# Force Hvigor/CMake to repackage the new libmpv.so.2 (avoids stale ProcessLibs cache)
find "$TUDOUPI/libmpv_napi/build" "$TUDOUPI/entry/build" -name "libmpv.so.2" -delete 2>/dev/null || true
touch "$TUDOUPI/libmpv_napi/src/main/cpp/player_napi.cpp"
```

---

## 3. Optional: Real-Device PGO + ThinLTO Rebuild (Extra Soft-Decode Boost)

On devices without VP9/AV1 hardware decoders (e.g., Kirin 9020 / Mate 70 Pro+), real-device PGO + ThinLTO further accelerates 4K60 10-bit VP9/AV1 soft-decode (and shrinks `libmpv.so` by ~4 MB via ThinLTO dead-code stripping):

1. **Stage 1 (Profile generation)**:
   - Compile `dav1d`, `FFmpeg`, and `mpv` with `-fprofile-generate` and link `$OHOS_NDK_HOME/native/llvm/lib/clang/<ver>/lib/aarch64-linux-ohos/libclang_rt.profile.a` (pass via `--extra-libs="-lqos $PROFILE_RT"` for FFmpeg; disable LTO for Stage 1).
   - Flush counters from inside the signed app to `/data/storage/el2/base/cache/pgo_mpv.profraw.tmp`, `chmod(..., 0664)`, atomic `rename` to `pgo_mpv.profraw`.
   - Play ~20 s of 4K60 HDR VP9 (and optionally ~15 s of AV1), then pull & merge:
     ```bash
     hdc file recv /data/app/el2/100/base/com.cex.tudoupi/cache/pgo_mpv.profraw ./pgo_mpv.profraw
     llvm-profdata merge -output=./mpv.profdata ./pgo_mpv.profraw
     ```
2. **Stage 2 (Optimized build)**:
   - Remove the temporary flush hook and `libclang_rt.profile.a`.
   - Rebuild `dav1d` and `mpv` with `-Db_lto=true -Db_lto_mode=thin` (note: do **not** put `-flto=thin` in crossfile `c_args` or Meson's `.S` assembler probes will misdetect `.func`) and `-fprofile-use=<path>/mpv.profdata -Wno-profile-instr-unprofiled -Wno-profile-instr-out-of-date`.
   - Rebuild `FFmpeg` keeping `--cpu=armv8-a` (for full arm64-v8a device compatibility; runtime `av_cpu_flags` still enables NEON/DOTPROD/I8MM/SVE asm), plus `--enable-lto=thin --ar="$AR" --ranlib="$RANLIB" --nm="$NM" --extra-cflags="-I$DEST/include -O3 -fprofile-use=<path>/mpv.profdata -Wno-profile-instr-unprofiled -Wno-profile-instr-out-of-date" --extra-libs="-lqos"`.
   - Verify no `__llvm_prf` sections remain via `llvm-readelf -S libmpv.so | grep __llvm_prf`, then sync as in Step 4 above.
