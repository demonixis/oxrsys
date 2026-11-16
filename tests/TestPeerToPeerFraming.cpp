// SPDX-License-Identifier: MPL-2.0

#include <catch2/catch_test_macros.hpp>

#include "PeerToPeerFraming.h"

#include <cstdint>
#include <cstring>
#include <vector>

using oxrsys::peer_to_peer::Channel;
using oxrsys::peer_to_peer::FrameInPlace;
using oxrsys::peer_to_peer::Unframe;

TEST_CASE("Peer-to-peer channel tags match the shared link spec", "[peer-to-peer]")
{
    CHECK(static_cast<uint8_t>(Channel::Video) == 0x01);
    CHECK(static_cast<uint8_t>(Channel::Tracking) == 0x02);
    CHECK(static_cast<uint8_t>(Channel::Control) == 0x03);
    CHECK(oxrsys::peer_to_peer::kTagSize == 1);
}

TEST_CASE("Peer-to-peer framing round-trips every channel unmodified", "[peer-to-peer]")
{
    const uint8_t datagram[] = {0x04, 0x00, 0xff, 0x7f, 0x80};
    for (const Channel channel : {Channel::Video, Channel::Tracking, Channel::Control})
    {
        std::vector<uint8_t> frame(1 + sizeof(datagram));
        std::memcpy(frame.data() + 1, datagram, sizeof(datagram));
        const size_t framedSize = FrameInPlace(frame.data(), channel, sizeof(datagram));
        REQUIRE(framedSize == sizeof(datagram) + 1);
        CHECK(frame[0] == static_cast<uint8_t>(channel));

        Channel decodedChannel = Channel::Video;
        const uint8_t* decoded = nullptr;
        size_t decodedSize = 0;
        REQUIRE(Unframe(frame.data(), framedSize, decodedChannel, decoded, decodedSize));
        CHECK(decodedChannel == channel);
        CHECK(decoded == frame.data() + 1);
        REQUIRE(decodedSize == sizeof(datagram));
        CHECK(std::memcmp(decoded, datagram, sizeof(datagram)) == 0);
    }
}

TEST_CASE("Peer-to-peer framing keeps a one-byte datagram", "[peer-to-peer]")
{
    // DiscoveryRequest and ServerDisconnect are one-byte control datagrams.
    const uint8_t frame[] = {0x03, 0x04};
    Channel channel = Channel::Video;
    const uint8_t* datagram = nullptr;
    size_t datagramSize = 0;
    REQUIRE(Unframe(frame, sizeof(frame), channel, datagram, datagramSize));
    CHECK(channel == Channel::Control);
    CHECK(datagramSize == 1);
    CHECK(datagram[0] == 0x04);
}

TEST_CASE("Peer-to-peer framing rejects empty datagrams and unknown tags", "[peer-to-peer]")
{
    Channel channel = Channel::Video;
    const uint8_t* datagram = nullptr;
    size_t datagramSize = 0;

    const uint8_t tagOnly[] = {0x02};
    CHECK_FALSE(Unframe(tagOnly, sizeof(tagOnly), channel, datagram, datagramSize));
    CHECK_FALSE(Unframe(tagOnly, 0, channel, datagram, datagramSize));

    for (const uint8_t tag : {uint8_t{0x00}, uint8_t{0x04}, uint8_t{0xff}})
    {
        const uint8_t frame[] = {tag, 0x01, 0x02};
        CHECK_FALSE(Unframe(frame, sizeof(frame), channel, datagram, datagramSize));
    }
    CHECK(datagram == nullptr);
    CHECK(datagramSize == 0);
}

TEST_CASE("Wi-Fi discovery waits for the peer-to-peer link only until it is advertised", "[peer-to-peer]")
{
    using oxrsys::peer_to_peer::WifiDiscoveryHeld;
    const int64_t holdUntilNs = 2'000'000'000;
    REQUIRE(WifiDiscoveryHeld(false, 500'000'000, holdUntilNs));
    REQUIRE_FALSE(WifiDiscoveryHeld(true, 500'000'000, holdUntilNs));
    REQUIRE_FALSE(WifiDiscoveryHeld(false, holdUntilNs, holdUntilNs));
    // No link configured: the hold deadline stays 0 and discovery answers at once.
    REQUIRE_FALSE(WifiDiscoveryHeld(false, 500'000'000, 0));
}
