# 鸿蒙（HarmonyOS）原生音视频与渲染性能优化实战手册

> 本文档沉淀自 **Tudoupi（libmpv + FFmpeg + dav1d + libplacebo + ArkUI/ArkWeb）** 在 **HUAWEI Mate 70 Pro+（Kirin 9020 / Maleoon 920C / 1600-nit LTPO HDR 屏 / HarmonyOS 7）** 上的多轮真机调优与踩坑实录，面向所有鸿蒙原生播放器、音视频引擎、FFmpeg/libmpv 移植及混合 Web+原生项目直接复用。

---

## 一、全链路优化全景与目标原则

在麒麟 + Maleoon + HarmonyOS（RenderService / DPU / HWC）架构下，视频卡顿与高功耗通常不是单一环节导致，而是**解码、渲染、合成、网络、线程调度、WebView/框架噪声**六层叠加的结果。优化必须遵循三条铁律：

1. **能走硬件绝不走 GPU，能走 DPU/HWC 合成绝不触发 RenderService GPU 合成**；
2. **软解线程与渲染像素密度按片源规格动态分档**，不拿 4K60 的激进配置去烤 720p/1080p，也不拿通用配置去硬扛 4K60 HDR；
3. **一切以真机 `hidumper` + `hilog` + 分线程 `top` 数据为准**，绝不凭直觉假设（例如 4K60 P010 绕过 GPU 反而更慢的经典反直觉结论，见第三节）。

```mermaid
flowchart LR
    A["网络流 / SABR / HLS<br/>C++ librcp_c + 6s首包超时"] --> B["Demuxer<br/>QOS_USER_INITIATED<br/>35s/160MiB预读"]
    B --> C{"解码路由"}
    C -->|"H.264 / HEVC"| D["OHCodec 零拷贝硬解<br/>透传 OH_MD_KEY_FRAME_RATE"]
    C -->|"VP9 / AV1 <=1080p SDR"| E["FFmpeg/dav1d 软解<br/>QOS_USER_INTERACTIVE<br/>4线程 + PGO/LTO"]
    C -->|"VP9 / AV1 >=1440p 或 HDR"| F["FFmpeg/dav1d 高规软解<br/>8线程 + skiploopfilter=nonkey<br/>dav1d max_frame_delay=5 + PGO/LTO"]
    D --> G["vo=gpu-next (Vulkan)<br/>HEBC压缩 + DPU硬件缩放"]
    E --> H["vo=ohos-direct (零GPU)<br/>NV12直出 + 可接VPE超分"]
    F --> I["vo=gpu-next (Vulkan 10-bit)<br/>HEBC + dumb-mode + clip直通HDR"]
    G --> J["DPU / HWC 100% device composition<br/>LTPO displaySync 零回调控帧"]
    H --> J
    I --> J
```

---

## 二、GPU / Vulkan / HWC 显示合成优化（Maleoon & RenderService）

### 2.1 开启 Maleoon HEBC 硬件无损帧缓冲压缩（关键）

- **问题**：`libplacebo` 在创建 Vulkan Swapchain 时默认附带可选标志 `VK_IMAGE_USAGE_STORAGE_BIT`。在华为 Maleoon GPU 上，只要 Swapchain 请求了 `STORAGE_BIT`，驱动会**禁用 HEBC（Huawei Enhanced Bandwidth Compression）无损帧缓冲压缩**，导致整帧显存读写与 DPU 扫描带宽暴涨，且极易引发高负载掉帧。
- **解法**：在 `libplacebo/src/vulkan/swapchain.c` 的 `update_swapchain_info()` 中，鸿蒙平台直接剔除 `VK_IMAGE_USAGE_STORAGE_BIT`：
  ```c
  VkImageUsageFlags req_flags = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT |
                                VK_IMAGE_USAGE_TRANSFER_DST_BIT;
  #ifdef __OHOS__
  // Maleoon GPU: STORAGE_BIT 会禁用 HEBC 无损压缩（SDR RGBA8 与 10-bit HDR 均支持 HEBC）
  VkImageUsageFlags opt_flags = 0;
  #else
  VkImageUsageFlags opt_flags = VK_IMAGE_USAGE_STORAGE_BIT;
  #endif
  ```
- **收益**：Swapchain 全程保持 HEBC 硬件压缩直至 HWC/DPU，4K60 HDR 10-bit 场景仍可稳定走 **100% HWC `device composition`**。

### 2.2 马良 GPU（Maleoon）10-bit HDR 直通、带宽减半与轻量化管线（`gpu-next`）

> 依据鸿蒙官方《马良 GPU 渲染优化》（`bpta-maleoon-gpu-best-practices`）：**明确不推荐在 Maleoon 上使用 `R16G16B16A16` / `R32*` 高位宽浮点格式**（如 `vo_gpu_next` 在 HDR 下默认 `fbo-format=auto` 会选 `rgba16hf` 64-bit/像素），推荐直接使用 **`A2B10G10R10_UNORM_PACK32`（`rgb10_a2`，32-bit/像素）**，片外显存带宽直接减半；同时应尽可能合并 Pass、降低 Fragment Shader 复杂度。

