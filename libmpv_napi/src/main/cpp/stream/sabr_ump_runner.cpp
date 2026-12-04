#include "sabr_ump_runner.h"
#include <algorithm>
#include <cstring>
#include <hilog/log.h>
#include <map>
#include <qos/qos.h>
#include <thread>
#include <unordered_map>

namespace yp_stream {

namespace {

constexpr unsigned int kLogDomain = 0xFF00;
constexpr const char* kLogTag = "mpv-sabr";

uint64_t ReadStdVarint(const uint8_t* data, size_t len, size_t& pos)
{
    uint64_t result = 0;
    int shift = 0;
    while (pos < len && shift < 63) {
        const uint8_t b = data[pos++];
        result |= static_cast<uint64_t>(b & 0x7FU) << shift;
        if ((b & 0x80U) == 0) {
            break;
        }
        shift += 7;
    }
    return result;
}

int64_t PbFindVarintField(const uint8_t* data, size_t len, uint32_t targetField)
{
    size_t pos = 0;
    int guard = 0;
    while (pos < len && guard < 256) {
        guard++;
        const uint64_t tag = ReadStdVarint(data, len, pos);
        const uint32_t field = static_cast<uint32_t>(tag >> 3);
        const uint32_t wire = static_cast<uint32_t>(tag & 7U);
        if (wire == 0) {
            const uint64_t val = ReadStdVarint(data, len, pos);
            if (field == targetField) {
                return static_cast<int64_t>(val);
            }
        } else if (wire == 2) {
            const uint64_t ln = ReadStdVarint(data, len, pos);
            if (ln > len - pos) {
                break;
            }
            pos += static_cast<size_t>(ln);
        } else if (wire == 5) {
            if (len - pos < 4) break;
            pos += 4;
        } else if (wire == 1) {
            if (len - pos < 8) break;
            pos += 8;
        } else {
            break;
        }
    }
    return -1;
}

bool PbFindBytesField(const uint8_t* data, size_t len, uint32_t targetField,
                      const uint8_t*& outPtr, size_t& outLen)
{
    size_t pos = 0;
    int guard = 0;
    while (pos < len && guard < 256) {
        guard++;
        const uint64_t tag = ReadStdVarint(data, len, pos);
        const uint32_t field = static_cast<uint32_t>(tag >> 3);
        const uint32_t wire = static_cast<uint32_t>(tag & 7U);
        if (wire == 0) {
            ReadStdVarint(data, len, pos);
        } else if (wire == 2) {
            const uint64_t ln = ReadStdVarint(data, len, pos);
            if (ln > len - pos) {
                break;
            }
            if (field == targetField) {
                outPtr = data + pos;
                outLen = static_cast<size_t>(ln);
                return true;
            }
            pos += static_cast<size_t>(ln);
        } else if (wire == 5) {
            if (len - pos < 4) break;
            pos += 4;
        } else if (wire == 1) {
            if (len - pos < 8) break;
            pos += 8;
        } else {
            break;
        }
    }
    return false;
}

std::string BytesToAscii(const uint8_t* data, size_t len)
{
    std::string out;
    out.reserve(len);
    for (size_t i = 0; i < len; ++i) {
        const uint8_t c = data[i];
        if (c >= 32 && c < 127) {
            out.push_back(static_cast<char>(c));
        }
    }
    return out;
}

struct PendingSeg {
    int64_t headerId = -1;
    int32_t itag = -1;
    bool isInit = false;
    int64_t seq = -1;
    int64_t startMs = -1;
    int64_t durMs = -1;
    std::vector<uint8_t> data;
};

class NativeUmpParser {
public:
    NativeUmpParser(const SabrUmpRoundSpec& spec,
                    std::shared_ptr<PushStreamSource> webmPush,
                    const SabrUmpEventCallback& onEvent)
        : spec_(spec), webmPush_(std::move(webmPush)), onEvent_(onEvent)
    {
        buf_.resize(65536);
    }

