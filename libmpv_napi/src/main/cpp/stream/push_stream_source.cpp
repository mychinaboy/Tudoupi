#include "push_stream_source.h"
#include <algorithm>
#include <cstring>
#include <hilog/log.h>

namespace yp_stream {

namespace {
constexpr unsigned int kLogDomain = 0xFF00;
constexpr const char* kLogTag = "mpv-stream";
} // namespace

PushStreamSource::PushStreamSource() = default;

PushStreamSource::~PushStreamSource()
{
    Cancel();
}

void PushStreamSource::PushQueueLocked(std::vector<uint8_t>&& chunk)
{
    if (aborted_ || eof_ || chunk.empty()) {
        return;
    }
    const size_t sz = chunk.size();
    queuedBytes_ += sz;
    totalPushedBytes_ += static_cast<int64_t>(sz);
    queue_.push_back(std::move(chunk));
}

bool PushStreamSource::PushRaw(const uint8_t* data, size_t len)
{
    if (!data || len == 0) {
        return true;
    }
    std::vector<uint8_t> copy(data, data + len);
    return PushRawOwned(std::move(copy));
}

bool PushStreamSource::PushRawOwned(std::vector<uint8_t>&& chunk)
{
    if (chunk.empty()) {
        return true;
    }
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (aborted_ || eof_) {
            return false;
        }
        PushQueueLocked(std::move(chunk));
    }
    cv_.notify_all();
    return true;
}

void PushStreamSource::SetWebmInit(std::vector<uint8_t>&& initBytes)
{
    if (initBytes.empty()) {
        return;
    }
    std::lock_guard<std::mutex> lock(mutex_);
    if (aborted_ || eof_ || !webmInit_.empty()) {
        return;
    }
    webmInit_ = std::move(initBytes);
}

bool PushStreamSource::HasWebmInit() const
{
    std::lock_guard<std::mutex> lock(mutex_);
    return !webmInit_.empty();
}

size_t PushStreamSource::WebmInitSize() const
{
    std::lock_guard<std::mutex> lock(mutex_);
    return webmInit_.size();
}

void PushStreamSource::BufferWebmFrag(int64_t seq, std::vector<uint8_t>&& bytes)
{
    if (bytes.empty()) {
        return;
    }
    bool notify = false;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (aborted_ || eof_) {
            return;
        }
        if (publishedWebmSeqs_.find(seq) != publishedWebmSeqs_.end() ||
            bufferedWebmFrags_.find(seq) != bufferedWebmFrags_.end()) {
            return;
        }
        bufferedWebmFrags_.emplace(seq, std::move(bytes));

        // Once the sequencer is armed and init has been emitted, flush strictly
        // contiguous fragments immediately so MPV never waits for a JS round-trip.
        if (webmSequencerArmed_ && webmInitPushed_ && nextWebmSeq_ >= 0) {
            while (true) {
                auto it = bufferedWebmFrags_.find(nextWebmSeq_);
                if (it == bufferedWebmFrags_.end()) {
                    break;
                }
                const int64_t curSeq = it->first;
                std::vector<uint8_t> data = std::move(it->second);
                bufferedWebmFrags_.erase(it);
                nextWebmSeq_ = curSeq + 1;
                if (publishedWebmSeqs_.insert(curSeq).second) {
                    PushQueueLocked(std::move(data));
                    notify = true;
                }
            }
        }
    }
    if (notify) {
        cv_.notify_all();
    }
}

int32_t PushStreamSource::FlushWebmOrdered(bool flushOutOfOrder)
{
    int32_t pushed = 0;
    bool notify = false;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (aborted_ || eof_ || webmInit_.empty()) {
            return 0;
        }
        webmSequencerArmed_ = true;
        if (!webmInitPushed_) {
            std::vector<uint8_t> initCopy = webmInit_;
            PushQueueLocked(std::move(initCopy));
            webmInitPushed_ = true;
            notify = true;
        }
        if (bufferedWebmFrags_.empty()) {
            if (notify) {
                cv_.notify_all();
            }
            return 0;
        }
        if (nextWebmSeq_ < 0) {
            // std::map is sorted ascending by seq; begin()->first is the minimum seq.
            nextWebmSeq_ = bufferedWebmFrags_.begin()->first;
        }
        while (true) {
            auto it = bufferedWebmFrags_.find(nextWebmSeq_);
            if (it == bufferedWebmFrags_.end()) {
                break;
            }
            const int64_t curSeq = it->first;
            std::vector<uint8_t> data = std::move(it->second);
            bufferedWebmFrags_.erase(it);
            nextWebmSeq_ = curSeq + 1;
            if (publishedWebmSeqs_.insert(curSeq).second) {
                PushQueueLocked(std::move(data));
                pushed++;
                notify = true;
            }
        }
        if (flushOutOfOrder && !bufferedWebmFrags_.empty()) {
            for (auto& kv : bufferedWebmFrags_) {
                const int64_t curSeq = kv.first;
                if (publishedWebmSeqs_.insert(curSeq).second) {
                    PushQueueLocked(std::move(kv.second));
                    pushed++;
                    notify = true;
                }
                if (curSeq + 1 > nextWebmSeq_) {
                    nextWebmSeq_ = curSeq + 1;
                }
            }
            bufferedWebmFrags_.clear();
        }
    }
    if (notify) {
        cv_.notify_all();
    }
    return pushed;
}

void PushStreamSource::Finish()
{
    {
        std::lock_guard<std::mutex> lock(mutex_);
        eof_ = true;
    }
    cv_.notify_all();
}

bool PushStreamSource::Open()
{
    std::lock_guard<std::mutex> lock(mutex_);
    return !aborted_;
}

int64_t PushStreamSource::ReadAt(int64_t /*offset*/, uint8_t* dst, size_t size)
{
    if (!dst || size == 0) {
        return 0;
    }
    std::unique_lock<std::mutex> lock(mutex_);
    cv_.wait(lock, [this]() {
        return aborted_ || eof_ || !queue_.empty();
    });
    if (aborted_) {
        return -1;
    }
    if (queue_.empty()) {
        // eof_ is true and no bytes remain.
        return 0;
    }
    size_t copied = 0;
    while (copied < size && !queue_.empty()) {
        const auto& front = queue_.front();
        const size_t avail = front.size() - headOffset_;
        const size_t take = std::min(size - copied, avail);
        std::memcpy(dst + copied, front.data() + headOffset_, take);
        copied += take;
        headOffset_ += take;
        queuedBytes_ -= take;
        if (headOffset_ >= front.size()) {
            queue_.pop_front();
            headOffset_ = 0;
        }
    }
    totalReadBytes_ += static_cast<int64_t>(copied);
    return static_cast<int64_t>(copied);
}

void PushStreamSource::Cancel()
{
    {
        std::lock_guard<std::mutex> lock(mutex_);
        aborted_ = true;
        queue_.clear();
        headOffset_ = 0;
        queuedBytes_ = 0;
        bufferedWebmFrags_.clear();
        webmInit_.clear();
    }
    cv_.notify_all();
}

StreamMetrics PushStreamSource::SnapshotMetrics() const
{
    StreamMetrics m{};
    std::lock_guard<std::mutex> lock(mutex_);
    m.totalBytesRead = totalReadBytes_;
    return m;
}

void PushStreamSource::Close()
{
    Cancel();
    OH_LOG_Print(LOG_APP, LOG_INFO, kLogDomain, kLogTag,
                 "PushStreamSource closed pushed=%{public}lld read=%{public}lld",
                 static_cast<long long>(totalPushedBytes_),
                 static_cast<long long>(totalReadBytes_));
}

} // namespace yp_stream
