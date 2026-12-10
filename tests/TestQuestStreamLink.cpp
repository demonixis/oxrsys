// SPDX-License-Identifier: MPL-2.0

#include <catch2/catch_test_macros.hpp>

#include "QuestStreamLink.h"

#include <cstring>
#include <vector>

using namespace oxr::quest_link;

namespace
{
constexpr int64_t Ms = 1'000'000;
constexpr int64_t S = 1'000'000'000;
} // namespace

TEST_CASE("Quest video health waits for the initial video", "[quest][link]")
{
    VideoActivity activity;
    activity.connectedNs = 10 * S;

    REQUIRE(EvaluateVideoHealth(activity, 10 * S + 1 * S) == VideoHealth::Healthy);
    REQUIRE(EvaluateVideoHealth(activity, 10 * S + InitialVideoTimeoutNs) ==
            VideoHealth::NoInitialVideo);
}

TEST_CASE("Quest video health keeps a session whose packets arrive without decoding",
          "[quest][link]")
{
    VideoActivity activity;
    activity.connectedNs = 10 * S;
    activity.lastPacketNs = 10 * S + 50 * Ms;
    REQUIRE(EvaluateVideoHealth(activity, 10 * S + 100 * Ms) == VideoHealth::Healthy);
    REQUIRE(EvaluateVideoHealth(activity, 10 * S + DecodeStallNs) == VideoHealth::Stalled);

    // Packets keep arriving past the initial timeout: still only stalled.
    activity.lastPacketNs = 20 * S;
    REQUIRE(EvaluateVideoHealth(activity, 20 * S + 100 * Ms) == VideoHealth::Stalled);
    REQUIRE(EvaluateVideoHealth(activity, 20 * S + InitialVideoTimeoutNs) ==
            VideoHealth::NoInitialVideo);
}

TEST_CASE("Quest video health survives burst loss while packets arrive", "[quest][link]")
{
    VideoActivity activity;
    activity.connectedNs = 1 * S;
    activity.lastDecodedNs = 10 * S;

    REQUIRE(EvaluateVideoHealth(activity, 10 * S + DecodeStallNs - 1) == VideoHealth::Healthy);
    REQUIRE(EvaluateVideoHealth(activity, 10 * S + DecodeStallNs) == VideoHealth::Stalled);

    activity.lastPacketNs = 14 * S;
    REQUIRE(EvaluateVideoHealth(activity, 15 * S) == VideoHealth::Stalled);
    REQUIRE(EvaluateVideoHealth(activity, 14 * S + StreamSilenceTimeoutNs) ==
            VideoHealth::StreamLost);
}

TEST_CASE("Quest video health declares a silent stream lost", "[quest][link]")
{
    VideoActivity activity;
    activity.connectedNs = 1 * S;
    activity.lastPacketNs = 10 * S;
    activity.lastDecodedNs = 10 * S;

    REQUIRE(EvaluateVideoHealth(activity, 10 * S + StreamSilenceTimeoutNs - 1) ==
            VideoHealth::Stalled);
    REQUIRE(EvaluateVideoHealth(activity, 10 * S + StreamSilenceTimeoutNs) ==
            VideoHealth::StreamLost);
}

TEST_CASE("Quest client repeats ClientConnect only until video arrives", "[quest][link]")
{
    const ServerReplies none;
    REQUIRE_FALSE(ShouldResendClientConnect(0, 1 * S, 1 * S + ClientConnectResendNs - 1, none));
    REQUIRE(ShouldResendClientConnect(0, 1 * S, 1 * S + ClientConnectResendNs, none));
    REQUIRE_FALSE(ShouldResendClientConnect(1, 1 * S, 1 * S + ClientConnectResendNs, none));
}

namespace
{
std::vector<uint8_t> ConnectResultBytes(oxr::protocol::ConnectResultCode code, const char* owner)
{
    oxr::protocol::ConnectResult result;
    result.result = code;
    std::strncpy(result.ownerName, owner, sizeof(result.ownerName) - 1);
    const auto* bytes = reinterpret_cast<const uint8_t*>(&result);
    return std::vector<uint8_t>(bytes, bytes + sizeof(result));
}
} // namespace