1. **真 HDR 直通核心机制（避坑“开 HDR 后画面发黑/极暗”）**：
   - 鸿蒙 Maleoon Vulkan WSI 仅对外暴露 SDR Swapchain colorspace，但 Swapchain 纹理仍为 10-bit `A2B10G10R10` 且底层挂载在同一个 `OHNativeWindow` 上。
   - **正确组合**：开启 `target-colorspace-hint=yes`，并在 `vo_ohos_init` 给 `OHNativeWindow` 设置 `SET_SOURCE_TYPE = OH_SURFACE_SOURCE_VIDEO`，在 `vo_ohos_set_color()` 为 PQ/HLG 片源写入 `BT2020_PQ` + HDR10 元数据并返回 `true`；此时 `vo_gpu_next` 会将其识别为 `external_params` 绕过 Swapchain 的 SDR 色彩空间，把真实 PQ 信号直写入 10-bit Buffer，由 RenderService/HWC 按真 HDR 点亮屏幕（实测 `metadataType=2`, `displayNit=1318.7`）。
   - **踩坑教训**：早期打开 `target-colorspace-hint=yes` 后画面发黑，根因正是 `ohos_common.c` 的 `vo_ohos_init` **漏写了 `SET_SOURCE_TYPE = OH_SURFACE_SOURCE_VIDEO`**，导致系统没将该 Surface 送入 HDR 视频管线！
2. **播放器初始化推荐参数全集**（`player_napi.cpp` / `mpv_set_option_string`）：

| 参数 | 推荐值 | 作用与原理 |
| :--- | :--- | :--- |
| `target-colorspace-hint` | `yes` | 驱动 `OHNativeWindow` 原生 HDR 色彩空间与元数据直通 |
| `gpu-dumb-mode` | `yes` | **彻底禁用 `RGBA16F` 中间 FBO 与多 Pass**，让 YUV->BT.2020 PQ 单 Pass 直写 10-bit `A2B10G10R10` Swapchain（若业务需要高级着色器不能开 `gpu-dumb-mode`，则改用 `fbo-format=rgb10_a2` 将 FBO 带宽减半） |
| `tone-mapping` | `clip` | 关闭软件 Tone Mapping 着色器计算，交给屏幕硬件 HDR 管线映射 |
| `gamut-mapping-mode` | `clip` | 关闭默认 `perceptual` 重型 OkLab 色域映射，立省大量 Fragment 算力 |
| `hdr-compute-peak` | `no` | 关闭逐帧 Compute Shader 峰值亮度统计（避免触发额外 Pass 与同步） |
| `scale` / `cscale` / `dscale` | `bilinear` | 廉价双线性缩放，大幅降低转屏/全屏重建与片元采样开销 |
| `dither` / `deband` | `no` | 10-bit 管线免去抖动与去色带着色器开销 |
| `correct-downscaling` / `linear-downscaling` / `sigmoid-upscaling` | `no` | 关闭多采样/线性空间重型缩放管线 |
| `swapchain-depth` | `3` | 三缓冲 Swapchain，吸收 60fps 解码/呈现瞬时抖动 |
| `vulkan-queue-count` | `2` | 启用双队列，让纹理上传（transfer）与渲染呈现（graphics）并行 |
| `video-sync` / `framedrop` | `audio` / `vo` | 避免 `display-resample` 额外 GPU 工作；瞬时卡顿时按 VO 丢帧不积压音画延迟 |
| `vd-lavc-fast` / `vd-lavc-dr` | `yes` / `yes` | 启用 FFmpeg 快速解码路径与 Direct Rendering 减少内存拷贝 |

### 2.3 Vulkan 着色器与 `VkPipelineCache` 持久化（鸿蒙沙箱必踩坑）

- **问题**：鸿蒙应用沙箱默认**没有 `HOME` 和 `XDG_CACHE_HOME` 环境变量**。若不显式指定缓存目录，`libmpv` / `vo_gpu_next` 会静默跳过 `pl_cache` 磁盘持久化，导致**每次冷启动或切画质都重新编译 SPIR-V / Vulkan Pipeline**，造成起播卡顿与首秒掉帧。
- **解法**：从 ArkTS `UIAbilityContext.cacheDir` 拼接目录并显式传入：
  ```ts
  const shaderCacheDir = hostContext?.cacheDir ? `${hostContext.cacheDir}/mpv-shader-cache` : undefined;
  if (shaderCacheDir) {
    controller.setProperty('gpu-shader-cache-dir', shaderCacheDir);
  }
  ```

### 2.4 标记视频 Surface 与 Vulkan `SET_BUFFER_GEOMETRY` 避坑（必读！）

1. **NativeWindow 视频源属性配置**（`mpv/video/out/ohos_common.c`）：
   ```c
   OH_NativeWindow_NativeWindowHandleOpt(ctx->native_window, SET_SOURCE_TYPE,
                                         OH_SURFACE_SOURCE_VIDEO);
   OH_NativeWindow_NativeWindowSetScalingModeV2(ctx->native_window,
                                                OH_SCALING_MODE_SCALE_TO_WINDOW_V2);
   ```
