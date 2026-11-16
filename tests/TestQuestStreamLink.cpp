// SPDX-License-Identifier: MPL-2.0

#include <catch2/catch_test_macros.hpp>

#include "QuestStreamLink.h"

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
    REQUIRE_FALSE(ShouldResendClientConnect(0, 1 * S, 1 * S + ClientConnectResendNs - 1));
    REQUIRE(ShouldResendClientConnect(0, 1 * S, 1 * S + ClientConnectResendNs));
    REQUIRE_FALSE(ShouldResendClientConnect(1, 1 * S, 1 * S + ClientConnectResendNs));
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