TEST_CASE("Quest client records StreamIdle and ConnectResult replies", "[quest][link]")
{
    ServerReplies replies;
    const oxr::protocol::StreamIdle idle;
    REQUIRE(ApplyControlReply(replies, reinterpret_cast<const uint8_t*>(&idle), sizeof(idle), 2 * S));
    REQUIRE(replies.lastReplyNs == 2 * S);
    REQUIRE(replies.lastStreamIdleNs == 2 * S);
    REQUIRE_FALSE(replies.hasConnectResult);

    const std::vector<uint8_t> busy = ConnectResultBytes(oxr::protocol::ConnectResultCode::Busy, "Quest 3");
    REQUIRE(ApplyControlReply(replies, busy.data(), busy.size(), 3 * S));
    REQUIRE(replies.lastReplyNs == 3 * S);
    REQUIRE(replies.lastStreamIdleNs == 2 * S);
    REQUIRE(replies.Refused());
    REQUIRE(replies.ownerName == "Quest 3");

    const std::vector<uint8_t> accepted =
        ConnectResultBytes(oxr::protocol::ConnectResultCode::Accepted, "");
    REQUIRE(ApplyControlReply(replies, accepted.data(), accepted.size(), 4 * S));
    REQUIRE_FALSE(replies.Refused());
    REQUIRE(replies.ownerName.empty());
}

TEST_CASE("Quest client ignores truncated and unrelated control payloads", "[quest][link]")
{
    ServerReplies replies;
    const std::vector<uint8_t> busy = ConnectResultBytes(oxr::protocol::ConnectResultCode::Busy, "Quest 3");
    REQUIRE_FALSE(ApplyControlReply(replies, busy.data(), busy.size() - 1, 1 * S));
    const uint8_t idleTypeOnly = static_cast<uint8_t>(oxr::protocol::MessageType::StreamIdle);
    REQUIRE_FALSE(ApplyControlReply(replies, &idleTypeOnly, 1, 1 * S));
    const uint8_t haptics[16] = {static_cast<uint8_t>(oxr::protocol::ControlType::Haptics)};
    REQUIRE_FALSE(ApplyControlReply(replies, haptics, sizeof(haptics), 1 * S));
    REQUIRE(replies.lastReplyNs == 0);
}

TEST_CASE("Quest client backs off a refused ClientConnect and stops once accepted", "[quest][link]")
{
    ServerReplies replies;
    const std::vector<uint8_t> failed =
        ConnectResultBytes(oxr::protocol::ConnectResultCode::EncoderFailed, "");
    ApplyControlReply(replies, failed.data(), failed.size(), 1 * S);
    REQUIRE_FALSE(ShouldResendClientConnect(0, 1 * S, 1 * S + ClientConnectResendNs, replies));
    REQUIRE(ShouldResendClientConnect(0, 1 * S, 1 * S + ClientConnectRetryNs, replies));

    const std::vector<uint8_t> accepted =
        ConnectResultBytes(oxr::protocol::ConnectResultCode::Accepted, "");
    ApplyControlReply(replies, accepted.data(), accepted.size(), 2 * S);
    REQUIRE_FALSE(ShouldResendClientConnect(0, 1 * S, 10 * S, replies));
}

TEST_CASE("Quest video health waits for the app while the server sends StreamIdle", "[quest][link]")
{
    VideoActivity activity;
    activity.connectedNs = 10 * S;
    activity.lastServerReplyNs = 14 * S;
    activity.lastStreamIdleNs = 14 * S;
    // Past the initial timeout from the connection, but the server said it is idle.
    REQUIRE(EvaluateVideoHealth(activity, 16 * S) == VideoHealth::WaitingForApp);
    // StreamIdle stopped too: the server is gone after the usual timeout.
    REQUIRE(EvaluateVideoHealth(activity, 14 * S + InitialVideoTimeoutNs) ==
            VideoHealth::NoInitialVideo);
}