2. **血泪大坑：严禁在 Vulkan `OHNativeWindow` 上手动调用 `SET_BUFFER_GEOMETRY`！**
   - **现象**：竖屏（`1316×740`）切全屏（`2832×1316`）后，视频画面**整体偏右且被放大裁切（只显示左上角）**，而 ArkUI 字幕却居中正常。
   - **根因**：一旦对 Vulkan 使用的 `OHNativeWindow` 调过 `SET_BUFFER_GEOMETRY(1316, 740)`，`OHNativeWindow` 就会把底层 `BufferQueue` 的缓冲分配尺寸锁死在旧竖屏尺寸；横屏旋转时 `VulkanSwapchainLayer` 收到 `VK_SUBOPTIMAL_KHR` 先于应用层 `onAreaChange` 自动重建 Swapchain，导致新 Swapchain 的 `imageExtent`（与 `damagesRect`）变成了 `2832×1316`，而实际分配出的 `OHNativeWindowBuffer` 仍是 `1316×740`！随后应用层再传 `2832×1316` 时 `libplacebo` 发现 `cur_width/cur_height` 已经相等便跳过重建，最终 `mpv` 按 `2832×1316` 视口（带左侧 `+245px` 黑边）画进 `1316×740` 物理缓冲，造成画面偏右且右下角被截断。
   - **正解**：**不要**在 Vulkan 后端调用 `SET_BUFFER_GEOMETRY`，让 `OHNativeWindow` 始终跟随 `XComponent` 自身的 `BufferQueue default-size` 原子变化，同时应用层传给 `ohos-surface-size` 的尺寸始终保持与 `XComponent` 物理尺寸一致（`<=1080p` 软解降带宽交给零 GPU 直出 `vo_ohos_direct` 单独处理）。

### 2.5 全屏/旋转动画 `resize()` 防抖（消除 300+ 掉帧峰值）

- **问题**：ArkUI 横竖屏旋转与全屏过渡动画期间，`XComponent.onSurfaceChanged` 会在 100ms 内连续发射 3~4 次中间过渡尺寸，导致 Vulkan Swapchain 被连续销毁重建 3 次（实测单次全屏切屏可引发 `+331` 帧瞬时掉帧）。
- **解法**：对 `resize(width, height)` 增加 **120ms 防抖定时器**（首帧尺寸立即生效，后续变更防抖合并；在 `release()` 时务必 `clearTimeout`）：
  ```ts
  if (this.appliedSurfaceWidth === 0 || this.appliedSurfaceHeight === 0) {
    this.syncEffectiveSurfaceSize();
    return;
  }
  if (this.resizeTimer >= 0) clearTimeout(this.resizeTimer);
  this.resizeTimer = setTimeout(() => {
    this.resizeTimer = -1;
    this.syncEffectiveSurfaceSize();
  }, 120);
  ```

### 2.6 确保命中 HWC 硬件合成的三大官方红线（防 HDR 被拖入 GPU 合成）

> 依据鸿蒙官方《自渲染图层未使用硬件合成问题分析》与《视频场景图层低功耗建议》：在 10-bit HDR 场景下，一旦 RenderService 放弃 HWC 硬件合成（`device composition`）而退回 GPU 合成，功耗和丢帧会成倍恶化。务必严守以下三条 UI/图层红线：

1. **同一界面自渲染 Surface 图层数不可超过 2 个**：最隐蔽的雷区是混合 App 里底层被盖住的 `Web` 组件仅设了 `.opacity(0)` 而 `.visibility` 仍是 `Visibility.Visible`——它在 RenderService 中依然占用一个独立自渲染图层！原生播放接管后必须切为 `Visibility.Hidden`（配合 `onInactive()`）。
2. **`XComponent` 严禁透明**：必须给视频 `XComponent` 及其容器设置显式不透明底色（如 `#000000`），避免透明混合打断 HWC 直通。
3. **避免视频区域上方常驻高斯模糊 / 毛玻璃控件**：带有 `blur` / `backdropBlur` 的播控浮层只要与视频区域重叠，就会强制触发 RenderService GPU 合成；全屏播放控件在隐藏态应彻底移除/不渲染，显示态尽量避免大面积实时模糊。
4. **验收必查**：播放时执行 `hdc shell "hidumper -s 10 -a 'allInfo'"`，核对视频 Surface 的合成类型为 `device composition` 而非 GPU 合成。

### 2.7 LTPO 自适应刷新率（零回调 `displaySync` 省电模式）

- **策略**：使用 `@kit.ArkGraphics2D` 的 `displaySync.create()` 动态下发 `ExpectedFrameRateRange`（如 24/30fps 视频设 `{min: 24/30, expected: 30, max: 60}`，60fps 视频设 `{min: 45, expected: 60, max: 60}`），让 LTPO 屏幕精准锁频而非一直跑 120Hz。
- **避坑**：**绝对不要注册 `sync.on('frame', ...)` 空回调！** 仅调用 `setExpectedFrameRateRange()` + `start()` 即可生效；注册帧回调会导致 ArkTS 主线程每帧被唤醒 60/120 次，平白消耗 CPU。

---

## 三、零 GPU 直出后端（`vo_ohos_direct`）与智能 VO 路由

### 3.1 实测决策矩阵：为什么不能“所有软解一刀切直出”

在 Mate 70 Pro+ 上实测对比自研零 GPU 直出后端 `vo_ohos_direct`（CPU NEON 打包 NV12/P010 -> `OHNativeWindow` DMA-BUF 直送 DPU）与 `vo=gpu-next`（Vulkan 10-bit HEBC）：

