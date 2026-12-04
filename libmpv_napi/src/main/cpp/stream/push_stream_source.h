#pragma once

#include "stream_source.h"
#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <map>
#include <mutex>
#include <unordered_set>
#include <vector>

namespace yp_stream {

/**
 * Sequential non-seekable in-memory push stream fed directly to MPV via
 * mpv_stream_cb_add_ro ("ypstream://"). Replaces ArkTS 127.0.0.1 HTTP chunked
 * loopback sockets with zero-socket-copy C++ memory handoff.
 *
 * Includes a cross-round WebM fragment sequencer so C++ UMP parsing can push
 * video init + strictly seq-ordered WebM fragments without crossing into JS heap.
 */
class PushStreamSource final : public IStreamSource {
public:
    PushStreamSource();
    ~PushStreamSource() override;

    // Raw sequential push (used by JS fallback / generic callers).
    bool PushRaw(const uint8_t* data, size_t len);
    bool PushRawOwned(std::vector<uint8_t>&& chunk);

    // WebM cross-round sequenced push (used directly by native C++ UMP parser).
    void SetWebmInit(std::vector<uint8_t>&& initBytes);
    bool HasWebmInit() const;
    size_t WebmInitSize() const;
    void BufferWebmFrag(int64_t seq, std::vector<uint8_t>&& bytes);
    // Drains init (once) + strictly contiguous seq fragments into the live MPV read queue.
    // Returns number of fragments newly flushed.
    int32_t FlushWebmOrdered(bool flushOutOfOrder);

    void Finish();

    // IStreamSource overrides
    bool Open() override;
    int64_t ReadAt(int64_t offset, uint8_t* dst, size_t size) override;
    int64_t GetSize() const override { return -1; }
    bool IsSeekable() const override { return false; }
    void Cancel() override;
    StreamMetrics SnapshotMetrics() const override;
    void Close() override;

private:
    void PushQueueLocked(std::vector<uint8_t>&& chunk);

    mutable std::mutex mutex_;
    std::condition_variable cv_;

    std::deque<std::vector<uint8_t>> queue_;
    size_t headOffset_ = 0;
    size_t queuedBytes_ = 0;
    int64_t totalPushedBytes_ = 0;
    int64_t totalReadBytes_ = 0;

    // Cross-round WebM sequencer state (all guarded by mutex_).
    std::vector<uint8_t> webmInit_;
    bool webmInitPushed_ = false;
    bool webmSequencerArmed_ = false;
    int64_t nextWebmSeq_ = -1;
    std::unordered_set<int64_t> publishedWebmSeqs_;
    std::map<int64_t, std::vector<uint8_t>> bufferedWebmFrags_;

    bool eof_ = false;
    bool aborted_ = false;
};

} // namespace yp_stream
