// SPDX-License-Identifier: MPL-2.0

#include <catch2/catch_test_macros.hpp>

#include "NackRetransmitCache.h"

#include <cstdint>
#include <vector>

using oxrsys::NackRetransmitCache;

namespace
{

constexpr int64_t kMs = 1'000'000;

// Caches one NAL run whose packet i carries the byte pattern (frameIndex + i).
void CacheRun(NackRetransmitCache& cache, uint32_t frameIndex, uint16_t packetCount)
{
    const size_t slot = cache.BeginNal(frameIndex, packetCount);
    for (uint16_t i = 0; i < packetCount; i++)
    {
        const uint8_t bytes[4] = {static_cast<uint8_t>(frameIndex + i), 1, 2, 3};
        cache.StorePacket(slot, frameIndex, i, bytes, sizeof(bytes));
    }
    cache.CompleteNal(slot, frameIndex);
}

oxr::protocol::NackRequest Nack(uint32_t frameIndex, uint16_t totalPackets, uint64_t bitmask,
                                uint16_t packetIndexStart = 0)
{
    oxr::protocol::NackRequest request = {};
    request.frameIndex = frameIndex;
    request.totalPackets = totalPackets;
    request.packetIndexStart = packetIndexStart;
    request.missingBitmask = bitmask;
    return request;
}

} // namespace

TEST_CASE("NACK cache: holds at least the last 16 frames of keyframe runs", "[nack-cache]")
{
    NackRetransmitCache cache;
    // Worst case: every frame is a keyframe sent as four NAL runs.
    for (uint32_t frame = 0; frame < 40; frame++)
    {
        for (uint16_t run = 0; run < 4; run++)
        {
            CacheRun(cache, frame, static_cast<uint16_t>(10 + run));
        }
    }

    std::vector<NackRetransmitCache::Packet> out;
    for (uint32_t frame = 40 - 16; frame < 40; frame++)
    {
        CHECK(cache.CollectRetransmits(Nack(frame, 13, 0x1), 1'000 * kMs, out));
    }
    CHECK(out.size() == 16);
    CHECK_FALSE(cache.CollectRetransmits(Nack(40 - 17, 10, 0x1), 1'000 * kMs, out));
}

TEST_CASE("NACK cache: returns the requested packets", "[nack-cache]")
{
    NackRetransmitCache cache;
    CacheRun(cache, 7, 20);

    std::vector<NackRetransmitCache::Packet> out;
    REQUIRE(cache.CollectRetransmits(Nack(7, 20, 0b101, /*packetIndexStart=*/16), 1'000 * kMs, out));
    REQUIRE(out.size() == 2);
    CHECK(out[0].size == 4);
    CHECK(out[0].data[0] == 7 + 16);
    CHECK(out[1].data[0] == 7 + 18);

    // Bits past the end of the run are ignored, and a run with another packet count is not a match.
    out.clear();
    CHECK(cache.CollectRetransmits(Nack(7, 20, 0b11, /*packetIndexStart=*/19), 1'000 * kMs, out));
    CHECK(out.size() == 1);
    CHECK_FALSE(cache.CollectRetransmits(Nack(7, 21, 0x1), 1'000 * kMs, out));
}

TEST_CASE("NACK cache: a run is not advertised before it is complete", "[nack-cache]")
{
    NackRetransmitCache cache;
    const size_t slot = cache.BeginNal(3, 2);
    const uint8_t bytes[1] = {9};
    cache.StorePacket(slot, 3, 0, bytes, sizeof(bytes));

    std::vector<NackRetransmitCache::Packet> out;
    CHECK_FALSE(cache.CollectRetransmits(Nack(3, 2, 0x1), 1'000 * kMs, out));
    cache.CompleteNal(slot, 3);
    CHECK(cache.CollectRetransmits(Nack(3, 2, 0x1), 1'000 * kMs, out));
    // Packet 1 was never stored, so it cannot be resent.
    out.clear();
    CHECK(cache.CollectRetransmits(Nack(3, 2, 0x2), 1'000 * kMs, out));
    CHECK(out.empty());
}

TEST_CASE("NACK cache: a packet resent within 3 ms is not resent again", "[nack-cache]")
{
    NackRetransmitCache cache;
    CacheRun(cache, 5, 8);
    REQUIRE(NackRetransmitCache::kResendDedupeWindowNs == 3 * kMs);

    std::vector<NackRetransmitCache::Packet> out;
    REQUIRE(cache.CollectRetransmits(Nack(5, 8, 0b11), 1'000 * kMs, out));
    CHECK(out.size() == 2);

    // The client NACKs the same gap again 1 ms later, together with a new one.
    out.clear();
    REQUIRE(cache.CollectRetransmits(Nack(5, 8, 0b111), 1'001 * kMs, out));
    REQUIRE(out.size() == 1);
    CHECK(out[0].data[0] == 5 + 2);

    // After the window the original packets may be resent again.
    out.clear();
    REQUIRE(cache.CollectRetransmits(Nack(5, 8, 0b11), 1'003 * kMs, out));
    CHECK(out.size() == 2);
}

TEST_CASE("NACK cache: a resend that failed to send is answered again at once", "[nack-cache]")
{
    NackRetransmitCache cache;
    CacheRun(cache, 5, 8);

    std::vector<NackRetransmitCache::Packet> out;
    REQUIRE(cache.CollectRetransmits(Nack(5, 8, 0b11), 1'000 * kMs, out));
    REQUIRE(out.size() == 2);

    // Packet 1's send failed; packet 0 went out.
    cache.ForgetResend(5, 8, 1);
    out.clear();
    REQUIRE(cache.CollectRetransmits(Nack(5, 8, 0b11), 1'001 * kMs, out));
    REQUIRE(out.size() == 1);
    CHECK(out[0].data[0] == 5 + 1);

    // A failure reported for a run that is not cached changes nothing.
    cache.ForgetResend(6, 8, 0);
    cache.ForgetResend(5, 7, 0);
    cache.ForgetResend(5, 8, 100);
    out.clear();
    REQUIRE(cache.CollectRetransmits(Nack(5, 8, 0b1), 1'001 * kMs, out));
    CHECK(out.empty());
}

TEST_CASE("NACK cache: reusing a slot forgets the previous run's resend times", "[nack-cache]")
{
    NackRetransmitCache cache;
    CacheRun(cache, 0, 4);
    std::vector<NackRetransmitCache::Packet> out;
    REQUIRE(cache.CollectRetransmits(Nack(0, 4, 0x1), 1'000 * kMs, out));

    for (uint32_t frame = 1; frame <= NackRetransmitCache::kSlotCount; frame++)
    {
        CacheRun(cache, frame, 4);
    }
    // Frame 64 now occupies frame 0's slot and was never resent.
    out.clear();
    REQUIRE(cache.CollectRetransmits(Nack(NackRetransmitCache::kSlotCount, 4, 0x1),
                                     1'000 * kMs, out));
    CHECK(out.size() == 1);
    CHECK_FALSE(cache.CollectRetransmits(Nack(0, 4, 0x1), 1'000 * kMs, out));
}

TEST_CASE("NACK cache: clear forgets every run", "[nack-cache]")
{
    NackRetransmitCache cache;
    CacheRun(cache, 3, 4);
    cache.Clear();
    std::vector<NackRetransmitCache::Packet> out;
    CHECK_FALSE(cache.CollectRetransmits(Nack(3, 4, 0x1), 1'000 * kMs, out));
    CHECK(out.empty());
}