| 场景 | `vo=ohos-direct` 实测表现 | `vo=gpu-next` (Vulkan HEBC) 实测表现 | 最优选择 |
| :--- | :--- | :--- | :--- |
| **`<=1080p SDR` 软解（VP9/AV1）** | NV12 仅 3.1MB/帧，NEON 打包 ~0.8ms，**零 GPU 负载**，兼容 VPE 超分规格 | 需 Vulkan 上传+着色器渲染，存在 GPU 唤醒与功耗 | **`vo=ohos-direct,gpu-next`** |
| **`>=1440p` 或 HDR（如 4K60 VP9 10-bit）** | P010 高达 24.9MB/帧，CPU 打包耗时 **12~22.9ms/帧**；且 **DPU 拒收旋转 90° 的线性 4K P010 Buffer**，被迫退回 RenderService GPU 合成（`render_service` CPU 飙升至 **31~45.7%**） | 10-bit HEBC 硬件压缩 + **100% HWC `device composition`**，`render_service` 极低，4K60 HDR 实测稳态 **59.05~59.9 fps**，`displayNit=1318.7` | **`vo=gpu-next`** |
| **硬解（H.264 / HEVC）** | 不适用（硬解本身零拷贝） | `hwdec=ohcodec` 零拷贝直通 | **`hwdec=ohcodec` + `gpu-next`** |

**落地路由公式**：
- 仅当 **软件解码（VP9/AV1）且 非 HDR 且 分辨率 `<= 1080p`** 时启用 `vo=ohos-direct,gpu-next`；
- 其余（硬解、`>=1440p`、任意 HDR）统一走 `vo=gpu-next`。

### 3.2 鸿蒙 / 海思 Gralloc 与 `OHNativeWindow` 四大血泪坑（写直出 VO / 自定义 Native 渲染必看）

1. **绿屏/花屏坑：`OH_NativeBuffer_Plane` 的 `rowStride` 与 `columnStride` 互换**
   - 海思/OHOS 部分固件的 `OH_NativeBuffer_Planes` 返回值中，`rowStride` 填的是像素步长（如 `2`/`4`），而 `columnStride` 才是真正的行字节跨距（如 `7680`/`15360`）。
   - **修法**：判断两个字段，取 `>= min_y_stride` 的那个（都不满足则回退 `cfg.stride`），绝不能硬编码直接用 `rowStride`。
2. **偏色坑：UV 平面顺序（NV12 vs NV21）**
   - 不要假设 `planes[1]` 一定是 U；检查 `planes[2].offset < planes[1].offset` 以确认实际 UV 交错顺序。
3. **参数顺序坑：`GET_BUFFER_GEOMETRY` 是先高后宽！**
   - `OH_NativeWindow_NativeWindowHandleOpt(win, GET_BUFFER_GEOMETRY, &cur_h, &cur_w)` 的出参顺序是 **`height` 在前、`width` 在后**（而 `SET_BUFFER_GEOMETRY` 却是 `width` 在前、`height` 在后）。写反必导致几何校验错乱。
4. **崩溃坑（`SIGSEGV`）：ArkUI `XComponent` 旋转 resize 会覆盖 `SET_BUFFER_GEOMETRY`**
   - 屏幕旋转时，ArkUI 框架会私下把 `OHNativeWindow` 的几何尺寸改回屏幕尺寸（如 `2832×1316` = 11.37MB），此时若直出 VO 仍按 4K（`3840×2160`）往 `RequestBuffer` 拿到的 Buffer 写入像素，必定越界触发 `SIGSEGV`。
   - **修法**：每次 `RequestBuffer` 前先 `GET_BUFFER_GEOMETRY` 比对，不符则重新 `SET_BUFFER_GEOMETRY`；拿到 `NativeWindowBuffer` 后再次校验 `cfg.width >= mpi->w && cfg.height >= mpi->h && cfg.format == configured_fmt`，不符则立刻 `AbortBuffer`、恢复几何与格式后重试（最多 4 次）。

### 3.3 华为 VPE 细节增强（超分）精准门控

- VPE 细节增强 `HIGH` 档官方规范：**仅支持 SDR + NV12/NV21 + 宽高区间 `[512, 2000]`**。
- **门控规则**：
  ```ts
  srAllowed = !isHdr && (h === 0 || (h >= 512 && h <= 2000 /* 实践按 <=1080p */)) && (!isSoftDecode || preferDirectVo);
  ```
- 对 `>=1440p` 或 HDR 片源直接跳过超分建链（避免起播期无效初始化与报错）；同时兼容部分固件版本 `VPE: isInterfaceEnable=0` 的场景，静默回退直连渲染不阻塞播放。

---

## 四、CPU 解码与系统级调度优化（FFmpeg / dav1d / OHCodec / QoS / FASTKit）

### 4.1 OHCodec 硬解透传帧率

在 `ffmpeg/libavcodec/ohdec.c` 的 `oh_decode_set_format()` 中写入 `OH_MD_KEY_FRAME_RATE`：
```c
if (avctx->framerate.num > 0 && avctx->framerate.den > 0) {
    double fps = av_q2d(avctx->framerate);
    if (fps > 1.0 && fps <= 240.0) {
        OH_AVFormat_SetDoubleValue(format, OH_MD_KEY_FRAME_RATE, fps);
    }
}
```
帮助系统硬件解码器（VDEC）精准分配时钟频率与功耗预算。

### 4.2 软解双档线程数与选择性 `skiploopfilter`

- **问题**：线程过多在 720p/1080p 下反而加剧跨核同步与缓存失效、拉高核温；线程过少又扛不住 4K60 软解。
- **双档策略**：
  - 定义高规格流：`height >= 1440 || fps >= 50`
  - **高规格流**：`vd-lavc-threads = 8`（12 核设备留出 4 核给音频/RenderService/合成/网络），`vd-lavc-skiploopfilter = nonkey`（仅跳过非关键帧去块滤波，在极小画质代价下显著降低 4K60 VP9 CPU 负载）
  - **常规流（`<=1080p @ <=30fps`）**：`vd-lavc-threads = 4`（`<=6` 核设备给 `3`），`vd-lavc-skiploopfilter = default`（保留 100% 完整画质，省电降温）

