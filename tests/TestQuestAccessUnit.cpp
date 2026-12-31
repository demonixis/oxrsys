// SPDX-License-Identifier: MPL-2.0

#include <catch2/catch_test_macros.hpp>

#include <cstdint>
#include <vector>

#include "QuestAccessUnit.h"

using oxr::protocol::VideoCodec;
using oxr::quest_decoder::HeldNalUnits;
using oxr::quest_decoder::HoldStatus;
using oxr::quest_decoder::IsSliceNal;
using oxr::quest_decoder::MaxHeldBytes;
using oxr::quest_decoder::NextAwaitingKeyframe;
using oxr::quest_decoder::SubmitStatus;

namespace
{

using Bytes = std::vector<uint8_t>;

Bytes HevcNal(int type)
{
    return {0, 0, 0, 1, static_cast<uint8_t>(type << 1), 1, static_cast<uint8_t>(0xA0 + type)};
}

Bytes HevcNalWithSize(int type, size_t totalSize)
{
    Bytes nal = HevcNal(type);
    nal.resize(totalSize, 0x55);
    return nal;
}

Bytes H264Nal(int type)
{
    return {0, 0, 0, 1, static_cast<uint8_t>(0x60 | type), static_cast<uint8_t>(0xA0 + type)};
}

HoldStatus Hold(HeldNalUnits& held, const Bytes& nal, int64_t presentationTimeUs,
                VideoCodec codec = VideoCodec::H265)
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
        REQUIRE(Hold(held, piece, 1000) == HoldStatus::Held);
    }
    REQUIRE(Hold(held, HevcNal(19), 1000) == HoldStatus::Slice);
    REQUIRE(held.Bytes() == Join(pieces));

    held.Clear();
    REQUIRE(Hold(held, HevcNal(1), 2000) == HoldStatus::Slice);
    REQUIRE(held.Bytes().empty());
}

