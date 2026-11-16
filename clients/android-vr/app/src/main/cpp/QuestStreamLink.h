// SPDX-License-Identifier: MPL-2.0

#pragma once

#include <algorithm>
#include <cctype>
#include <cstdint>
#include <cstring>
#include <string>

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

// Width of one shell hint line in panel glyphs.
constexpr size_t ShellHintLineChars = 26;

// Two short lines that tell the user what the last connection loss means and what to check.
struct ShellHint
{
    std::string line1;
    std::string line2;
};

// Maps an internal connection-loss reason to shell text. The shell font has letters, digits, and
// a few symbols, so the server name keeps only letters, digits, spaces, '-' and '.'.
inline ShellHint HintForConnectionLoss(const char* reason, const char* serverName)
{
    std::string name;
    for (const char* ch = serverName; ch != nullptr && *ch != '\0'; ++ch)
    {
        const unsigned char c = static_cast<unsigned char>(*ch);
        if (std::isalnum(c) || c == ' ' || c == '-' || c == '.')
        {
            name.push_back(static_cast<char>(c));
        }
    }
    if (name.empty())
    {
        name = "the Mac";
    }

    ShellHint hint;
    if (reason == nullptr)
    {
        return hint;
    }
    if (std::strcmp(reason, "no initial video frames for 5 seconds") == 0)
    {
        hint = {"No video from " + name, "Is an OpenXR app running?"};
    }
    else if (std::strcmp(reason, "no video packets for 2 seconds") == 0)
    {
        hint = {"Lost video from " + name, "Check Wi-Fi or the Mac app"};
    }
    else if (std::strcmp(reason, "server disconnected") == 0)
    {
        hint = {"Stream ended by " + name, "Waiting for the next app"};
    }
    else if (std::strcmp(reason, "USB control socket closed") == 0 ||
             std::strcmp(reason, "USB TCP video socket closed") == 0)
    {
        hint = {"USB link to " + name + " closed", "Check cable and OXRSys Home"};
    }
    else if (std::strcmp(reason, "control socket receive failed") == 0)
    {
        hint = {"Lost contact with " + name, "Check Wi-Fi and the Mac"};
    }
    hint.line1.resize(std::min(hint.line1.size(), ShellHintLineChars));
    hint.line2.resize(std::min(hint.line2.size(), ShellHintLineChars));
    return hint;
}

} // namespace oxr::quest_link
