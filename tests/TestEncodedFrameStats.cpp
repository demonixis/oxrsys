// SPDX-License-Identifier: MPL-2.0

#include <catch2/catch_test_macros.hpp>

#include <limits>

#include "EncodedFrameStats.h"

TEST_CASE("Encoded frame byte summary: min, median, max and frames under 20 percent of the median",
          "[streaming][telemetry]")
{
    SECTION("empty window")
    {
        const EncodedFrameBytesSummary s = SummarizeEncodedFrameBytes({});
        CHECK(s.count == 0);
        CHECK(s.small == 0);
    }
    SECTION("duplicates show up as small frames")
    {
        // Median 50000: the 9999 frame is under 20 % (10000), the 10000 one is not.
        const EncodedFrameBytesSummary s =
            SummarizeEncodedFrameBytes({50000, 9999, 60000, 10000, 50000, 240000, 40000});
        CHECK(s.count == 7);
        CHECK(s.min == 9999);
        CHECK(s.median == 50000);
        CHECK(s.max == 240000);
        CHECK(s.small == 1);
    }
    SECTION("even count takes the lower middle")
    {
        const EncodedFrameBytesSummary s = SummarizeEncodedFrameBytes({4, 1, 3, 2});
        CHECK(s.median == 2);
        CHECK(s.small == 0);
    }
    SECTION("zero median and large size_t values do not underflow or overflow")
    {
        const EncodedFrameBytesSummary zeros = SummarizeEncodedFrameBytes({0, 0, 0});
        CHECK(zeros.median == 0);
        CHECK(zeros.small == 0);

        constexpr size_t kMax = std::numeric_limits<size_t>::max();
        constexpr size_t kSmallThreshold = (kMax - 1) / 5;
        const EncodedFrameBytesSummary large =
            SummarizeEncodedFrameBytes({kSmallThreshold, kSmallThreshold + 1, kMax, kMax, kMax});
        CHECK(large.median == kMax);
        CHECK(large.small == 1);

        const EncodedFrameBytesSummary allLarge = SummarizeEncodedFrameBytes({kMax, kMax, kMax});
        CHECK(allLarge.median == kMax);
        CHECK(allLarge.small == 0);
    }
}
