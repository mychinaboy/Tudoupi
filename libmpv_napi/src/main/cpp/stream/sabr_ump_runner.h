#pragma once

#include "native_http_transport.h"
#include "push_stream_source.h"
#include <atomic>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

namespace yp_stream {

struct SabrUmpRoundSpec {
    std::string tag;
    std::string url;
    std::string userAgent;
    int32_t videoItag = 0;
    int32_t audioItag = 140;
    bool isWebm = false;
    std::string webmPushStreamId; // Optional PushStreamSource ID for zero-JS-heap WebM video routing
    int32_t connectTimeoutMs = 8000;
    int32_t readTimeoutMs = 45000;
};

enum class SabrUmpEventKind : int32_t {
    VideoMeta = 1, // WebM video init/frag pushed directly into PushStreamSource (0 bytes to JS)
    Segment = 2,   // Assembled audio or fMP4 video segment (single ArrayBuffer)
    Done = 3,      // Round completed / failed / aborted (always delivered once at end)
};

struct SabrUmpEvent {
    SabrUmpEventKind kind = SabrUmpEventKind::Done;
    // Segment / VideoMeta fields:
    bool isVideo = false;
    bool isInit = false;
    int64_t seq = -1;
    int64_t startMs = -1;
    int64_t durMs = -1;
    int64_t byteLength = 0;
    std::vector<uint8_t> data; // Populated only for kind == Segment

    // Done summary fields:
    int32_t httpCode = 0;
    int64_t totalBytes = 0;
    int64_t mediaBytes = 0;
    int32_t nHdr = 0;
    int32_t nMed = 0;
    int32_t nEnd = 0;
    int32_t pendingCount = 0;
    int64_t backoffMs = 0;
    int64_t targetAudioAheadMs = 0;
    int64_t targetVideoAheadMs = 0;
    bool endOfTrack = false;
    bool aborted = false;
    std::string redirect;
    std::string errorType;
    int64_t errorCode = -1;
};

using SabrUmpEventCallback = std::function<void(SabrUmpEvent&&)>;

/**
 * Offloads SABR UMP POST reception + prefix-varint/protobuf framing + WebM
 * direct push feeding onto a dedicated C++ worker thread (librcp_c).
 */
class SabrUmpRunner {
public:
    explicit SabrUmpRunner(std::shared_ptr<NativeHttpTransport> http);
    ~SabrUmpRunner();

    uint64_t StartRound(
        SabrUmpRoundSpec spec,
        std::vector<uint8_t> postBody,
        std::shared_ptr<PushStreamSource> webmPush,
        SabrUmpEventCallback onEvent);

    void CancelRound(uint64_t handle);
    void CancelAll();

private:
    struct ActiveRound {
        std::atomic<bool> aborted{false};
    };

    std::shared_ptr<NativeHttpTransport> http_;
    std::mutex mutex_;
    std::atomic<uint64_t> nextHandle_{1};
    std::unordered_map<uint64_t, std::shared_ptr<ActiveRound>> active_;
};

} // namespace yp_stream
