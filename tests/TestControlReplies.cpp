// SPDX-License-Identifier: MPL-2.0

#include <catch2/catch_test_macros.hpp>

#include "ControlReplies.h"

#include <string>

using namespace oxrsys;
using oxr::protocol::ConnectResultCode;

namespace
{
constexpr int64_t Ms = 1'000'000;
constexpr int64_t S = 1'000'000'000;
} // namespace

TEST_CASE("StreamIdle starts once no video has been sent for the idle interval", "[control-replies]")
{
    const int64_t admittedNs = 10 * S;
    REQUIRE_FALSE(ShouldSendStreamIdle(admittedNs, 0, admittedNs + 100 * Ms));
    REQUIRE(ShouldSendStreamIdle(admittedNs, 0, admittedNs + kStreamIdleIntervalNs));
}

TEST_CASE("StreamIdle repeats at the idle interval while the application submits nothing",
          "[control-replies]")
{
    const int64_t lastVideoNs = 10 * S;
    const int64_t lastIdleNs = 11 * S;
    REQUIRE_FALSE(ShouldSendStreamIdle(lastVideoNs, lastIdleNs, lastIdleNs + 100 * Ms));
    REQUIRE(ShouldSendStreamIdle(lastVideoNs, lastIdleNs, lastIdleNs + kStreamIdleIntervalNs));
}

TEST_CASE("StreamIdle stops while video frames are sent", "[control-replies]")
{
    const int64_t nowNs = 20 * S;
    REQUIRE_FALSE(ShouldSendStreamIdle(nowNs - 11 * Ms, 0, nowNs));
    REQUIRE_FALSE(ShouldSendStreamIdle(nowNs - kStreamIdleIntervalNs + 1, 0, nowNs));
}

TEST_CASE("Control replies follow the client capability bit", "[control-replies]")
{
    oxr::protocol::ClientConnect connect = {};
    REQUIRE_FALSE(SupportsControlReplies(connect));
    connect.clientCapabilities = oxr::protocol::CLIENT_CAPABILITY_TEN_BIT_ENCODING;
    REQUIRE_FALSE(SupportsControlReplies(connect));
    connect.clientCapabilities |= oxr::protocol::CLIENT_CAPABILITY_CONTROL_REPLIES;
    REQUIRE(SupportsControlReplies(connect));
}

TEST_CASE("A busy ConnectResult names the session owner within its bounded field",
          "[control-replies]")
{
    const oxr::protocol::ConnectResult busy = BuildConnectResult(ConnectResultCode::Busy, "Quest 3");
    REQUIRE(busy.type == oxr::protocol::MessageType::ConnectResult);
    REQUIRE(busy.result == ConnectResultCode::Busy);
    REQUIRE(std::string(busy.ownerName) == "Quest 3");

    const std::string longName(100, 'x');
    const oxr::protocol::ConnectResult truncated = BuildConnectResult(ConnectResultCode::Busy, longName);
    REQUIRE(truncated.ownerName[sizeof(truncated.ownerName) - 1] == '\0');
    REQUIRE(std::string(truncated.ownerName) == longName.substr(0, sizeof(truncated.ownerName) - 1));
}

TEST_CASE("Only a busy ConnectResult carries an owner name", "[control-replies]")
{
    const oxr::protocol::ConnectResult accepted =
        BuildConnectResult(ConnectResultCode::Accepted, "Quest 3");
    REQUIRE(accepted.result == ConnectResultCode::Accepted);
    REQUIRE(accepted.ownerName[0] == '\0');

    const oxr::protocol::ConnectResult failed =
        BuildConnectResult(ConnectResultCode::EncoderFailed, "Quest 3");
    REQUIRE(failed.result == ConnectResultCode::EncoderFailed);
    REQUIRE(failed.ownerName[0] == '\0');
}