TEST_CASE("Quest video health keeps a decoded stream while the app stalls", "[quest][link]")
{
    VideoActivity activity;
    activity.connectedNs = 1 * S;
    activity.lastDecodedNs = 10 * S;
    activity.lastPacketNs = 10 * S;
    activity.lastServerReplyNs = 13 * S;
    activity.lastStreamIdleNs = 13 * S;
    REQUIRE(EvaluateVideoHealth(activity, 13 * S + 100 * Ms) == VideoHealth::WaitingForApp);
    REQUIRE(EvaluateVideoHealth(activity, 13 * S + StreamSilenceTimeoutNs) == VideoHealth::StreamLost);

    // Video packets newer than the last StreamIdle: the app is back and frames are on their way.
    activity.lastPacketNs = 13 * S + 50 * Ms;
    REQUIRE(EvaluateVideoHealth(activity, 13 * S + 100 * Ms) == VideoHealth::Stalled);
}

TEST_CASE("A busy reply keeps a connection waiting without video alive", "[quest][link]")
{
    VideoActivity activity;
    activity.connectedNs = 10 * S;
    activity.lastServerReplyNs = 13 * S;
    REQUIRE(EvaluateVideoHealth(activity, 10 * S + InitialVideoTimeoutNs) == VideoHealth::Healthy);
    REQUIRE(EvaluateVideoHealth(activity, 13 * S + InitialVideoTimeoutNs) ==
            VideoHealth::NoInitialVideo);
}

TEST_CASE("Quest shell explains why the server sends no video", "[quest][link]")
{
    ServerReplies replies;
    REQUIRE(TextForServerWait(replies, VideoHealth::Healthy, "Studio Mac").status.empty());

    const ServerWaitText idle = TextForServerWait(replies, VideoHealth::WaitingForApp, "Studio Mac");
    REQUIRE(idle.status == "Waiting for app");
    REQUIRE(idle.hint.line1 == "Waiting for the app on");
    REQUIRE(idle.hint.line2 == "Studio Mac");

    const std::vector<uint8_t> busy =
        ConnectResultBytes(oxr::protocol::ConnectResultCode::Busy, "Quest 3 (Bob's)");
    ApplyControlReply(replies, busy.data(), busy.size(), 1 * S);
    const ServerWaitText busyText = TextForServerWait(replies, VideoHealth::Healthy, "Studio Mac");
    REQUIRE(busyText.status == "Server busy");
    REQUIRE(busyText.hint.line1 == "Studio Mac is streaming");
    REQUIRE(busyText.hint.line2 == "to Quest 3 Bobs");

    const std::vector<uint8_t> failed =
        ConnectResultBytes(oxr::protocol::ConnectResultCode::EncoderFailed, "");
    ApplyControlReply(replies, failed.data(), failed.size(), 2 * S);
    const ServerWaitText failedText = TextForServerWait(replies, VideoHealth::Healthy, "Studio Mac");
    REQUIRE(failedText.status == "Encoder failed - retrying");
    REQUIRE(failedText.hint.line1 == "Video encoder failed on");
    REQUIRE(failedText.hint.line2 == "Studio Mac");
}

TEST_CASE("Quest shell explains a connection without video", "[quest][link]")
{
    const ShellHint hint =
        HintForConnectionLoss("no initial video frames for 5 seconds", "Studio Mac");
    REQUIRE(hint.line1 == "No video from Studio Mac");
    REQUIRE(hint.line2 == "Is an OpenXR app running?");
}

TEST_CASE("Quest shell hint keeps only glyphs the panel font can draw", "[quest][link]")
{
    const ShellHint hint =
        HintForConnectionLoss("no video packets for 2 seconds", "Sergey's MacBook Pro (2)");
    REQUIRE(hint.line1 == "Lost video from Sergeys Ma");
    REQUIRE(hint.line1.size() == ShellHintLineChars);
    REQUIRE(hint.line2.size() <= ShellHintLineChars);

    REQUIRE(HintForConnectionLoss("USB TCP video socket closed", "").line1 ==
            "USB link to the Mac closed");
}

TEST_CASE("Quest shell shows no hint for unmapped reasons", "[quest][link]")
{
    const ShellHint hint = HintForConnectionLoss("networking stopped", "Mac");
    REQUIRE(hint.line1.empty());
    REQUIRE(hint.line2.empty());
    REQUIRE(HintForConnectionLoss(nullptr, "Mac").line1.empty());
}
