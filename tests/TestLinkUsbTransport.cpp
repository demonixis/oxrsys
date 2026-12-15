// SPDX-License-Identifier: MPL-2.0

#include "LinkUsbTransport.h"
#include "LinkUsbSession.h"

#include <catch2/catch_test_macros.hpp>

using namespace oxrsys::link;

TEST_CASE("USB Link clock sync keeps the menu alive but cannot prolong a stalled launch", "[link][usb]")
{
    using namespace std::chrono_literals;
    LinkUsbDeadlines deadlines;
    const LinkUsbDeadlines::Time start{};
    CHECK_FALSE(deadlines.Expired(start + 1h));
    deadlines.control = start + 5s;
    CHECK(deadlines.Expired(start + 5s));
    for (int i = 1; i <= 60; ++i)
    {
        const auto now = start + i * 1s;
        REQUIRE_FALSE(deadlines.Expired(now));
        deadlines.control = now + 5s;
    }

    deadlines.BeginLaunch(start + 60s);
    for (int i = 61; i < 70; ++i)
    {
        const auto now = start + i * 1s;
        REQUIRE_FALSE(deadlines.Expired(now));
        deadlines.control = now + 5s;
        deadlines.BeginLaunch(now);
    }
    CHECK(deadlines.Expired(start + 70s));
    deadlines = {};
    CHECK_FALSE(deadlines.Expired(start + 70s));
}

TEST_CASE("Quest Link USB recognizes XRSP on legacy and current composites", "[link][usb]")
{
    CHECK(IsXrspInterface(0xff, 0x89, 1));
    CHECK(IsXrspInterface(0xff, 0x8a, 1));
    CHECK_FALSE(IsXrspInterface(0xff, 0x42, 1)); // ADB
    CHECK_FALSE(IsXrspInterface(0xff, 0x8b, 1)); // Commlib
    CHECK_FALSE(IsXrspInterface(0xff, 0x8c, 1)); // Highwind
    CHECK_FALSE(IsXrspInterface(0x02, 0x0d, 0)); // CDC-NCM
    CHECK_FALSE(IsXrspInterface(0x02, 0x8a, 1));
    CHECK_FALSE(IsXrspInterface(0xff, 0x8a, -1));
}

TEST_CASE("Quest Link USB selects only Highwind on the active XRSP headset", "[link][usb]")
{
    CHECK(IsHighwindInterface(0xff, 0x8c, 1));
    CHECK_FALSE(IsHighwindInterface(0xff, 0x89, 1)); // Legacy XRSP
    CHECK_FALSE(IsHighwindInterface(0xff, 0x8a, 1)); // XRSP
    CHECK_FALSE(IsHighwindInterface(0xff, 0x8b, 1)); // Crosswind
    CHECK_FALSE(IsHighwindInterface(0xff, 0x42, 1)); // ADB
    CHECK_FALSE(IsHighwindInterface(0x02, 0x8c, 1));
    CHECK_FALSE(IsHighwindInterface(0xff, 0x8c, 0));

    CHECK(MatchesHighwindLocation(0x01240000, 0x01240000));
    CHECK_FALSE(MatchesHighwindLocation(0x01240000, 0x01250000));
    CHECK_FALSE(MatchesHighwindLocation(0x01240000, 0));
    CHECK_FALSE(MatchesHighwindLocation(0, 0));
}

TEST_CASE("Quest Link USB rejects unrelated devices even with an XRSP descriptor", "[link][usb]")
{
    for (uint16_t product : {0x0137, 0x0182, 0x0183, 0x0186, 0x5010, 0x5013, 0x5017, 0x5018, 0x501a})
    {
        CAPTURE(product);
        CHECK(IsQuestLinkDevice(0x2833, product));
        CHECK_FALSE(IsQuestLinkDevice(0x2d40, product));
    }
    CHECK_FALSE(IsQuestLinkDevice(0x2833, 0x0083)); // Sleeping mass storage device
    CHECK_FALSE(IsQuestLinkDevice(0x2833, 0x5014));
    CHECK_FALSE(IsQuestLinkDevice(0x2833, 0x501b));
}
