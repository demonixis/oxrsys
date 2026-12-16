// SPDX-License-Identifier: MPL-2.0

#include <catch2/catch_test_macros.hpp>

#include "QuestDisplayRefresh.h"

using namespace oxr;

TEST_CASE("Quest waits for the requested display refresh before connecting", "[quest][refresh]")
{
    // 72 Hz is still active right after requesting 90 Hz.
    REQUIRE_FALSE(quest_refresh::IsSettled(90, 72, 0));
    REQUIRE_FALSE(quest_refresh::IsSettled(90, 72, 2));
    REQUIRE(quest_refresh::IsSettled(90, 90, 66));
}

TEST_CASE("Quest connects when the requested display refresh is refused", "[quest][refresh]")
{
    REQUIRE_FALSE(quest_refresh::IsSettled(90, 72, quest_refresh::SettleTimeoutMs - 1));
    REQUIRE(quest_refresh::IsSettled(90, 72, quest_refresh::SettleTimeoutMs));
}

TEST_CASE("Quest connects at once when no display refresh change is pending", "[quest][refresh]")
{
    REQUIRE(quest_refresh::IsSettled(0, 72, 0));
    REQUIRE(quest_refresh::IsSettled(90, 90, 0));
}

TEST_CASE("Quest display refresh rates are compared as whole hertz", "[quest][refresh]")
{
    REQUIRE(quest_refresh::RoundToHz(72.0f) == 72);
    REQUIRE(quest_refresh::RoundToHz(89.95f) == 90);
    REQUIRE(quest_refresh::RoundToHz(0.0f) == 1);
}