    void Push(const uint8_t* incoming, size_t addLen)
    {
        if (!incoming || addLen == 0) {
            return;
        }
        totalBytes_ += static_cast<int64_t>(addLen);
        if (head_ == tail_) {
            head_ = 0;
            tail_ = 0;
        }
        const size_t avail = tail_ - head_;
        if (tail_ + addLen > buf_.size()) {
            if (avail + addLen <= buf_.size()) {
                if (avail > 0) {
                    std::memmove(buf_.data(), buf_.data() + head_, avail);
                }
                head_ = 0;
                tail_ = avail;
            } else {
                size_t cap = buf_.size();
                while (cap < avail + addLen) {
                    cap *= 2;
                }
                std::vector<uint8_t> grown(cap);
                if (avail > 0) {
                    std::memcpy(grown.data(), buf_.data() + head_, avail);
                }
                buf_.swap(grown);
                head_ = 0;
                tail_ = avail;
            }
        }
        std::memcpy(buf_.data() + tail_, incoming, addLen);
        tail_ += addLen;

        while (head_ < tail_ && partsCount_ < 500000) {
            size_t ptLen = 0;
            int64_t pt = PeekPrefixVarint(head_, ptLen);
            if (pt < 0) {
                break;
            }
            size_t szLen = 0;
            int64_t sz = PeekPrefixVarint(head_ + ptLen, szLen);
            if (sz < 0) {
                break;
            }
            const size_t payloadStart = head_ + ptLen + szLen;
            if (static_cast<uint64_t>(sz) > tail_ - payloadStart) {
                break;
            }
            partsCount_++;
            const uint8_t* payload = buf_.data() + payloadStart;
            const size_t payloadLen = static_cast<size_t>(sz);
            head_ = payloadStart + payloadLen;
            HandlePart(static_cast<int32_t>(pt), payload, payloadLen);
        }
        if (head_ == tail_) {
            head_ = 0;
            tail_ = 0;
        }
    }

    void FillDoneEvent(SabrUmpEvent& ev) const
    {
        ev.totalBytes = totalBytes_;
        ev.mediaBytes = mediaBytes_;
        ev.nHdr = nHdr_;
        ev.nMed = nMed_;
        ev.nEnd = nEnd_;
        ev.pendingCount = static_cast<int32_t>(pending_.size());
        ev.backoffMs = backoffMs_;
        ev.targetAudioAheadMs = targetAudioAheadMs_;
        ev.targetVideoAheadMs = targetVideoAheadMs_;
        ev.endOfTrack = endOfTrack_;
        ev.redirect = redirect_;
        ev.errorType = errorType_;
        ev.errorCode = errorCode_;
    }

private:
    int64_t PeekPrefixVarint(size_t offset, size_t& outLen) const
    {
        if (offset >= tail_) {
            outLen = 0;
            return -1;
        }
        const uint8_t first = buf_[offset];
        const size_t size = first < 128 ? 1 : first < 192 ? 2 : first < 224 ? 3 : first < 240 ? 4 : 5;
        if (offset + size > tail_) {
            outLen = 0;
            return -1;
        }
        uint64_t result = 0;
        int shift = 0;
        if (size == 5) {
            shift = 3;
        } else {
            shift = static_cast<int>(8 - size);
            result = first & ((1U << shift) - 1U);
        }
        for (size_t k = 1; k < size; ++k) {
            result |= static_cast<uint64_t>(buf_[offset + k]) << shift;
            shift += 8;
        }
        outLen = size;
        return static_cast<int64_t>(result);
    }