### 4.3 `dav1d` 高分辨率 AV1 帧级并行度提升与 `filmgrain` 避坑

1. **放宽 `max_frame_delay`**：`dav1d` 默认查表在 6~9 线程时将 `max_frame_delay` 限制在 `3` 帧，4K AV1 复杂参考帧场景易出现单帧长尾卡顿。在 `ffmpeg/libavcodec/libdav1d.c` 中针对高分辨率放宽至 `5` 帧：
   ```c
   #if FF_DAV1D_VERSION_AT_LEAST(6,0)
   if (!s.max_frame_delay && !(c->flags & AV_CODEC_FLAG_LOW_DELAY) &&
       s.n_threads >= 6 && (c->width >= 2000 || c->height >= 1400)) {
       s.max_frame_delay = FFMIN(s.n_threads, 5);
   }
   #endif
   ```
2. **AV1 10-bit 胶片颗粒（`filmgrain`）处理与避坑**：
   - `libdav1d` 默认在 CPU 上合成 AV1 胶片颗粒，对带颗粒的 AV1 HDR 片源会额外吃掉约 **15%~30% CPU**。
   - **重要避坑**：**不要**在 `libmpv` 中全局设置 `vd-lavc-o=filmgrain=0`！因为 `filmgrain` 是 `libdav1d` 专属 `AVOption`，VP9/H.264/HEVC 解码器会拒绝该参数导致报错。
   - **正确做法**：
     - 使用 `vo=gpu-next` 时，其已声明 `VO_CAP_FILM_GRAIN`，`vd_lavc` 会自动以 side-data 导出颗粒而非在 `libdav1d` 里跑 CPU 合成；
     - 若项目使用不支持 `VO_CAP_FILM_GRAIN` 的渲染器（或直接调用 FFmpeg `libdav1d` API），则**仅在检测到 `codec_id == AV_CODEC_ID_AV1` 时**对单个 `AVCodecContext` 局部传入 `filmgrain=0`。

### 4.4 HarmonyOS 线程 QoS 分级标注（`libqos.z.so` — 核心坑：不继承子线程！）

> **鸿蒙官方《QoS 开发指导》/《高负载场景线程优先级设置》最易踩的坑**：`OH_QoS_SetThreadQoS()` **只对调用线程自身生效，绝不会自动继承给 `pthread_create` 出来的子线程！** 只在业务外层 NAPI 线程（如 `commandThread`）调一次 QoS，底层 `FFmpeg` / `dav1d` / `mpv` 内部创建的真正算力线程依然会被大中小核调度器扔到小核导致掉帧或断音。

必须在**每个真正干活的子线程入口**引入 `<qos/qos.h>` 并按关键度分层标注：

| 线程位置 | 文件 | QoS 等级 | 备注 |
| :--- | :--- | :--- | :--- |
| FFmpeg 帧级解码工作线程 | `ffmpeg/libavcodec/pthread_frame.c` | `QOS_USER_INTERACTIVE` | 核心热点（VP9/软件解码） |
| FFmpeg Slice 工作线程 | `ffmpeg/libavutil/slicethread.c` | `QOS_USER_INTERACTIVE` | 核心热点 |
| dav1d AV1 解码工作线程 | `dav1d/src/thread_task.c` | `QOS_USER_INTERACTIVE` | 链接时需带 `-lqos` |
| mpv 视频输出渲染线程 | `mpv/video/out/vo.c` (`vo_thread`) | `QOS_USER_INTERACTIVE` | Vulkan 渲染与上屏主循环 |
| mpv 核心播放线程 | `mpv/player/client.c` (`core_thread`) | `QOS_USER_INTERACTIVE` | 音画同步核心 |
| OHAudio 音频写入回调线程 | `mpv/audio/out/ao_ohaudio.c` | `QOS_USER_INTERACTIVE` | 用 `static _Thread_local bool` 保证每线程仅调用一次 |
| 直出渲染线程 | `mpv/video/out/vo_ohos_direct.c` | `QOS_USER_INTERACTIVE` | 保障零 GPU 上屏准时 |
| mpv 解复用线程 | `mpv/demux/demux.c` (`demux_thread`) | `QOS_USER_INITIATED` | IO 密集，略低于渲染/解码，避免抢占大核 |
| NAPI 命令分发线程 | `libmpv_napi/.../player_napi.cpp` | `QOS_USER_INTERACTIVE` | 避免 ArkTS 控制指令抖动 |

### 4.5 硬件客观上限与产品默认档位策略参考

- 在没有 VP9/AV1 硬件解码器的机型（如 Kirin 9020 仅支持 H.264/HEVC 硬解）上，**10-bit HDR 软解的 CPU 计算量约为 8-bit SDR 的 2 倍**。
- 做完本手册全部优化后，Mate 70 Pro+ 上 4K60 HDR（VP9 10-bit）可稳定逼近满帧（59.05~59.9fps）；但在老款或中端无硬解机型上，若 4K60 HDR 仍触及 SoC 散热/算力天花板，产品默认画质策略可优雅降档至 **`1080p60 HDR` / `1440p60 HDR` / `2160p30 HDR`**，兼顾真 HDR 观感与零掉帧体验。

