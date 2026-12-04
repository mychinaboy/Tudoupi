#include "fast_perf_hint.h"

#include "diag_log.h"

#include <atomic>
#include <chrono>
#include <cstdint>
#include <dlfcn.h>
#include <hilog/log.h>
#include <mutex>

namespace fast_perf {

namespace {

// Values match <FASTKit/scheduling_optimization.h> (API 26+).
constexpr int32_t kSceneMediaPlayback = 8;
constexpr int32_t kSceneMediaEncodingAndDecoding = 9;
constexpr int32_t kStateEnd = 0;
constexpr int32_t kStateBegin = 1;
constexpr int32_t kDurationLong = 3; // max 60s, min interval > 180s
constexpr int32_t kErrSuccess = 0;
constexpr int64_t kLongIntervalMs = 185000;

using BuilderCreateFn = int32_t (*)(void** builder);
using BuilderDestroyFn = void (*)(void* builder);
using BuilderSetIntFn = int32_t (*)(void* builder, int32_t value);
using BuilderBuildFn = int32_t (*)(void* builder, void** config);
using ConfigDestroyFn = void (*)(void* config);
using PerfHintFn = int32_t (*)(const void* config);

struct FastApi {
    BuilderCreateFn createBuilder = nullptr;
    BuilderDestroyFn destroyBuilder = nullptr;
    BuilderSetIntFn setSceneType = nullptr;
    BuilderSetIntFn setSceneState = nullptr;
    BuilderSetIntFn setDurationType = nullptr;
    BuilderBuildFn buildConfig = nullptr;
    ConfigDestroyFn destroyConfig = nullptr;
    PerfHintFn perfHint = nullptr;
    bool ready = false;
};

template <typename T>
T LoadSym(void* lib, const char* name)
{
    return reinterpret_cast<T>(dlsym(lib, name));
}

const FastApi* GetFastApi()
{
    static FastApi api;
    static std::once_flag once;
    std::call_once(once, []() {
        void* lib = dlopen("libscheduling_optimization.z.so", RTLD_NOW | RTLD_LOCAL);
        if (lib == nullptr) {
            OH_LOG_Print(LOG_APP, LOG_INFO, 0xFF00, "mpv",
                         "FASTKit: libscheduling_optimization.z.so unavailable, perf hint off");
            return;
        }
        api.createBuilder = LoadSym<BuilderCreateFn>(lib, "HMS_FAST_PerfHintConfigBuilder_Create");
        api.destroyBuilder = LoadSym<BuilderDestroyFn>(lib, "HMS_FAST_PerfHintConfigBuilder_Destroy");
        api.setSceneType = LoadSym<BuilderSetIntFn>(lib, "HMS_FAST_PerfHintConfigBuilder_SetSceneType");
        api.setSceneState = LoadSym<BuilderSetIntFn>(lib, "HMS_FAST_PerfHintConfigBuilder_SetSceneState");
        api.setDurationType = LoadSym<BuilderSetIntFn>(lib, "HMS_FAST_PerfHintConfigBuilder_SetDurationType");
        api.buildConfig = LoadSym<BuilderBuildFn>(lib, "HMS_FAST_PerfHintConfigBuilder_Build");
        api.destroyConfig = LoadSym<ConfigDestroyFn>(lib, "HMS_FAST_PerfHintConfig_Destroy");
        api.perfHint = LoadSym<PerfHintFn>(lib, "HMS_FAST_SchedulingOptimization_PerfHint");
        api.ready = api.createBuilder != nullptr && api.destroyBuilder != nullptr &&
            api.setSceneType != nullptr && api.setSceneState != nullptr &&
            api.setDurationType != nullptr && api.buildConfig != nullptr &&
            api.destroyConfig != nullptr && api.perfHint != nullptr;
        OH_LOG_Print(LOG_APP, LOG_INFO, 0xFF00, "mpv", "FASTKit: scheduling_optimization %{public}s",
                     api.ready ? "ready" : "incomplete");
    });
    return api.ready ? &api : nullptr;
}

int64_t NowMonotonicMs()
{
    return std::chrono::duration_cast<std::chrono::milliseconds>(
               std::chrono::steady_clock::now().time_since_epoch())
        .count();
}

int32_t SubmitHint(const FastApi& api, int32_t sceneType, int32_t state)
{
    void* builder = nullptr;
    int32_t err = api.createBuilder(&builder);
    if (err != kErrSuccess || builder == nullptr) {
        return err;
    }
    err = api.setSceneType(builder, sceneType);
    if (err == kErrSuccess) {
        err = api.setSceneState(builder, state);
    }
    if (err == kErrSuccess && state == kStateBegin) {
        err = api.setDurationType(builder, kDurationLong);
    }
    void* config = nullptr;
    if (err == kErrSuccess) {
        err = api.buildConfig(builder, &config);
    }
    api.destroyBuilder(builder);
    if (err != kErrSuccess || config == nullptr) {
        return err;
    }
    err = api.perfHint(config);
    api.destroyConfig(config);
    return err;
}

std::mutex gHintMutex;
int32_t gActiveScene = 0;
int64_t gLastBeginMs = 0;

} // namespace

void BeginPlaybackHint(bool highSpecDecode)
{
    const FastApi* api = GetFastApi();
    if (api == nullptr) {
        return;
    }
    const int32_t scene = highSpecDecode ? kSceneMediaEncodingAndDecoding : kSceneMediaPlayback;
    std::lock_guard<std::mutex> lock(gHintMutex);
    const int64_t nowMs = NowMonotonicMs();
    if (gActiveScene == scene) {
        return;
    }
    if (gLastBeginMs > 0 && nowMs - gLastBeginMs < kLongIntervalMs) {
        return;
    }
    if (gActiveScene != 0) {
        SubmitHint(*api, gActiveScene, kStateEnd);
        gActiveScene = 0;
    }
    const int32_t err = SubmitHint(*api, scene, kStateBegin);
    if (err == kErrSuccess) {
        gActiveScene = scene;
        gLastBeginMs = nowMs;
    }
    OH_LOG_Print(LOG_APP, LOG_INFO, 0xFF00, "mpv",
                 "FASTKit PerfHint BEGIN scene=%{public}d ret=%{public}d", scene, err);
    mpv_diag::Log("fast-perf begin scene=%d ret=%d", scene, err);
}

void EndPlaybackHint()
{
    const FastApi* api = GetFastApi();
    if (api == nullptr) {
        return;
    }
    std::lock_guard<std::mutex> lock(gHintMutex);
    if (gActiveScene == 0) {
        return;
    }
    const int32_t scene = gActiveScene;
    gActiveScene = 0;
    const int32_t err = SubmitHint(*api, scene, kStateEnd);
    OH_LOG_Print(LOG_APP, LOG_INFO, 0xFF00, "mpv",
                 "FASTKit PerfHint END scene=%{public}d ret=%{public}d", scene, err);
}

} // namespace fast_perf
