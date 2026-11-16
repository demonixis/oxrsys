// SPDX-License-Identifier: MPL-2.0

#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <vector>

#include <Protocol.h>

namespace oxr
{

/**
 * Reassembles UDP video packets into whole encoded frames.
 *
 * Keeps a few frames in flight so a late or retransmitted packet completes its own frame instead
 * of resetting a newer one, asks for retransmission while the server still caches the frame, and
 * delivers frames in frame-index order. A frame that cannot be completed in time is abandoned,
 * and because later frames reference it, nothing more is delivered until the next keyframe.
 * Not thread-safe: one receive thread owns it.
 */
class QuestFrameReassembler
{
public:
    using DeliverFn = std::function<void(const uint8_t* data, size_t size,
                                         int64_t presentationTimeNs, uint8_t flags,
                                         uint8_t codec)>;
    using NackFn = std::function<void(const protocol::NackRequest& nack)>;

    static constexpr size_t MaxSlots = 4;
    // An incomplete frame is abandoned this long after its first packet.
    static constexpr int64_t SlotTimeoutNs = 80'000'000;
    // An incomplete frame without new packets for this long asks for retransmission.
    static constexpr int64_t NackStallNs = 10'000'000;
    // Minimum spacing between NACK rounds for one frame, about one Wi-Fi round trip.
    static constexpr int64_t NackRetryNs = 15'000'000;
    static constexpr uint32_t MaxNackRounds = 4;
    // A packet more than this many frames older than the newest frame starts a new stream (the
    // server restarts frame numbering when it reinitializes its encoder); a closer one is late.
    static constexpr int32_t LateFrameWindow = 64;

    QuestFrameReassembler(DeliverFn deliver, NackFn nack);

    void OnPacket(const protocol::VideoPacketHeader& header, const uint8_t* payload,
                  size_t payloadSize, int64_t nowNs);
    // Sends stalled-frame NACKs and abandons expired frames. Call at least every few ms.
    void Tick(int64_t nowNs);

    uint32_t FramesDelivered() const { return framesDelivered_; }
    uint32_t FramesDropped() const { return framesDropped_; }
    uint32_t FecRecoveries() const { return fecRecoveries_; }
    uint32_t NacksSent() const { return nacksSent_; }
    // True after a frame was abandoned and until the next keyframe is delivered.
    bool AwaitingKeyframe() const { return awaitingKeyframe_; }

private:
    struct Slot
    {
        bool active = false;
        bool complete = false;
        uint32_t frameIndex = 0;
        uint32_t totalPackets = 0;
        uint32_t receivedPackets = 0;
        uint32_t highestPacketIndex = 0;
        int64_t timestampNs = 0;
        uint8_t flags = 0;
        uint8_t codec = 0;
        int64_t firstPacketNs = 0;
        int64_t lastProgressNs = 0;
        int64_t lastNackNs = 0;
        uint32_t nackRounds = 0;
        std::vector<uint8_t> data;
        std::vector<uint8_t> packetReceived;
        std::vector<uint16_t> packetSizes;
        uint32_t fecGroupCount = 0;
        std::vector<uint8_t> fecReceived;
        std::vector<uint8_t> fecData;
        std::vector<uint16_t> fecGroupLastPacketSizes;
    };

    Slot* FindSlot(uint32_t frameIndex);
    Slot* OldestSlot();
    Slot* OpenSlot(const protocol::VideoPacketHeader& header, int64_t nowNs);
    void Abandon(Slot& slot);
    void DropAll();
    bool TryFecRecovery(Slot& slot);
    void SendNack(Slot& slot, uint32_t packetLimit, int64_t nowNs);
    void Deliver(Slot& slot);
    void Flush(int64_t nowNs);

    DeliverFn deliver_;
    NackFn nack_;
    std::array<Slot, MaxSlots> slots_;
    std::vector<uint8_t> compactedData_;
    bool hasNewestFrame_ = false;
    uint32_t newestFrameIndex_ = 0;
    bool awaitingKeyframe_ = false;
    uint32_t framesDelivered_ = 0;
    uint32_t framesDropped_ = 0;
    uint32_t fecRecoveries_ = 0;
    uint32_t nacksSent_ = 0;
};

} // namespace oxr