### 4.6 华为 FASTKit 场景性能提示（动态 `dlopen` 兼容方案）

- 通过 `dlopen("libscheduling_optimization.z.so", RTLD_NOW | RTLD_LOCAL)` 动态解析 `HMS_FAST_PerfHintConfigBuilder_*` 与 `HMS_FAST_SchedulingOptimization_PerfHint`（API 26+，老系统无此库时自动降级跳过，不引入硬链接依赖）。
- 场景枚举：`MEDIA_PLAYBACK = 8`（常规播放）、`MEDIA_ENCODING_AND_DECODING = 9`（高规格软解）。
- **注意平台流控限制**：`DURATION_LONG = 3` 最长生效 60s，且两次触发最小间隔 `> 180s`（代码侧用单调时钟做 `185000ms` 节流保护）。

---

## 五、网络流媒体、混合架构减负与 libmpv 关键避坑

### 5.1 C++ 原生流桥接（绕过 JS 桥与本地代理）

- 通过 `mpv_stream_cb_add_ro` 注册自定义协议（如 `ypstream://`），由 C++ 层直接驱动 `librcp_c`（HarmonyOS RemoteCommunicationKit）发起并发 Range 拉流或二进制 POST（如 SABR/UMP），写入无锁/环形缓冲 `PushStreamSource` 喂给 FFmpeg/mpv，彻底消除 ArkTS <-> C++ 大块二进制拷贝与 loopback HTTP 代理开销。
- 预读缓冲调大：`demuxer-readahead-secs=35`、`demuxer-max-bytes=160MiB`，抗住高码率 4K60 瞬时网络波动。
- **死 Keep-Alive 防卡死**：在 `librcp_c` 流式传输等待循环里增加 **6s 首包超时**（`!statusReceived && bytesReceived == 0` 超过 6s 主动取消并重试），彻底解决 VPN/代理节点切换后死 TCP 连接傻等 45s 才报错的问题。

### 5.2 混合 WebView + 原生播放器：彻底冻结隐藏的 ArkWeb

- **问题**：很多音视频 App 用 WebView 承载页面、原生播放器接管视频，但仅仅把 `Web` 盖在底层（`opacity(0)` 或被遮挡）时，ArkWeb 渲染进程依然在后台跑 JS 动画、DOM 合成与定时轮询，白白吃掉 10~30% CPU 并干扰 RenderService。
- **三件套根治方案**：
  1. 原生接管播放期间，将 `Web` 组件设为 `Visibility.Hidden`（注意不要 `Visibility.None` 避免卸载上下文）；
  2. 同步调用 `webController.onInactive()` 挂起 ArkWeb 渲染进程与定时器；
  3. 停掉高频 JS 轮询（如播放器状态读取），仅在按需拉字幕、跳转路由等明确交互时临时 `onActive()` 唤醒，用完立即重新冻结。
- **外围降频**：默认关闭非必要的后台直链探测任务；将 `AVSession` 稳态播放进度同步周期从 `1s` 放宽至 `5s`（仅在 seek/切态时立即上报）。

### 5.3 libmpv 外挂音轨（音画分离流）的隐蔽大坑

- **踩坑现象**：对 DASH / WebM 音画分离流调用 `mpv_set_option_string(mpv, "audio-file", url)` 或 `"audio-files-append"` 在部分版本静默失败（返回 `option not found`）导致**完全无声**；而改用字符串形式 `"audio-files"` 时，mpv 会按路径分隔符 `:` 把 `http://127.0.0.1:...` 或 `ypstream://...` 拆断，照样加载失败！
- **根因**：`audio-file` 是 `OPT_CLI_ALIAS("audio-files-append")` 且带 `M_OPT_NOPROP` 标记，非 CLI 入口不可直接作为属性写入。
- **唯一正解**：在 C++ 层构造单元素 `MPV_FORMAT_NODE_ARRAY`，调用 `mpv_set_option(ctx.mpv, "audio-files", MPV_FORMAT_NODE, &arr)`：
  ```cpp
  mpv_node elem{};
  elem.format = MPV_FORMAT_STRING;
  elem.u.string = const_cast<char*>(url.c_str());
  mpv_node_list list{};
  list.num = 1;
  list.values = &elem;
  mpv_node arr{};
  arr.format = MPV_FORMAT_NODE_ARRAY;
  arr.u.list = &list;
  mpv_set_option(ctx.mpv, "audio-files", MPV_FORMAT_NODE, &arr);
  ```
- 同时，对于 WebM 音画分离流存在视频首包 PTS 领先时，自动计算并设置 `audio-delay = (-videoLeadSec).toFixed(3)` 消除音画不同步。

---

## 六、编译器级极限优化：鸿蒙真机 PGO + ThinLTO 完整 SOP

对于 CPU 密集型软解（VP9 / AV1 / H.265 软解 / 滤镜），仅靠代码层调优还不够，**真机 PGO（Profile-Guided Optimization）+ ThinLTO** 可让 Clang 根据麒麟大核真实分支跳转、指令缓存热区与内联收益重新排布热点代码，通常带来 **8%~18%** 的免费纯 CPU 加速。

### 6.1 鸿蒙真机采样的核心限制与破局方式

