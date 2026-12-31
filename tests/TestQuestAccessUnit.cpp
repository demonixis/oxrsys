// SPDX-License-Identifier: MPL-2.0

#include <catch2/catch_test_macros.hpp>

#include <cstdint>
#include <vector>

#include "QuestAccessUnit.h"

using oxr::protocol::VideoCodec;
using oxr::quest_decoder::HeldNalUnits;
using oxr::quest_decoder::IsSliceNal;

namespace
{

using Bytes = std::vector<uint8_t>;

Bytes HevcNal(int type)
{
    return {0, 0, 0, 1, static_cast<uint8_t>(type << 1), 1, static_cast<uint8_t>(0xA0 + type)};
}

Bytes H264Nal(int type)
{
    return {0, 0, 0, 1, static_cast<uint8_t>(0x60 | type), static_cast<uint8_t>(0xA0 + type)};
}

bool Hold(HeldNalUnits& held, const Bytes& nal, int64_t presentationTimeUs, VideoCodec codec = VideoCodec::H265)
{
    return held.Hold(nal.data(), nal.size(), presentationTimeUs, codec);
}

Bytes Join(const std::vector<Bytes>& nals)
{
    Bytes joined;
    for (const Bytes& nal : nals)
    {
        joined.insert(joined.end(), nal.begin(), nal.end());
    }
    return joined;
}

} // namespace

TEST_CASE("Quest holds a keyframe's parameter sets and SEI for its slice", "[quest][decoder]")
{
    HeldNalUnits held;
    const std::vector<Bytes> pieces = {HevcNal(32), HevcNal(33), HevcNal(34), HevcNal(39)};
    for (const Bytes& piece : pieces)
    {
        REQUIRE(Hold(held, piece, 1000));
    }
    REQUIRE_FALSE(Hold(held, HevcNal(19), 1000));
    REQUIRE(held.Bytes() == Join(pieces));

    held.Clear();
    REQUIRE_FALSE(Hold(held, HevcNal(1), 2000));
    REQUIRE(held.Bytes().empty());
}

TEST_CASE("Quest drops held NAL units when the slice of their frame never came", "[quest][decoder]")
{
    HeldNalUnits held;
    REQUIRE(Hold(held, HevcNal(32), 1000));
    REQUIRE(Hold(held, HevcNal(33), 2000));
    REQUIRE(held.Bytes() == HevcNal(33));
    REQUIRE_FALSE(Hold(held, HevcNal(1), 3000));
    REQUIRE(held.Bytes().empty());
}

TEST_CASE("Quest tells slices from other NAL units", "[quest][decoder]")
{
    for (int type = 0; type < 64; ++type)
    {
        CAPTURE(type);
        const Bytes nal = HevcNal(type);
        REQUIRE(IsSliceNal(nal.data(), nal.size(), VideoCodec::H265) == (type < 32));
    }
    for (int type = 0; type < 32; ++type)
    {
        CAPTURE(type);
        const Bytes nal = H264Nal(type);
        REQUIRE(IsSliceNal(nal.data(), nal.size(), VideoCodec::H264) == (type >= 1 && type <= 5));
    }

    const Bytes shortStartCode = {0, 0, 1, 33 << 1, 1};
    REQUIRE_FALSE(IsSliceNal(shortStartCode.data(), shortStartCode.size(), VideoCodec::H265));
    const Bytes noStartCode = {33 << 1, 1, 2, 3, 4};
    REQUIRE(IsSliceNal(noStartCode.data(), noStartCode.size(), VideoCodec::H265));
}
