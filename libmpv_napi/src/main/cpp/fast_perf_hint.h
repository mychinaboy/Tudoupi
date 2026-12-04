#pragma once

namespace fast_perf {

// Process/scene-level HarmonyOS FAST Kit scheduling hint (API 26+ dynamic dlopen).
// Strictly omits SetTids so it never conflicts with OH_QoS_SetThreadQoS on worker threads.
void BeginPlaybackHint(bool highSpecDecode);
void EndPlaybackHint();

} // namespace fast_perf