- **限制 1（代码签名拦截）**：鸿蒙禁止在 `/data/local/tmp` 直接执行未签名的 CLI 可执行文件（报 `Permission denied`），因此**不能**像 Android 那样推个独立 `ffmpeg` 命令行去跑离线 PGO 采样。
- **限制 2（沙箱权限）**：应用内生成的 `.profraw` 若默认权限为 `0600`，`hdc file recv` 会因无权限拉取失败。
- **破局方案（App 内嵌签名采样 + 自动 chmod 刷盘）**：
  1. 借助 DevEco NDK 自带的 LLVM Profile Runtime（`<NDK>/llvm/lib/clang/<ver>/lib/aarch64-linux-ohos/libclang_rt.profile.a`）与 `llvm-profdata`；
  2. 将插桩后的 `.so` 直接打进正常签名的 HAP 安装运行；
  3. 在业务循环（如 `mpv_wait_event` 每 5s 及 `mpv_terminate_destroy` 退出时）主动调用：
     ```c
     extern void __llvm_profile_set_filename(const char *Name);
     extern int __llvm_profile_write_file(void);
     // 写到应用沙箱缓存临时文件 -> chmod 0664 -> 原子 rename
     __llvm_profile_set_filename("/data/storage/el2/base/cache/pgo_mpv.profraw.tmp");
     if (__llvm_profile_write_file() == 0) {
         chmod("/data/storage/el2/base/cache/pgo_mpv.profraw.tmp", 0664);
         rename("/data/storage/el2/base/cache/pgo_mpv.profraw.tmp",
                "/data/storage/el2/base/cache/pgo_mpv.profraw");
     }
     ```
  4. 沙箱路径 `/data/storage/el2/base/cache/` 在宿主机 `hdc` 侧对应 `/data/app/el2/100/base/<bundleName>/cache/`，用 `hdc file recv` 即可直接拉回！

### 6.2 两阶段构建标准流程

#### 阶段 1：编译插桩版（`-fprofile-generate`）并真机采集
1. **交叉编译配置**：
   - Meson（`dav1d` / `mpv`）：`c_args` 加 `-fprofile-generate`，`c_link_args` 加 `libclang_rt.profile.a`；Stage 1 关闭 `b_lto` 和 `--strip`（打进 HAP 前可用 `llvm-strip --strip-debug` 瘦身，不影响 `__llvm_prf_*` 分配段）。
   - FFmpeg：`--extra-cflags="-I$DEST/include -fprofile-generate"`，`--extra-libs="-lqos $PROFILE_RT"`（**务必把 `$PROFILE_RT` 放在 `--extra-libs` 而不是仅放 `--extra-ldflags`**，否则 `configure` 探测 `dav1d` 链接测试会报未定义 `__llvm_profile_instrument_*` 与 `OH_QoS_SetThreadQoS`）。
2. **验包**：确认 `llvm-readelf -S libmpv.so | grep __llvm_prf` 存在 `__llvm_prf_cnts`/`__llvm_prf_data`/`__llvm_prf_names`，且 `llvm-nm -D --undefined-only` 无异常未定义符号。
3. **真机采集**：装包播放典型负载（如 20s 4K60 HDR VP9 + 15s AV1；注意插桩版因每个基本块都带计数器，播放会明显比正式版慢/掉帧，属正常现象），看到 `hilog` 打印 `flushed profraw ret=0` 后拉回文件：
   ```bash
   hdc file recv /data/app/el2/100/base/<bundle>/cache/pgo_mpv.profraw ./pgo/pgo_mpv.profraw
   llvm-profdata merge -output=./pgo/mpv.profdata ./pgo/pgo_mpv.profraw
   llvm-profdata show --topn=25 ./pgo/mpv.profdata   # 确认热点函数有真实计数
   ```

#### 阶段 2：基于画像编译正式版（`-fprofile-use` + ThinLTO）
1. **移除**临时刷盘代码，切回无 `libclang_rt.profile.a` 的正式编译配置。
2. **编译参数**：
   - `dav1d`：`-Db_lto=true` + `-fprofile-use=.../mpv.profdata -Wno-profile-instr-unprofiled -Wno-profile-instr-out-of-date`
   - `FFmpeg`：**保持 `--cpu=armv8-a`**（严禁对全局 C 代码强开 `armv8.2-a+i8mm` 以免老机型非法指令 `SIGILL`，FFmpeg/dav1d 汇编层本身会在运行期按 `av_cpu_flags` 自动启用 NEON/DOTPROD/I8MM/SVE）；加上 `-O3 -flto=thin -fprofile-use=.../mpv.profdata -Wno-profile-instr-unprofiled -Wno-profile-instr-out-of-date`，`--extra-ldflags="-L$DEST/lib -flto=thin"`，并显式指定 `--ar="$AR" --ranlib="$RANLIB" --nm="$NM"`（使用 `llvm-ar`/`llvm-ranlib` 处理 ThinLTO bitcode 静态库）。
   - `libmpv`：开启 `-fprofile-use=.../mpv.profdata`，链接参数带 `-flto=thin`（确保 `ld.lld` 对 `FFmpeg`/`dav1d` bitcode 执行跨模块 ThinLTO 内联优化）并 `--strip`。

### 6.3 鸿蒙 Native 构建与打包避坑清单