TEST_CASE("Quest drops held NAL units when the slice of their frame never came", "[quest][decoder]")
{
    HeldNalUnits held;
    REQUIRE(Hold(held, HevcNal(32), 1000) == HoldStatus::Held);
    REQUIRE(Hold(held, HevcNal(33), 2000) == HoldStatus::Held);
    REQUIRE(held.Bytes() == HevcNal(33));
    REQUIRE(Hold(held, HevcNal(1), 3000) == HoldStatus::Slice);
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

TEST_CASE("Quest rejects null and empty NAL inputs without mutating held bytes", "[quest][decoder]")
{
    const Bytes vps = HevcNal(32);

    REQUIRE_FALSE(IsSliceNal(nullptr, 0, VideoCodec::H265));
    REQUIRE_FALSE(IsSliceNal(nullptr, 8, VideoCodec::H265));
    REQUIRE_FALSE(IsSliceNal(nullptr, 8, VideoCodec::H264));
    REQUIRE_FALSE(IsSliceNal(vps.data(), 0, VideoCodec::H265));
    REQUIRE_FALSE(IsSliceNal(vps.data(), 0, VideoCodec::H264));

    HeldNalUnits held;
    REQUIRE(Hold(held, vps, 1000) == HoldStatus::Held);
    REQUIRE(held.Hold(nullptr, 0, 1000, VideoCodec::H265) == HoldStatus::Failed);
    REQUIRE(held.Hold(nullptr, 16, 1000, VideoCodec::H265) == HoldStatus::Failed);
    REQUIRE(held.Hold(vps.data(), 0, 1000, VideoCodec::H265) == HoldStatus::Failed);
    REQUIRE(held.Hold(nullptr, 0, 2000, VideoCodec::H265) == HoldStatus::Failed);
    REQUIRE(held.Bytes() == vps);
}

TEST_CASE("Quest caps held non-slice NAL bytes and fails closed on overflow", "[quest][decoder]")
{
    HeldNalUnits held;
    const Bytes first = HevcNalWithSize(32, MaxHeldBytes);
    REQUIRE(Hold(held, first, 1000) == HoldStatus::Held);
    REQUIRE(held.Bytes().size() == MaxHeldBytes);

    // One more non-slice for the same timestamp exceeds the cap, clears held bytes, and fails closed.
    REQUIRE(Hold(held, HevcNal(39), 1000) == HoldStatus::Failed);
    REQUIRE(held.Bytes().empty());

    // Remaining NALs (including a slice) for the overflowed frame fail closed because parameter sets were lost.
    REQUIRE(Hold(held, HevcNal(33), 1000) == HoldStatus::Failed);
    REQUIRE(Hold(held, HevcNal(19), 1000) == HoldStatus::Failed);
    REQUIRE(held.Bytes().empty());

    // A later timestamp recovers cleanly.
    const Bytes nextVps = HevcNal(32);
    REQUIRE(Hold(held, nextVps, 2000) == HoldStatus::Held);
    REQUIRE(held.Bytes() == nextVps);
    REQUIRE(Hold(held, HevcNal(19), 2000) == HoldStatus::Slice);

    // A single oversized non-slice also fails closed without storing bytes.
    const Bytes oversized = HevcNalWithSize(39, MaxHeldBytes + 1);
    REQUIRE(Hold(held, oversized, 3000) == HoldStatus::Failed);
    REQUIRE(held.Bytes().empty());
}

TEST_CASE("Quest rejects trailing NALs of a failed frame and keeps keyframe gate armed until a slice queues",
          "[quest][decoder]")
{
    // Awaiting a keyframe: held non-slices (VPS/SPS/PPS/SEI) must NOT clear the gate.
    REQUIRE(NextAwaitingKeyframe(true, true, SubmitStatus::Held));
    REQUIRE(NextAwaitingKeyframe(true, false, SubmitStatus::Held));
    // Only a queued keyframe slice clears the gate.
    REQUIRE_FALSE(NextAwaitingKeyframe(true, true, SubmitStatus::Queued));
    REQUIRE(NextAwaitingKeyframe(true, false, SubmitStatus::Queued));
    // Any submission failure arms/keeps the gate armed.
    REQUIRE(NextAwaitingKeyframe(true, true, SubmitStatus::Failed));
    REQUIRE(NextAwaitingKeyframe(false, true, SubmitStatus::Failed));
    REQUIRE(NextAwaitingKeyframe(false, false, SubmitStatus::Failed));
    // Normal streaming stays un-armed for both held non-slices and queued slices.
    REQUIRE_FALSE(NextAwaitingKeyframe(false, false, SubmitStatus::Held));
    REQUIRE_FALSE(NextAwaitingKeyframe(false, false, SubmitStatus::Queued));
    REQUIRE_FALSE(NextAwaitingKeyframe(false, true, SubmitStatus::Held));
    REQUIRE_FALSE(NextAwaitingKeyframe(false, true, SubmitStatus::Queued));

    // If a keyframe's first slice fails MediaCodec submission, trailing SEI and second slices for the same
    // presentation time fail closed instead of submitting without parameter sets or clearing the gate.
    HeldNalUnits held;
    REQUIRE(Hold(held, HevcNal(32), 1000) == HoldStatus::Held);
    REQUIRE(Hold(held, HevcNal(19), 1000) == HoldStatus::Slice);
    held.FailCurrentFrame();
    REQUIRE(held.Bytes().empty());
    REQUIRE(Hold(held, HevcNal(40), 1000) == HoldStatus::Failed);
    REQUIRE(Hold(held, HevcNal(19), 1000) == HoldStatus::Failed);

    // Next keyframe recovers cleanly.
    const Bytes nextVps = HevcNal(32);
    REQUIRE(Hold(held, nextVps, 2000) == HoldStatus::Held);
    REQUIRE(Hold(held, HevcNal(19), 2000) == HoldStatus::Slice);
    REQUIRE(held.Bytes() == nextVps);
    held.ClearBytes();
    // A second slice of a succeeded multi-slice frame is allowed with empty held bytes.
    REQUIRE(Hold(held, HevcNal(19), 2000) == HoldStatus::Slice);
    REQUIRE(held.Bytes().empty());
}
