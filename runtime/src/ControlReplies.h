// SPDX-License-Identifier: MPL-2.0

#pragma once

#include <algorithm>
#include <cstdint>
#include <cstring>
#include <string>

#include <Protocol.h>

// Pure decisions behind the StreamIdle and ConnectResult control replies, factored out of
// StreamingServer so they are unit-testable without a live session. Both replies go only to
// clients that advertise CLIENT_CAPABILITY_CONTROL_REPLIES.
namespace oxrsys
{

// The runtime sends video only when the application submits frames. While it submits none
// (loading screens, shader compiles), StreamIdle tells the headset the server is still there.
constexpr int64_t kStreamIdleIntervalNs = 250'000'000;

// True when no video frame has been sent for kStreamIdleIntervalNs and the last StreamIdle is at
// least that old. lastVideoSentNs starts at the time the client was admitted.
inline bool ShouldSendStreamIdle(int64_t lastVideoSentNs, int64_t lastIdleSentNs, int64_t nowNs)
{
    return nowNs - lastVideoSentNs >= kStreamIdleIntervalNs &&
           nowNs - lastIdleSentNs >= kStreamIdleIntervalNs;
}

inline bool SupportsControlReplies(const oxr::protocol::ClientConnect& clientConnect)
{
    return (clientConnect.clientCapabilities & oxr::protocol::CLIENT_CAPABILITY_CONTROL_REPLIES) != 0;
}

// ownerName is kept only for Busy and truncated to fit with its terminator.
inline oxr::protocol::ConnectResult BuildConnectResult(oxr::protocol::ConnectResultCode result,
                                                       const std::string& ownerName)
{
    oxr::protocol::ConnectResult message;
    message.result = result;
    if (result == oxr::protocol::ConnectResultCode::Busy)
    {
        const size_t length = std::min(ownerName.size(), sizeof(message.ownerName) - 1);
        std::memcpy(message.ownerName, ownerName.data(), length);
    }
    return message;
}

} // namespace oxrsys