| 坑点 | 症状 | 预防 / 根治方案 |
| :--- | :--- | :--- |
| **Release + Native 压缩** | 包体膨胀 2 倍（~38MB -> ~17MB） | 始终用 `--build-mode release` 且 `entry/src/main/module.json5` 保留 `"compressNativeLibs": true` |
| **pkg-config 串台 macOS Homebrew** | 真机 `dlopen` 报错 `jpeg_std_error: symbol not found` | 交叉编译前必须 `source env.sh` 锁死 `PKG_CONFIG_LIBDIR=$OHOS_NDK_HOME/native/sysroot/usr/lib`；编完必查 `llvm-nm -D --undefined-only lib*.so \| grep -i jpeg` |
| **脚本相对路径错位** | `env.sh` 用 `$(dirname "$0")/..` 在错误目录被 `source` 时安装到上层错误目录 | 构建脚本放统一层级并强制校验 `test "$DEST" = "$ROOT_DIR/libmpv/arm64-build"` |
| **hvigor 增量缓存吞掉新 `.so`** | 替换预编译 `libmpv.so.2` 后 `ProcessLibs UP-TO-DATE`，HAP 里还是旧库 | 替换预编译 `.so` 后必须删除 `{lib,entry}/build/**/intermediates/**/<name>.so*` 并 `touch` 一个宿主 `.cpp`；编完用 `unzip -p entry-default-signed.hap libs/arm64-v8a/libmpv.so.2 \| strings` 实锤校验 |

---

## 七、真机性能诊断与验收命令速查表

> macOS 下 `hdc` 路径通常为 `/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/toolchains/hdc`。

```bash
# 1. 清空日志后抓播放器关键指标（帧率/掉帧/VO/VPE/音频/错误）
hdc shell hilog -r
hdc shell hilog -x | grep -iE "mpv|vo_ohos|VPE|PGO|drop|audio-files|DPU surface"

# 2. 检查 RenderService 合成方式（必看！确认走 device composition 而非 GPU 合成，及 HDR 亮度/元数据）
hdc shell "hidumper -s 10 -a 'allInfo'" | grep -iE "Tudoupi|XComponent|composition|displayNit|metadataType|colorSpace|fps"

# 3. 检查 AudioServer 是否真正创建并 RUNNING 了 AudioRenderer（排查无声神器）
hdc shell "hidumper -s 3009 -a '-a'" | grep -iE "Renderer|State|Sampling|Format|com.cex"

# 4. 分线程 CPU 占用剖析（定位大核瓶颈是解码线程、RenderService 还是 ArkWeb）
hdc shell "top -b -n 1 -H" | head -n 40

# 5. 压测前必查温控状态（防误判！Mate 70 Pro+ 实测 shell_back >= 47°C 会触发 ThermalLevel=6 硬降频，
#    大核被锁死导致 4K60 软解瞬间从 59.7fps 断崖掉到 ~8fps；插 USB 边充边压测时极易踩中）
hdc shell "hilog -x" | grep -iE "ThermalDaemon:\[shell_|SetThermalLevel|curThermalLevel" | tail -n 15
```

---

## 八、新项目接入优化检查清单（Checklist）

- [ ] **渲染层**：Maleoon 剔除 Swapchain `VK_IMAGE_USAGE_STORAGE_BIT`（开启 HEBC）；`target-colorspace-hint=yes` + `SET_SOURCE_TYPE=OH_SURFACE_SOURCE_VIDEO` 避开 HDR 发黑；开 `gpu-dumb-mode=yes`（或 `fbo-format=rgb10_a2`）避开 `RGBA16F` 中间 FBO；关闭 `hdr-compute-peak` / `dither` / `deband` / `perceptual` 色域映射；配置 `gpu-shader-cache-dir` 至 `cacheDir`；配置 `OH_SCALING_MODE_SCALE_TO_WINDOW_V2`。
- [ ] **HWC 与防抖**：严守 HWC 三大红线（自渲染 Surface `<=2` 个、隐藏 `Web` 必须 `Visibility.Hidden` 而非仅 `opacity(0)`、`XComponent` 不透明底色、避免视频上常驻模糊控件）；**切勿对 Vulkan `OHNativeWindow` 调用 `SET_BUFFER_GEOMETRY`**（防止旋转时 `BufferQueue` 锁死旧尺寸导致全屏偏右裁切）；`XComponent` resize 加 `80~120ms` 防抖；`displaySync` 仅设帧率范围不挂帧回调。
- [ ] **VO 路由**：`<=1080p SDR` 软解可走零 GPU 直出（严格做好 `rowStride/columnStride` 兼容、`GET_BUFFER_GEOMETRY` 高宽顺序、resize 越界保护）；`>=1440p` / HDR 一律走 Vulkan 10-bit HEBC。
- [ ] **解码与调度**：OHCodec 透传 `OH_MD_KEY_FRAME_RATE`；软解线程按规格双档动态控制；牢记 `OH_QoS_SetThreadQoS` **不继承子线程**，深入 FFmpeg / dav1d / mpv (`vo_thread`/`core_thread`/`ao`/`demux`) 各自线程入口挂 QoS；高规 AV1 放宽 `dav1d max_frame_delay` 并避免全局传 `vd-lavc-o=filmgrain=0`；按需动态 `dlopen` 接入 FASTKit。
- [ ] **外围减负**：流式网络加 `6s` 首包超时；隐藏态 WebView 必须 `Visibility.Hidden + onInactive()`；`AVSession` 稳态同步降频至 `5s`；外挂音轨用 `MPV_FORMAT_NODE_ARRAY` 避开冒号拆分。
- [ ] **编译与验收**：核心软解库跑一次真机 PGO + ThinLTO（保持 `--cpu=armv8-a` 兼容）；开启 Release + `compressNativeLibs: true`；用 `hidumper -s 10` / `hidumper -s 3009` / `top -H` 验收闭环。
