// SPDX-License-Identifier: MPL-2.0

#pragma once

#include <algorithm>
#include <cctype>
#include <cstdint>
#include <cstring>
#include <string>

#include <Protocol.h>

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
// A ClientConnect the server refused (busy) or could not serve (encoder failed) is retried this often.
constexpr int64_t ClientConnectRetryNs = 3'000'000'000;

enum class VideoHealth
{
    Healthy,
    // Not decoding, but packets still arrive (or may still): ask for a keyframe, keep the session.
    Stalled,
    // No video, but the server's StreamIdle says the OpenXR app submits no frames.
    WaitingForApp,
    NoInitialVideo,
    StreamLost,
};

// Times are steady-clock nanoseconds; 0 means "never".
struct VideoActivity
{
    int64_t connectedNs = 0;
    int64_t lastPacketNs = 0;
    int64_t lastDecodedNs = 0;
    // Control replies (CLIENT_CAPABILITY_CONTROL_REPLIES): the last StreamIdle or ConnectResult,
    // and the last StreamIdle alone.
    int64_t lastServerReplyNs = 0;
    int64_t lastStreamIdleNs = 0;
};

// Packet arrival is tracked separately from frame completion: a lossy link keeps delivering
// packets while no whole frame decodes, which must not be mistaken for a server that went away.
// A control reply also shows that the server is there, and a StreamIdle newer than the last video
// packet means the server has no frames to send.
inline VideoHealth EvaluateVideoHealth(const VideoActivity& activity, int64_t nowNs)
{
    const bool waitingForApp =
        activity.lastStreamIdleNs != 0 && activity.lastStreamIdleNs >= activity.lastPacketNs;
    if (activity.lastDecodedNs == 0)
    {
        const int64_t lastSign = std::max({activity.connectedNs, activity.lastPacketNs,
                                           activity.lastServerReplyNs});
        if (nowNs - lastSign >= InitialVideoTimeoutNs)
        {
            return VideoHealth::NoInitialVideo;
        }
        if (waitingForApp)
        {
            return VideoHealth::WaitingForApp;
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
    const int64_t lastSign = std::max({activity.lastDecodedNs, activity.lastPacketNs,
                                       activity.lastServerReplyNs});
    if (nowNs - lastSign >= StreamSilenceTimeoutNs)
    {
        return VideoHealth::StreamLost;
    }
    return waitingForApp ? VideoHealth::WaitingForApp : VideoHealth::Stalled;
}

// What the server's control replies said about the current connection.
struct ServerReplies
{
    int64_t lastReplyNs = 0;      // last StreamIdle or ConnectResult
    int64_t lastStreamIdleNs = 0;
    bool hasConnectResult = false;
    protocol::ConnectResultCode connectResult = protocol::ConnectResultCode::Accepted;
    std::string ownerName; // the session owner named by a Busy result

    bool Refused() const
    {
        return hasConnectResult && (connectResult == protocol::ConnectResultCode::Busy ||
                                    connectResult == protocol::ConnectResultCode::EncoderFailed);
    }
};

// Records a StreamIdle or ConnectResult payload. Returns false for any other payload.
inline bool ApplyControlReply(ServerReplies& replies, const uint8_t* data, size_t size, int64_t nowNs)
{
    if (data == nullptr || size < 1)
    {
        return false;
    }
    if (data[0] == static_cast<uint8_t>(protocol::MessageType::StreamIdle) &&
        size >= sizeof(protocol::StreamIdle))
    {
        replies.lastReplyNs = nowNs;
        replies.lastStreamIdleNs = nowNs;
        return true;
    }
    if (data[0] == static_cast<uint8_t>(protocol::MessageType::ConnectResult) &&
        size >= sizeof(protocol::ConnectResult))
    {
        protocol::ConnectResult result = {};
        std::memcpy(&result, data, sizeof(result));
        replies.lastReplyNs = nowNs;
        replies.hasConnectResult = true;
        replies.connectResult = result.result;
        replies.ownerName.assign(result.ownerName, strnlen(result.ownerName, sizeof(result.ownerName)));
        return true;
    }
    return false;
}

// Returns true when a control payload is the server's 1-byte ServerDisconnect message.
inline bool IsServerDisconnect(const uint8_t* data, size_t size)
{
    return data != nullptr && size >= 1 &&
           data[0] == static_cast<uint8_t>(protocol::MessageType::ServerDisconnect);
}

// Validates required ServerAnnounce fields before configuring a streaming connection.
inline bool IsValidServerAnnounce(const protocol::ServerAnnounce& server)
{
    return server.type == protocol::MessageType::ServerAnnounce &&
           server.versionMajor == 1 &&
           server.renderWidth >= 2 &&
           server.renderHeight > 0 &&
           server.videoPort != 0 &&
           server.trackingPort != 0;
}

// Until video arrives, ClientConnect is resent every ClientConnectResendNs while the server has not
// answered, every ClientConnectRetryNs after it refused, and not at all once it accepted.
inline bool ShouldResendClientConnect(uint32_t videoPacketsReceived, int64_t lastSentNs,
                                      int64_t nowNs, const ServerReplies& replies)
{
    if (videoPacketsReceived != 0 || (replies.hasConnectResult && !replies.Refused()))
    {
        return false;
    }
    const int64_t interval = replies.Refused() ? ClientConnectRetryNs : ClientConnectResendNs;
    return nowNs - lastSentNs >= interval;
}

// Width of one shell hint line in panel glyphs.
constexpr size_t ShellHintLineChars = 26;

// Two short lines that tell the user what the last connection loss means and what to check.
struct ShellHint
{
    std::string line1;
    std::string line2;
};

// The shell font has letters, digits, and a few symbols, so a name keeps only letters, digits,
// spaces, '-' and '.'.
inline std::string ShellName(const char* value, const char* fallback)
{
    std::string name;
    for (const char* ch = value; ch != nullptr && *ch != '\0'; ++ch)
    {
        const unsigned char c = static_cast<unsigned char>(*ch);
        if (std::isalnum(c) || c == ' ' || c == '-' || c == '.')
        {
            name.push_back(static_cast<char>(c));
        }
    }
    return name.empty() ? fallback : name;
}

inline void ClampShellHint(ShellHint& hint)
{
    hint.line1.resize(std::min(hint.line1.size(), ShellHintLineChars));
    hint.line2.resize(std::min(hint.line2.size(), ShellHintLineChars));
}

// Maps an internal connection-loss reason to shell text.
inline ShellHint HintForConnectionLoss(const char* reason, const char* serverName)
{
    const std::string name = ShellName(serverName, "the Mac");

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
    ClampShellHint(hint);
    return hint;
}

// Shell status and hint while the server answers without video. An empty status means the
// replies have nothing to show.
struct ServerWaitText
{
    std::string status;
    ShellHint hint;
};

inline ServerWaitText TextForServerWait(const ServerReplies& replies, VideoHealth health,
                                        const char* serverName)
{
    const std::string name = ShellName(serverName, "the Mac");
    ServerWaitText text;
    if (health == VideoHealth::WaitingForApp)
    {
        text = {"Waiting for app", {"Waiting for the app on", name}};
    }
    else if (replies.Refused() && replies.connectResult == protocol::ConnectResultCode::Busy)
    {
        text = {"Server busy",
                {name + " is streaming", "to " + ShellName(replies.ownerName.c_str(), "another headset")}};
    }
    else if (replies.Refused())
    {
        text = {"Encoder failed - retrying", {"Video encoder failed on", name}};
    }
    ClampShellHint(text.hint);
    return text;
}

} // namespace oxr::quest_link