    void HandlePart(int32_t pt, const uint8_t* payload, size_t len)
    {
        if (pt == 20) {
            nHdr_++;
            const int64_t headerId = PbFindVarintField(payload, len, 1);
            const int32_t itag = static_cast<int32_t>(PbFindVarintField(payload, len, 3));
            if (headerId >= 0 && (itag == spec_.videoItag || itag == spec_.audioItag)) {
                PendingSeg seg;
                seg.headerId = headerId;
                seg.itag = itag;
                seg.isInit = PbFindVarintField(payload, len, 8) == 1;
                seg.seq = PbFindVarintField(payload, len, 9);
                seg.startMs = PbFindVarintField(payload, len, 11);
                seg.durMs = PbFindVarintField(payload, len, 12);
                pending_[headerId] = std::move(seg);
            }
        } else if (pt == 21) {
            nMed_++;
            mediaBytes_ += static_cast<int64_t>(len);
            size_t pos = 0;
            const int64_t hid = static_cast<int64_t>(ReadStdVarint(payload, len, pos));
            auto it = pending_.find(hid);
            if (it != pending_.end() && pos < len) {
                auto& dst = it->second.data;
                dst.insert(dst.end(), payload + pos, payload + len);
            }
        } else if (pt == 22) {
            nEnd_++;
            size_t pos = 0;
            const int64_t hid = static_cast<int64_t>(ReadStdVarint(payload, len, pos));
            auto it = pending_.find(hid);
            if (it == pending_.end()) {
                return;
            }
            PendingSeg seg = std::move(it->second);
            pending_.erase(it);

            const bool isVideo = (seg.itag == spec_.videoItag);
            const int64_t byteLen = static_cast<int64_t>(seg.data.size());

            // Fast path: WebM video stays 100% inside C++ native memory -> PushStreamSource.
            if (spec_.isWebm && isVideo && webmPush_) {
                if (seg.isInit) {
                    webmPush_->SetWebmInit(std::move(seg.data));
                } else {
                    webmPush_->BufferWebmFrag(seg.seq, std::move(seg.data));
                }
                if (onEvent_) {
                    SabrUmpEvent ev;
                    ev.kind = SabrUmpEventKind::VideoMeta;
                    ev.isVideo = true;
                    ev.isInit = seg.isInit;
                    ev.seq = seg.seq;
                    ev.startMs = seg.startMs;
                    ev.durMs = seg.durMs;
                    ev.byteLength = byteLen;
                    onEvent_(std::move(ev));
                }
                return;
            }

            // Audio (tiny ~20-150KB) or fMP4 video: deliver one clean assembled segment.
            if (onEvent_) {
                SabrUmpEvent ev;
                ev.kind = SabrUmpEventKind::Segment;
                ev.isVideo = isVideo;
                ev.isInit = seg.isInit;
                ev.seq = seg.seq;
                ev.startMs = seg.startMs;
                ev.durMs = seg.durMs;
                ev.byteLength = byteLen;
                ev.data = std::move(seg.data);
                onEvent_(std::move(ev));
            }
        } else if (pt == 35) {
            const int64_t aAhead = PbFindVarintField(payload, len, 1);
            const int64_t vAhead = PbFindVarintField(payload, len, 2);
            const int64_t backoff = PbFindVarintField(payload, len, 4);
            if (aAhead >= 0) targetAudioAheadMs_ = aAhead;
            if (vAhead >= 0) targetVideoAheadMs_ = vAhead;
            if (backoff >= 0) backoffMs_ = backoff;
            OH_LOG_Print(LOG_APP, LOG_INFO, kLogDomain, kLogTag,
                         "[%{public}s] NEXT_REQUEST_POLICY backoff=%{public}lldms targetAhead a=%{public}lldms v=%{public}lldms",
                         spec_.tag.c_str(), static_cast<long long>(backoffMs_),
                         static_cast<long long>(targetAudioAheadMs_),
                         static_cast<long long>(targetVideoAheadMs_));
        } else if (pt == 43) {
            const uint8_t* ptr = nullptr;
            size_t ptrLen = 0;
            if (PbFindBytesField(payload, len, 1, ptr, ptrLen)) {
                redirect_ = BytesToAscii(ptr, ptrLen);
            }
        } else if (pt == 44) {
            const uint8_t* ptr = nullptr;
            size_t ptrLen = 0;
            if (PbFindBytesField(payload, len, 1, ptr, ptrLen)) {
                errorType_ = BytesToAscii(ptr, ptrLen);
            }
            if (PbFindBytesField(payload, len, 3, ptr, ptrLen)) {
                errorCode_ = PbFindVarintField(ptr, ptrLen, 1);
            }
        } else if (pt == 62) {
            endOfTrack_ = true;
        }
    }

    SabrUmpRoundSpec spec_;
    std::shared_ptr<PushStreamSource> webmPush_;
    SabrUmpEventCallback onEvent_;

    std::vector<uint8_t> buf_;
    size_t head_ = 0;
    size_t tail_ = 0;
    int32_t partsCount_ = 0;

