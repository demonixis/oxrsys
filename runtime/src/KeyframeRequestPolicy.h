// SPDX-License-Identifier: MPL-2.0

#pragma once

#include <chrono>
#include <cstdint>

// Coalesces client keyframe requests. A client that loses packets asks for an IDR on every
// damaged frame (up to 10 times a second), and every forced IDR is a large frame that can
// cause more loss. One IDR answers all requests that arrive while it is pending and shortly
// after it is sent; a request after that window forces a new one, so real recovery is never
// starved. Not thread-safe: StreamingServer guards it with a mutex.
namespace oxrsys
{

// Requests within this long after an IDR was sent are answered by that IDR.
constexpr int64_t kKeyframeCoalesceWindowNs =
    std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::milliseconds(200)).count();
// A forced IDR that has not been sent after this long (the encoder dropped the frame, or the
// app stopped submitting) no longer holds requests back.
constexpr int64_t kKeyframePendingTimeoutNs =
    std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::milliseconds(300)).count();

class KeyframeRequestCoalescer
{
public:
    // A client asked for a keyframe. Returns true when an IDR should be forced.
    bool OnRequest(int64_t nowNs)
    {
        if (pending_ && nowNs - pendingSinceNs_ < kKeyframePendingTimeoutNs)
        {
            return false;
        }
        if (!pending_ && lastSentNs_ != 0 && nowNs - lastSentNs_ < kKeyframeCoalesceWindowNs)
        {
            return false;
        }
        pending_ = true;
        pendingSinceNs_ = nowNs;
        return true;
    }

    // The server forced an IDR on its own (an encoded P-frame was dropped before it was sent).
    // Requests the same damage provokes coalesce into that IDR.
    void OnForced(int64_t nowNs)
    {
        pending_ = true;
        pendingSinceNs_ = nowNs;
    }

    // Any keyframe was sent, whether forced or periodic.
    void OnKeyframeSent(int64_t nowNs)
    {
        pending_ = false;
        lastSentNs_ = nowNs;
    }

    void Reset() { *this = KeyframeRequestCoalescer(); }

private:
    bool pending_ = false;
    int64_t pendingSinceNs_ = 0;
    int64_t lastSentNs_ = 0;
};

} // namespace oxrsys
