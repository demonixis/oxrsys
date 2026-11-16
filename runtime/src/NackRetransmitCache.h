// SPDX-License-Identifier: MPL-2.0

#pragma once

#include <Protocol.h>

#include <array>
#include <chrono>
#include <cstdint>
#include <cstring>
#include <vector>

namespace oxrsys
{

// Recently sent UDP video packets, kept so a NackRequest can be answered. The video send thread
// sends each NAL unit as its own packet run under the frame index: a P-frame is one run, a
// keyframe up to four (parameter sets and slices), so 64 runs hold at least the last 16 frames.
// A run's slot is shrunk when it held more than twice the packets it needs, so memory follows
// the current bitrate rather than the largest keyframe ever cached. Not thread-safe:
// StreamingServer guards it with the packet dispatch mutex.
class NackRetransmitCache
{
public:
    static constexpr size_t kSlotCount = 64;
    // A packet resent this recently is not resent again: the client NACKs a gap on every
    // packet that arrives after it, and duplicate resends only add to the congestion.
    static constexpr int64_t kResendDedupeWindowNs =
        std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::milliseconds(3)).count();

    struct Packet
    {
        std::array<uint8_t, oxr::protocol::VIDEO_PACKET_SIZE> data = {};
        size_t size = 0;
    };

    // Starts caching one NAL unit's packet run and returns its slot.
    size_t BeginNal(uint32_t frameIndex, uint16_t packetCount)
    {
        const size_t slotIndex = writeIndex_++ % kSlotCount;
        Slot& slot = slots_[slotIndex];
        slot.frameIndex = frameIndex;
        slot.packetCount = packetCount;
        slot.complete = false;
        slot.packets.resize(packetCount);
        if (slot.packets.capacity() > 2 * static_cast<size_t>(packetCount))
        {
            slot.packets.shrink_to_fit();
        }
        for (CachedPacket& packet : slot.packets)
        {
            packet.packet.size = 0;
            packet.lastResentNs = 0;
        }
        return slotIndex;
    }

    void StorePacket(size_t slotIndex, uint32_t frameIndex, uint16_t packetIndex,
                     const uint8_t* data, size_t size)
    {
        Slot& slot = slots_[slotIndex % kSlotCount];
        if (slot.frameIndex != frameIndex || packetIndex >= slot.packets.size() ||
            size > oxr::protocol::VIDEO_PACKET_SIZE)
        {
            return;
        }
        Packet& packet = slot.packets[packetIndex].packet;
        std::memcpy(packet.data.data(), data, size);
        packet.size = size;
    }

    // The run is advertised to NACKs only once all its packets have been stored.
    void CompleteNal(size_t slotIndex, uint32_t frameIndex)
    {
        Slot& slot = slots_[slotIndex % kSlotCount];
        if (slot.frameIndex == frameIndex)
        {
            slot.complete = true;
        }
    }

    // Appends the requested packets to out, skipping any resent within kResendDedupeWindowNs,
    // and marks them resent. Returns false when the requested run is not in the cache.
    bool CollectRetransmits(const oxr::protocol::NackRequest& request, int64_t nowNs,
                            std::vector<Packet>& out)
    {
        Slot* found = FindRun(request.frameIndex, request.totalPackets);
        if (found == nullptr)
        {
            return false;
        }

        for (uint32_t bit = 0; bit < 64; bit++)
        {
            if (!(request.missingBitmask & (1ULL << bit)))
            {
                continue;
            }
            const uint32_t packetIndex = request.packetIndexStart + bit;
            if (packetIndex >= found->packets.size())
            {
                continue;
            }
            CachedPacket& cached = found->packets[packetIndex];
            if (cached.packet.size == 0 ||
                (cached.lastResentNs != 0 && nowNs - cached.lastResentNs < kResendDedupeWindowNs))
            {
                continue;
            }
            cached.lastResentNs = nowNs;
            out.push_back(cached.packet);
        }
        return true;
    }

    // A resend that could not be sent is not a resend: the next NACK for it is answered again.
    void ForgetResend(uint32_t frameIndex, uint16_t totalPackets, uint16_t packetIndex)
    {
        Slot* slot = FindRun(frameIndex, totalPackets);
        if (slot != nullptr && packetIndex < slot->packets.size())
        {
            slot->packets[packetIndex].lastResentNs = 0;
        }
    }

    // Forgets every run and releases its memory.
    void Clear()
    {
        slots_ = {};
        writeIndex_ = 0;
    }

private:
    struct CachedPacket
    {
        Packet packet;
        int64_t lastResentNs = 0;
    };

    struct Slot
    {
        uint32_t frameIndex = 0;
        uint16_t packetCount = 0;
        bool complete = false;
        std::vector<CachedPacket> packets;
    };

    Slot* FindRun(uint32_t frameIndex, uint16_t packetCount)
    {
        // Newest first: a frame index can only repeat across a reconnect, which clears the cache.
        for (size_t age = 1; age <= kSlotCount; age++)
        {
            Slot& slot = slots_[(writeIndex_ - age) % kSlotCount];
            if (slot.complete && slot.frameIndex == frameIndex && slot.packetCount == packetCount)
            {
                return &slot;
            }
        }
        return nullptr;
    }

    std::array<Slot, kSlotCount> slots_;
    size_t writeIndex_ = 0;
};

} // namespace oxrsys