    std::unordered_map<int64_t, PendingSeg> pending_;
    int64_t totalBytes_ = 0;
    int64_t mediaBytes_ = 0;
    int32_t nHdr_ = 0;
    int32_t nMed_ = 0;
    int32_t nEnd_ = 0;
    int64_t backoffMs_ = 0;
    int64_t targetAudioAheadMs_ = 0;
    int64_t targetVideoAheadMs_ = 0;
    bool endOfTrack_ = false;
    std::string redirect_;
    std::string errorType_;
    int64_t errorCode_ = -1;
};

} // namespace

SabrUmpRunner::SabrUmpRunner(std::shared_ptr<NativeHttpTransport> http)
    : http_(std::move(http))
{
}

SabrUmpRunner::~SabrUmpRunner()
{
    CancelAll();
}

uint64_t SabrUmpRunner::StartRound(
    SabrUmpRoundSpec spec,
    std::vector<uint8_t> postBody,
    std::shared_ptr<PushStreamSource> webmPush,
    SabrUmpEventCallback onEvent)
{
    const uint64_t handle = nextHandle_.fetch_add(1);
    auto round = std::make_shared<ActiveRound>();
    {
        std::lock_guard<std::mutex> lock(mutex_);
        active_[handle] = round;
    }

    auto http = http_;
    std::thread([this, handle, round, http, spec = std::move(spec),
                 postBody = std::move(postBody), webmPush = std::move(webmPush),
                 onEvent = std::move(onEvent)]() mutable {
        OH_QoS_SetThreadQoS(QOS_USER_INITIATED);
        NativeUmpParser parser(spec, webmPush, onEvent);

        std::map<std::string, std::string> headers;
        headers["Content-Type"] = "application/x-protobuf";
        headers["Accept"] = "application/vnd.yt-ump";
        headers["Origin"] = "https://www.youtube.com";
        headers["Referer"] = "https://www.youtube.com/";
        if (!spec.userAgent.empty()) {
            headers["User-Agent"] = spec.userAgent;
        }

        const uint64_t epoch = http ? http->CurrentEpoch() : 0;
        OH_LOG_Print(LOG_APP, LOG_INFO, kLogDomain, kLogTag,
                     "[%{public}s] native C++ UMP POST start len=%{public}zu webmDirect=%{public}d",
                     spec.tag.c_str(), postBody.size(), (spec.isWebm && webmPush) ? 1 : 0);

        HttpFetchResult fetchRes{};
        if (http) {
            fetchRes = http->PostBinaryStream(
                spec.url, postBody, headers, spec.userAgent,
                spec.connectTimeoutMs, spec.readTimeoutMs,
                epoch, round->aborted,
                [&parser, &round](const uint8_t* data, size_t len) -> bool {
                    if (round->aborted.load()) {
                        return false;
                    }
                    parser.Push(data, len);
                    return !round->aborted.load();
                });
        }

        SabrUmpEvent doneEv;
        doneEv.kind = SabrUmpEventKind::Done;
        doneEv.httpCode = fetchRes.httpCode;
        doneEv.aborted = round->aborted.load() || (fetchRes.status == HttpFetchStatus::ABORTED);
        parser.FillDoneEvent(doneEv);

        OH_LOG_Print(LOG_APP, LOG_INFO, kLogDomain, kLogTag,
                     "[%{public}s] native C++ UMP POST done http=%{public}d ms=%{public}lld bytes=%{public}lld hdr=%{public}d med=%{public}d end=%{public}d eot=%{public}d abort=%{public}d",
                     spec.tag.c_str(), doneEv.httpCode,
                     static_cast<long long>(fetchRes.elapsedUs / 1000LL),
                     static_cast<long long>(doneEv.totalBytes),
                     doneEv.nHdr, doneEv.nMed, doneEv.nEnd,
                     doneEv.endOfTrack ? 1 : 0, doneEv.aborted ? 1 : 0);

        {
            std::lock_guard<std::mutex> lock(mutex_);
            active_.erase(handle);
        }

        if (onEvent) {
            onEvent(std::move(doneEv));
        }
    }).detach();

    return handle;
}

void SabrUmpRunner::CancelRound(uint64_t handle)
{
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = active_.find(handle);
    if (it != active_.end() && it->second) {
        it->second->aborted.store(true);
    }
}

void SabrUmpRunner::CancelAll()
{
    std::lock_guard<std::mutex> lock(mutex_);
    for (auto& kv : active_) {
        if (kv.second) {
            kv.second->aborted.store(true);
        }
    }
}

} // namespace yp_stream
