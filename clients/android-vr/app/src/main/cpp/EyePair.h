// SPDX-License-Identifier: MPL-2.0
#pragma once
#include <cstdint>

namespace oxr
{
// The network thread updates this bit mask under the decoder lock.
// A successful keyframe only repairs the reference chain for its own eye.
inline uint8_t UpdateKeyframeMask(uint8_t waiting, uint8_t eye, bool key, bool submitted)
{
    if (!submitted) return waiting | eye;
    return key ? waiting & ~eye : waiting;
}

// Preserve fresh pairs in order. Once an image is about two 72 Hz refreshes
// old, prefer catching up to a newer pair over retaining another frame of lag.
inline bool ShouldCatchUp(int64_t receivedNs, int64_t acquiredNs)
{
    return receivedNs <= 0 || acquiredNs < receivedNs || acquiredNs - receivedNs >= 28000000;
}

enum class EyePair { DiscardLeft, DiscardRight, Present };

// A host loading a map can go silent for many seconds. Only count continuous
// video input without paired output toward a decoder stall.
struct DualWatchdog
{
    int64_t startMs = 0;
    int64_t lastInputMs = 0;
    void Input(int64_t now)
    {
        if (!lastInputMs || now - lastInputMs > 250) startMs = now;
        lastInputMs = now;
    }
    void Presented(int64_t now) { startMs = now; }
    bool Stalled(int64_t now) const
    {
        return lastInputMs && now - lastInputMs <= 250 && now - startMs >= 1500;
    }
};

// Run under the decoder lock. A failure first falls back to packed video.
// Only sustained healthy playback can spend the one automatic retry.
class DualRecovery
{
public:
    bool CanOffer() const { return !packed; }
    bool Fail()
    {
        if (packed) return false;
        packed = true;
        ResetStreak();
        return true;
    }
    void ResetStreak() { firstMs = lastMs = 0; }
    bool OnPackedFrame(int64_t nowMs)
    {
        if (!packed || retried) return false;
        if (!firstMs || nowMs - lastMs > 250 || nowMs < lastMs) firstMs = nowMs;
        lastMs = nowMs;
        if (nowMs - firstMs < 30000) return false;
        retried = true;
        packed = false;
        return true;
    }
private:
    bool packed = false, retried = false;
    int64_t firstMs = 0, lastMs = 0;
};

inline EyePair SelectEyePair(int64_t left, int64_t right, int64_t last)
{
    if (left <= last) return EyePair::DiscardLeft;
    if (right <= last) return EyePair::DiscardRight;
    if (left < right) return EyePair::DiscardLeft;
    if (right < left) return EyePair::DiscardRight;
    return EyePair::Present;
}
}
