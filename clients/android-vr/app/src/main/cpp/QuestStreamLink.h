// SPDX-License-Identifier: MPL-2.0

#pragma once

#include <algorithm>
#include <cstdint>

namespace oxr::quest_link
{

// Without a decoded frame yet, the server gets this long since the connection or its last packet.
constexpr int64_t InitialVideoTimeoutNs = 5'000'000'000;
// After video has decoded, this long without a packet or a decoded frame means the server is gone.
constexpr int64_t StreamSilenceTimeoutNs = 2'000'000'000;
// No decoded frame for this long while connected asks for a keyframe.
constexpr int64_t DecodeStallNs = 200'000'000;
// UDP ClientConnect is repeated at this interval until the first video packet arrives; the
// initial video timeout bounds the retries.
constexpr int64_t ClientConnectResendNs = 500'000'000;

enum class VideoHealth
{
    Healthy,
    // Not decoding, but packets still arrive (or may still): ask for a keyframe, keep the session.
    Stalled,
    NoInitialVideo,
    StreamLost,
};

// Times are steady-clock nanoseconds; 0 means "never".
struct VideoActivity
{
    int64_t connectedNs = 0;
    int64_t lastPacketNs = 0;
    int64_t lastDecodedNs = 0;
};

// Packet arrival is tracked separately from frame completion: a lossy link keeps delivering
// packets while no whole frame decodes, which must not be mistaken for a server that went away.
inline VideoHealth EvaluateVideoHealth(const VideoActivity& activity, int64_t nowNs)
{
    if (activity.lastDecodedNs == 0)
    {
        const int64_t lastSign = std::max(activity.connectedNs, activity.lastPacketNs);
        if (nowNs - lastSign >= InitialVideoTimeoutNs)
        {
            return VideoHealth::NoInitialVideo;
        }
        const bool packetsArrive = activity.lastPacketNs != 0;
        return packetsArrive && nowNs - activity.connectedNs >= DecodeStallNs
            ? VideoHealth::Stalled
            : VideoHealth::Healthy;
    }

    if (nowNs - activity.lastDecodedNs < DecodeStallNs)
    {
        return VideoHealth::Healthy;
    }
    const int64_t lastSign = std::max(activity.lastDecodedNs, activity.lastPacketNs);
    return nowNs - lastSign >= StreamSilenceTimeoutNs ? VideoHealth::StreamLost
                                                      : VideoHealth::Stalled;
}

inline bool ShouldResendClientConnect(uint32_t videoPacketsReceived, int64_t lastSentNs,
                                      int64_t nowNs)
{
    return videoPacketsReceived == 0 && nowNs - lastSentNs >= ClientConnectResendNs;
}

} // namespace oxr::quest_link
