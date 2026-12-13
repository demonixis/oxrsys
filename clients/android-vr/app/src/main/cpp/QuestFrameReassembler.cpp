// SPDX-License-Identifier: MPL-2.0

#include "QuestFrameReassembler.h"

#include <FecCodec.h>

#include <algorithm>
#include <cstring>
#include <utility>

#if defined(__ANDROID__)
#include <android/log.h>
#define REASSEMBLY_LOG(...) __android_log_print(ANDROID_LOG_INFO, "OXRSys-Network", __VA_ARGS__)
#else
#define REASSEMBLY_LOG(...) ((void)0)
#endif

namespace oxr
{

QuestFrameReassembler::QuestFrameReassembler(DeliverFn deliver, NackFn nack)
    : deliver_(std::move(deliver)), nack_(std::move(nack))
{
}

QuestFrameReassembler::Slot* QuestFrameReassembler::FindIncompleteSlot(uint32_t frameIndex,
                                                                        uint32_t totalPackets)
{
    for (Slot& slot : slots_)
    {
        if (slot.active && !slot.complete &&
            slot.frameIndex == frameIndex && slot.totalPackets == totalPackets)
        {
            return &slot;
        }
    }
    return nullptr;
}

const QuestFrameReassembler::Slot* QuestFrameReassembler::FindCompletedSlot(
    uint32_t frameIndex, uint32_t totalPackets) const
{
    const Slot* newest = nullptr;
    for (const Slot& slot : slots_)
    {
        if (slot.active && slot.complete &&
            slot.frameIndex == frameIndex && slot.totalPackets == totalPackets &&
            (newest == nullptr || slot.sequence > newest->sequence))
        {
            newest = &slot;
        }
    }
    return newest;
}

const QuestFrameReassembler::RetiredGroup* QuestFrameReassembler::FindRetired(
    uint32_t frameIndex, uint32_t totalPackets) const
{
    for (auto it = retiredGroups_.rbegin(); it != retiredGroups_.rend(); ++it)
    {
        if (it->frameIndex == frameIndex && it->totalPackets == totalPackets)
        {
            return &*it;
        }
    }
    return nullptr;
}

void QuestFrameReassembler::Retire(Slot& slot, bool mayReceiveRetransmits)
{
    slot.active = false;
    retiredGroups_.push_back({slot.frameIndex, slot.totalPackets, mayReceiveRetransmits});
    if (retiredGroups_.size() > RetiredGroupCapacity)
    {
        retiredGroups_.erase(retiredGroups_.begin());
    }
}

QuestFrameReassembler::Slot* QuestFrameReassembler::OldestSlot()
{
    Slot* oldest = nullptr;
    int32_t oldestAge = 0;
    for (Slot& slot : slots_)
    {
        if (!slot.active)
        {
            continue;
        }
        // Wrap-aware: frame indices are compared as distances behind the newest frame.
        const int32_t age = static_cast<int32_t>(newestFrameIndex_ - slot.frameIndex);
        if (oldest == nullptr || age > oldestAge ||
            (age == oldestAge && slot.sequence < oldest->sequence))
        {
            oldest = &slot;
            oldestAge = age;
        }
    }
    return oldest;
}

QuestFrameReassembler::Slot* QuestFrameReassembler::OpenSlot(
    const protocol::VideoPacketHeader& header, int64_t nowNs)
{
    Slot* slot = nullptr;
    for (Slot& candidate : slots_)
    {
        if (!candidate.active)
        {
            slot = &candidate;
            break;
        }
    }
    if (slot == nullptr)
    {
        Flush(nowNs);
        for (Slot& candidate : slots_)
        {
            if (!candidate.active)
            {
                slot = &candidate;
                break;
            }
        }
    }
    if (slot == nullptr)
    {
        // Every slot is busy: the oldest frame has fallen too far behind to wait for.
        slot = OldestSlot();
        Abandon(*slot);
        Flush(nowNs);
    }

    slot->active = true;
    slot->complete = false;
    slot->frameIndex = header.frameIndex;
    slot->totalPackets = header.totalPackets;
    slot->sequence = nextSequence_++;
    slot->receivedPackets = 0;
    slot->highestPacketIndex = 0;
    slot->timestampNs = header.presentationTimeNs;
    slot->flags = static_cast<uint8_t>(header.flags & ~protocol::VIDEO_FLAG_FEC);
    slot->codec = header.codec;
    slot->firstPacketNs = nowNs;
    slot->lastProgressNs = nowNs;
    slot->lastNackNs = 0;
    slot->nackRounds = 0;
    const size_t dataBytes = header.totalPackets * protocol::MAX_PACKET_PAYLOAD;
    if (slot->data.size() < dataBytes)
    {
        slot->data.resize(dataBytes);
    }
    slot->packetReceived.assign(header.totalPackets, 0);
    slot->packetSizes.assign(header.totalPackets, 0);
    slot->fecGroupCount = fec::GroupCount(header.totalPackets);
    slot->fecReceived.assign(slot->fecGroupCount, 0);
    const size_t fecBytes = slot->fecGroupCount * protocol::MAX_PACKET_PAYLOAD;
    if (slot->fecData.size() < fecBytes)
    {
        slot->fecData.resize(fecBytes);
    }
    slot->fecGroupLastPacketSizes.assign(slot->fecGroupCount, 0);
    return slot;
}

void QuestFrameReassembler::Abandon(Slot& slot)
{
    const uint32_t dropped = ++framesDropped_;
    if (dropped <= 5 || dropped % 100 == 0)
    {
        REASSEMBLY_LOG("Frame %u dropped (%u/%u packets received, %u NACK rounds)",
                       slot.frameIndex, slot.receivedPackets, slot.totalPackets, slot.nackRounds);
    }
    // Its missing packets may still arrive late; they must not reopen it.
    Retire(slot, true);
    awaitingKeyframe_ = true;
}

void QuestFrameReassembler::DropAll()
{
    for (Slot& slot : slots_)
    {
        if (slot.active)
        {
            Abandon(slot);
        }
    }
    retiredGroups_.clear();
    hasNewestFrame_ = false;
}

void QuestFrameReassembler::OnPacket(const protocol::VideoPacketHeader& header,
                                     const uint8_t* payload, size_t payloadSize, int64_t nowNs)
{
    if (header.totalPackets == 0)
    {
        return;
    }
    payloadSize = std::min(payloadSize, protocol::MAX_PACKET_PAYLOAD);
    const bool fecPacket = (header.flags & protocol::VIDEO_FLAG_FEC) != 0;

    Slot* slot = FindIncompleteSlot(header.frameIndex, header.totalPackets);
    if (slot == nullptr)
    {
        if (hasNewestFrame_)
        {
            const int32_t age = static_cast<int32_t>(newestFrameIndex_ - header.frameIndex);
            if (age > 0 && age < LateFrameWindow)
            {
                // A late or retransmitted packet of a frame that was already delivered or
                // abandoned. It must never disturb the newer frames in flight.
                return;
            }
            if (age >= LateFrameWindow)
            {
                // A restarted stream numbers from 0 again; a very late resend does not.
                if (fecPacket || header.frameIndex >= static_cast<uint32_t>(LateFrameWindow))
                {
                    return;
                }
                DropAll();
            }
        }
        // A finished group's parity follows its data, and retransmits follow only its NACKs.
        // The frame's next NAL unit with the same key starts at its first packet (for example
        // VPS, SPS, and PPS queued behind an incomplete earlier frame).
        const Slot* completed = FindCompletedSlot(header.frameIndex, header.totalPackets);
        if (completed != nullptr &&
            (fecPacket || completed->nackRounds > 0 || header.packetIndex != 0))
        {
            return;
        }
        const RetiredGroup* retired = FindRetired(header.frameIndex, header.totalPackets);
        if (retired != nullptr &&
            (fecPacket || retired->mayReceiveRetransmits || header.packetIndex != 0))
        {
            return;
        }
        if (fecPacket)
        {
            if (header.packetIndex >= fec::GroupCount(header.totalPackets))
            {
                return;
            }
        }
        else if (header.packetIndex >= header.totalPackets)
        {
            return;
        }
        slot = OpenSlot(header, nowNs);
        newestFrameIndex_ = header.frameIndex;
        hasNewestFrame_ = true;
    }

    if (fecPacket)
    {
        const uint32_t group = header.packetIndex;
        if (group < slot->fecGroupCount && !slot->fecReceived[group])
        {
            uint8_t* dst = slot->fecData.data() + group * protocol::MAX_PACKET_PAYLOAD;
            if (payloadSize > 0)
            {
                memcpy(dst, payload, payloadSize);
            }
            if (payloadSize < protocol::MAX_PACKET_PAYLOAD)
            {
                memset(dst + payloadSize, 0, protocol::MAX_PACKET_PAYLOAD - payloadSize);
            }
            slot->fecGroupLastPacketSizes[group] = header.fecGroupLastPacketPayloadSize;
            slot->fecReceived[group] = 1;
            if (!slot->complete && TryFecRecovery(*slot))
            {
                slot->complete = true;
            }
        }
        Flush(nowNs);
        return;
    }

    const uint32_t packetIndex = header.packetIndex;
    if (slot->complete || packetIndex >= slot->totalPackets || slot->packetReceived[packetIndex])
    {
        Flush(nowNs);
        return;
    }

    slot->flags |= static_cast<uint8_t>(header.flags & ~protocol::VIDEO_FLAG_FEC);
    memcpy(slot->data.data() + packetIndex * protocol::MAX_PACKET_PAYLOAD, payload, payloadSize);
    slot->packetReceived[packetIndex] = 1;
    slot->packetSizes[packetIndex] = static_cast<uint16_t>(payloadSize);
    slot->receivedPackets++;
    slot->lastProgressNs = nowNs;
    slot->highestPacketIndex = std::max(slot->highestPacketIndex, packetIndex);

    if (slot->receivedPackets == slot->totalPackets)
    {
        slot->complete = true;
    }
    else if (slot->fecReceived[packetIndex / protocol::FEC_GROUP_SIZE] && TryFecRecovery(*slot))
    {
        slot->complete = true;
    }
    else if (slot->receivedPackets < slot->highestPacketIndex + 1)
    {
        // A hole below this packet: ask for it now rather than after the frame is given up.
        SendNack(*slot, slot->highestPacketIndex, nowNs);
    }
    Flush(nowNs);
}

void QuestFrameReassembler::Tick(int64_t nowNs)
{
    for (Slot& slot : slots_)
    {
        if (slot.active && !slot.complete && nowNs - slot.lastProgressNs >= NackStallNs)
        {
            SendNack(slot, slot.totalPackets, nowNs);
        }
    }
    Flush(nowNs);
}

void QuestFrameReassembler::Flush(int64_t nowNs)
{
    // Deliver in frame order: a complete frame waits while an older one can still be repaired.
    for (Slot* oldest = OldestSlot(); oldest != nullptr; oldest = OldestSlot())
    {
        if (oldest->complete)
        {
            Deliver(*oldest);
        }
        else if (nowNs - oldest->firstPacketNs >= SlotTimeoutNs)
        {
            Abandon(*oldest);
        }
        else
        {
            return;
        }
    }
}

void QuestFrameReassembler::Deliver(Slot& slot)
{
    if (awaitingKeyframe_ && (slot.flags & protocol::VIDEO_FLAG_KEYFRAME) == 0)
    {
        // This frame references a lost one; decoding it would only spread corruption.
        Retire(slot, slot.nackRounds > 0);
        return;
    }
    awaitingKeyframe_ = false;

    size_t totalSize = 0;
    for (uint32_t i = 0; i < slot.totalPackets; i++)
    {
        totalSize += slot.packetSizes[i];
    }

    const uint32_t delivered = ++framesDelivered_;
    if (delivered <= 5 || delivered % 300 == 0)
    {
        REASSEMBLY_LOG("Frame %u complete: %u packets, %zu bytes total",
                       slot.frameIndex, slot.totalPackets, totalSize);
    }

    const uint8_t* frameData = slot.data.data();
    if (slot.totalPackets > 1)
    {
        // Compact the data (remove gaps from fixed-size slots) into a reused buffer.
        compactedData_.resize(totalSize);
        size_t dstOffset = 0;
        for (uint32_t i = 0; i < slot.totalPackets; i++)
        {
            memcpy(compactedData_.data() + dstOffset,
                   slot.data.data() + i * protocol::MAX_PACKET_PAYLOAD, slot.packetSizes[i]);
            dstOffset += slot.packetSizes[i];
        }
        frameData = compactedData_.data();
    }

    Retire(slot, slot.nackRounds > 0);
    if (deliver_)
    {
        deliver_(frameData, totalSize, slot.timestampNs, slot.flags, slot.codec);
    }
}

bool QuestFrameReassembler::TryFecRecovery(Slot& slot)
{
    const uint32_t totalPackets = slot.totalPackets;
    for (uint32_t g = 0; g < slot.fecGroupCount; g++)
    {
        if (!slot.fecReceived[g])
        {
            continue;
        }

        uint32_t groupStart, groupEnd;
        fec::GroupRange(g, totalPackets, groupStart, groupEnd);

        uint32_t missingIdx = UINT32_MAX;
        uint32_t missingCount = 0;
        for (uint32_t i = groupStart; i < groupEnd; i++)
        {
            if (!slot.packetReceived[i])
            {
                missingIdx = i;
                missingCount++;
            }
        }
        if (missingCount != 1)
        {
            continue; // FEC can only recover exactly 1 missing packet per group
        }

        const uint32_t presentCount = (groupEnd - groupStart) - 1;
        std::array<const uint8_t*, protocol::FEC_GROUP_SIZE> presentPtrs = {};
        std::array<uint16_t, protocol::FEC_GROUP_SIZE> presentSizes = {};
        uint32_t p = 0;
        for (uint32_t i = groupStart; i < groupEnd; i++)
        {
            if (i != missingIdx)
            {
                presentPtrs[p] = slot.data.data() + i * protocol::MAX_PACKET_PAYLOAD;
                presentSizes[p] = slot.packetSizes[i];
                p++;
            }
        }

        const uint8_t* fecPayload = slot.fecData.data() + g * protocol::MAX_PACKET_PAYLOAD;
        uint8_t* recoveredSlot = slot.data.data() + missingIdx * protocol::MAX_PACKET_PAYLOAD;
        fec::Decode(presentPtrs.data(), presentSizes.data(), presentCount, fecPayload,
                    recoveredSlot);

        uint16_t recoveredSize = static_cast<uint16_t>(protocol::MAX_PACKET_PAYLOAD);
        if (missingIdx == groupEnd - 1)
        {
            const uint16_t groupLastPacketSize = slot.fecGroupLastPacketSizes[g];
            if (groupLastPacketSize > 0 && groupLastPacketSize <= protocol::MAX_PACKET_PAYLOAD)
            {
                recoveredSize = groupLastPacketSize;
            }
        }

        slot.packetReceived[missingIdx] = 1;
        slot.packetSizes[missingIdx] = recoveredSize;
        slot.receivedPackets++;

        const uint32_t recoveries = ++fecRecoveries_;
        if (recoveries <= 10 || recoveries % 100 == 0)
        {
            REASSEMBLY_LOG("FEC recovered packet %u/%u in frame %u (recovery #%u)",
                           missingIdx, totalPackets, slot.frameIndex, recoveries);
        }
    }

    return slot.receivedPackets == slot.totalPackets;
}

void QuestFrameReassembler::SendNack(Slot& slot, uint32_t packetLimit, int64_t nowNs)
{
    if (!nack_ || slot.nackRounds >= MaxNackRounds ||
        (slot.nackRounds > 0 && nowNs - slot.lastNackNs < NackRetryNs))
    {
        return;
    }

    // NackRequest keeps its existing wire format: one message per 64-packet chunk with holes.
    bool sent = false;
    for (uint32_t start = 0; start < packetLimit; start += 64)
    {
        const uint32_t end = std::min(start + 64u, packetLimit);
        uint64_t bitmask = 0;
        for (uint32_t i = start; i < end; i++)
        {
            if (!slot.packetReceived[i])
            {
                bitmask |= (1ULL << (i - start));
            }
        }
        if (bitmask == 0)
        {
            continue;
        }

        protocol::NackRequest nack = {};
        nack.type = protocol::ControlType::NackRequest;
        nack.frameIndex = slot.frameIndex;
        nack.packetIndexStart = static_cast<uint16_t>(start);
        nack.totalPackets = static_cast<uint16_t>(slot.totalPackets);
        nack.missingBitmask = bitmask;
        nack_(nack);
        sent = true;

        const uint32_t sentCount = ++nacksSent_;
        if (sentCount <= 10 || sentCount % 100 == 0)
        {
            REASSEMBLY_LOG("NACK sent for frame %u: missing %d packets (chunk %u, round %u)",
                           slot.frameIndex, __builtin_popcountll(bitmask), start / 64,
                           slot.nackRounds + 1);
        }
    }

    if (sent)
    {
        slot.nackRounds++;
        slot.lastNackNs = nowNs;
    }
}

} // namespace oxr
