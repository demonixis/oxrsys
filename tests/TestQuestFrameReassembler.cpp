// SPDX-License-Identifier: MPL-2.0

#include <catch2/catch_test_macros.hpp>

#include "QuestFrameReassembler.h"

#include <FecCodec.h>

#include <algorithm>
#include <cstring>
#include <vector>

using namespace oxr;

namespace
{

constexpr int64_t Ms = 1'000'000;

struct Delivered
{
    std::vector<uint8_t> data;
    uint8_t flags = 0;
};

struct Harness
{
    std::vector<Delivered> frames;
    std::vector<protocol::NackRequest> nacks;
    QuestFrameReassembler reassembler{
        [this](const uint8_t* data, size_t size, int64_t, uint8_t flags, uint8_t)
        {
            frames.push_back({std::vector<uint8_t>(data, data + size), flags});
        },
        [this](const protocol::NackRequest& nack) { nacks.push_back(nack); }};

    // Payload byte i of packet p in frame f is (f * 31 + p * 7 + i) & 0xFF.
    static std::vector<uint8_t> Payload(uint32_t frame, uint32_t packet, size_t size)
    {
        std::vector<uint8_t> payload(size);
        for (size_t i = 0; i < size; i++)
        {
            payload[i] = static_cast<uint8_t>(frame * 31 + packet * 7 + i);
        }
        return payload;
    }

    static size_t PacketSize(uint32_t packet, uint32_t total)
    {
        return packet + 1 == total ? 100 : protocol::MAX_PACKET_PAYLOAD;
    }

    void Send(uint32_t frame, uint32_t packet, uint32_t total, int64_t nowNs,
              uint8_t flags = protocol::VIDEO_FLAG_STEREO)
    {
        protocol::VideoPacketHeader header = {};
        header.frameIndex = frame;
        header.packetIndex = static_cast<uint16_t>(packet);
        header.totalPackets = static_cast<uint16_t>(total);
        header.flags = flags;
        const std::vector<uint8_t> payload = Payload(frame, packet, PacketSize(packet, total));
        header.payloadSize = static_cast<uint16_t>(payload.size());
        reassembler.OnPacket(header, payload.data(), payload.size(), nowNs);
    }

    void SendFec(uint32_t frame, uint32_t group, uint32_t total, int64_t nowNs)
    {
        uint32_t start = 0;
        uint32_t end = 0;
        fec::GroupRange(group, total, start, end);
        std::vector<std::vector<uint8_t>> payloads;
        std::vector<const uint8_t*> pointers;
        std::vector<uint16_t> sizes;
        for (uint32_t p = start; p < end; p++)
        {
            payloads.push_back(Payload(frame, p, PacketSize(p, total)));
        }
        for (const auto& payload : payloads)
        {
            pointers.push_back(payload.data());
            sizes.push_back(static_cast<uint16_t>(payload.size()));
        }
        uint8_t parity[protocol::MAX_PACKET_PAYLOAD];
        fec::Encode(pointers.data(), sizes.data(), end - start, parity);

        protocol::VideoPacketHeader header = {};
        header.frameIndex = frame;
        header.packetIndex = static_cast<uint16_t>(group);
        header.totalPackets = static_cast<uint16_t>(total);
        header.flags = protocol::VIDEO_FLAG_FEC | protocol::VIDEO_FLAG_STEREO;
        header.payloadSize = protocol::MAX_PACKET_PAYLOAD;
        header.fecGroupLastPacketPayloadSize = sizes.back();
        reassembler.OnPacket(header, parity, sizeof(parity), nowNs);
    }

    void SendFrame(uint32_t frame, uint32_t total, int64_t nowNs, uint32_t skipPacket = UINT32_MAX)
    {
        for (uint32_t p = 0; p < total; p++)
        {
            if (p != skipPacket)
            {
                Send(frame, p, total, nowNs);
            }
        }
    }

    static std::vector<uint8_t> Expected(uint32_t frame, uint32_t total)
    {
        std::vector<uint8_t> data;
        for (uint32_t p = 0; p < total; p++)
        {
            const std::vector<uint8_t> payload = Payload(frame, p, PacketSize(p, total));
            data.insert(data.end(), payload.begin(), payload.end());
        }
        return data;
    }
};

} // namespace

TEST_CASE("Quest reassembler delivers a complete frame", "[quest][reassembly]")
{
    Harness h;
    h.SendFrame(10, 3, 0);

    REQUIRE(h.frames.size() == 1);
    REQUIRE(h.frames[0].data == Harness::Expected(10, 3));
    REQUIRE(h.nacks.empty());
    REQUIRE(h.reassembler.FramesDropped() == 0);
}

TEST_CASE("Quest reassembler NACKs a mid-frame hole before the frame is abandoned",
          "[quest][reassembly]")
{
    Harness h;
    h.Send(5, 0, 4, 0);
    h.Send(5, 2, 4, 1 * Ms);

    REQUIRE(h.nacks.size() == 1);
    REQUIRE(h.nacks[0].type == protocol::ControlType::NackRequest);
    REQUIRE(h.nacks[0].frameIndex == 5);
    REQUIRE(h.nacks[0].packetIndexStart == 0);
    REQUIRE(h.nacks[0].totalPackets == 4);
    REQUIRE(h.nacks[0].missingBitmask == 0x2);

    // A second hole right away is rate-limited.
    h.Send(5, 3, 4, 2 * Ms);
    REQUIRE(h.nacks.size() == 1);

    // The retransmission completes the frame.
    h.Send(5, 1, 4, 6 * Ms);
    REQUIRE(h.frames.size() == 1);
    REQUIRE(h.frames[0].data == Harness::Expected(5, 4));
    REQUIRE(h.reassembler.FramesDropped() == 0);
}

TEST_CASE("Quest reassembler NACKs a stalled frame's missing tail", "[quest][reassembly]")
{
    Harness h;
    h.Send(7, 0, 3, 0);
    h.reassembler.Tick(QuestFrameReassembler::NackStallNs - 1);
    REQUIRE(h.nacks.empty());

    h.reassembler.Tick(QuestFrameReassembler::NackStallNs);
    REQUIRE(h.nacks.size() == 1);
    REQUIRE(h.nacks[0].missingBitmask == 0x6);

    // Retries are spaced and bounded.
    for (int64_t t = QuestFrameReassembler::NackStallNs; t < QuestFrameReassembler::SlotTimeoutNs;
         t += Ms)
    {
        h.reassembler.Tick(t);
    }
    REQUIRE(h.nacks.size() == QuestFrameReassembler::MaxNackRounds);
}

TEST_CASE("Quest reassembler NACK chunks cover frames over 64 packets", "[quest][reassembly]")
{
    Harness h;
    for (uint32_t p = 0; p < 130; p++)
    {
        if (p != 3 && p != 70)
        {
            h.Send(1, p, 130, 0);
        }
    }
    h.reassembler.Tick(QuestFrameReassembler::NackStallNs);

    // The first hole was already NACKed when packet 4 arrived; the stall round lists both.
    REQUIRE(h.nacks.size() == 1);
    REQUIRE(h.nacks[0].missingBitmask == (1ULL << 3));
    h.reassembler.Tick(QuestFrameReassembler::NackStallNs + QuestFrameReassembler::NackRetryNs);
    REQUIRE(h.nacks.size() == 3);
    REQUIRE(h.nacks[1].packetIndexStart == 0);
    REQUIRE(h.nacks[1].missingBitmask == (1ULL << 3));
    REQUIRE(h.nacks[2].packetIndexStart == 64);
    REQUIRE(h.nacks[2].missingBitmask == (1ULL << 6));
    REQUIRE(h.nacks[2].totalPackets == 130);
}

TEST_CASE("Quest reassembler keeps a newer frame when an older retransmit arrives late",
          "[quest][reassembly]")
{
    Harness h;
    h.Send(20, 0, 2, 0);  // frame 20 is missing packet 1
    h.Send(21, 0, 2, 1 * Ms);
    h.Send(20, 1, 2, 2 * Ms);  // retransmit completes frame 20
    h.Send(21, 1, 2, 3 * Ms);

    REQUIRE(h.frames.size() == 2);
    REQUIRE(h.frames[0].data == Harness::Expected(20, 2));
    REQUIRE(h.frames[1].data == Harness::Expected(21, 2));
    REQUIRE(h.reassembler.FramesDropped() == 0);
}

TEST_CASE("Quest reassembler ignores packets of a finished frame", "[quest][reassembly]")
{
    Harness h;
    h.SendFrame(30, 2, 0);
    h.Send(31, 0, 2, 1 * Ms);
    h.Send(30, 1, 2, 2 * Ms);  // duplicate of a delivered frame
    h.Send(31, 1, 2, 3 * Ms);

    REQUIRE(h.frames.size() == 2);
    REQUIRE(h.frames[1].data == Harness::Expected(31, 2));
    REQUIRE(h.reassembler.FramesDropped() == 0);
}

TEST_CASE("Quest reassembler delivers in order and abandons an expired frame",
          "[quest][reassembly]")
{
    Harness h;
    h.Send(40, 0, 2, 0);   // never completes
    h.SendFrame(41, 2, 1 * Ms);
    REQUIRE(h.frames.empty());  // 41 waits for 40

    h.reassembler.Tick(QuestFrameReassembler::SlotTimeoutNs - 1);
    REQUIRE(h.frames.empty());
    REQUIRE_FALSE(h.reassembler.AwaitingKeyframe());

    h.reassembler.Tick(QuestFrameReassembler::SlotTimeoutNs);
    REQUIRE(h.reassembler.FramesDropped() == 1);
    // 41 references the abandoned frame, so it is not handed to the decoder.
    REQUIRE(h.frames.empty());
    REQUIRE(h.reassembler.AwaitingKeyframe());
}

TEST_CASE("Quest reassembler resumes delivery at the next keyframe", "[quest][reassembly]")
{
    Harness h;
    h.Send(50, 0, 2, 0);
    h.reassembler.Tick(QuestFrameReassembler::SlotTimeoutNs);
    REQUIRE(h.reassembler.AwaitingKeyframe());

    const int64_t t = QuestFrameReassembler::SlotTimeoutNs;
    h.SendFrame(51, 2, t);
    REQUIRE(h.frames.empty());

    h.Send(52, 0, 2, t, protocol::VIDEO_FLAG_STEREO | protocol::VIDEO_FLAG_KEYFRAME);
    h.Send(52, 1, 2, t, protocol::VIDEO_FLAG_STEREO | protocol::VIDEO_FLAG_KEYFRAME);
    h.SendFrame(53, 2, t);
    REQUIRE_FALSE(h.reassembler.AwaitingKeyframe());
    REQUIRE(h.frames.size() == 2);
    REQUIRE(h.frames[0].data == Harness::Expected(52, 2));
    REQUIRE((h.frames[0].flags & protocol::VIDEO_FLAG_KEYFRAME) != 0);
    REQUIRE(h.frames[1].data == Harness::Expected(53, 2));
}

TEST_CASE("Quest reassembler bounds the frames in flight", "[quest][reassembly]")
{
    Harness h;
    const uint8_t keyframe = protocol::VIDEO_FLAG_STEREO | protocol::VIDEO_FLAG_KEYFRAME;
    for (uint32_t f = 0; f < QuestFrameReassembler::MaxSlots + 1; f++)
    {
        h.Send(f, 0, 2, f * Ms, keyframe);
    }

    REQUIRE(h.reassembler.FramesDropped() == 1);
    // Frame 0 was evicted; frame 1 can still complete and is delivered first.
    h.Send(1, 1, 2, 10 * Ms, keyframe);
    REQUIRE(h.frames.size() == 1);
    REQUIRE(h.frames[0].data == Harness::Expected(1, 2));
}

TEST_CASE("Quest reassembler handles frame index wraparound", "[quest][reassembly]")
{
    Harness h;
    h.SendFrame(0xFFFFFFFFu, 2, 0);
    h.Send(0, 0, 2, 1 * Ms);
    h.Send(0xFFFFFFFFu, 1, 2, 2 * Ms);  // late duplicate across the wrap
    h.Send(0, 1, 2, 3 * Ms);

    REQUIRE(h.frames.size() == 2);
    REQUIRE(h.frames[1].data == Harness::Expected(0, 2));
    REQUIRE(h.reassembler.FramesDropped() == 0);
}

TEST_CASE("Quest reassembler follows a restarted stream", "[quest][reassembly]")
{
    Harness h;
    h.SendFrame(5000, 2, 0);
    h.SendFrame(0, 2, 1 * Ms, 1);  // far older index: the server restarted numbering

    h.Send(0, 1, 2, 2 * Ms);
    REQUIRE(h.frames.size() == 2);
    REQUIRE(h.frames[1].data == Harness::Expected(0, 2));
}

TEST_CASE("Quest reassembler ignores a very late resend instead of restarting", "[quest][reassembly]")
{
    Harness h;
    h.SendFrame(5000, 2, 0);
    h.SendFrame(5100, 2, 1 * Ms);
    h.Send(5000, 1, 2, 2 * Ms);  // a resend 100 frames late, not a restarted stream
    h.SendFrame(5101, 2, 3 * Ms);

    REQUIRE(h.frames.size() == 3);
    REQUIRE(h.frames[2].data == Harness::Expected(5101, 2));
}

TEST_CASE("Quest reassembler recovers one lost packet per group with FEC", "[quest][reassembly]")
{
    Harness h;
    const uint32_t total = protocol::FEC_GROUP_SIZE + 2;
    const uint32_t lastInFirstGroup = protocol::FEC_GROUP_SIZE - 1;
    h.SendFrame(9, total, 0, lastInFirstGroup);
    REQUIRE(h.frames.empty());

    h.SendFec(9, 0, total, 1 * Ms);
    REQUIRE(h.frames.size() == 1);
    REQUIRE(h.frames[0].data == Harness::Expected(9, total));
    REQUIRE(h.reassembler.FecRecoveries() == 1);
}

TEST_CASE("Quest reassembler delivers every NAL unit of a keyframe", "[quest][reassembly]")
{
    Harness h;
    const uint8_t keyframe = protocol::VIDEO_FLAG_STEREO | protocol::VIDEO_FLAG_KEYFRAME;
    // The server sends VPS, SPS, and PPS as one-packet groups, each followed by its parity,
    // then the slice, all under one frame index.
    const std::vector<std::vector<uint8_t>> nals = {
        std::vector<uint8_t>(24, 0x40),
        std::vector<uint8_t>(60, 0x42),
        std::vector<uint8_t>(8, 0x44),
        Harness::Payload(7, 0, 13 * protocol::MAX_PACKET_PAYLOAD + 500),
    };
    auto sendPacket = [&h](const uint8_t* data, size_t size, uint32_t index, uint32_t total,
                           uint8_t flags, uint16_t lastSize)
    {
        protocol::VideoPacketHeader header = {};
        header.frameIndex = 7;
        header.packetIndex = static_cast<uint16_t>(index);
        header.totalPackets = static_cast<uint16_t>(total);
        header.flags = flags;
        header.payloadSize = static_cast<uint16_t>(size);
        header.fecGroupLastPacketPayloadSize = lastSize;
        h.reassembler.OnPacket(header, data, size, 0);
    };
    for (const std::vector<uint8_t>& nal : nals)
    {
        const uint32_t total = static_cast<uint32_t>(
            (nal.size() + protocol::MAX_PACKET_PAYLOAD - 1) / protocol::MAX_PACKET_PAYLOAD);
        for (uint32_t p = 0; p < total; p++)
        {
            const size_t offset = p * protocol::MAX_PACKET_PAYLOAD;
            const size_t size = std::min(nal.size() - offset, protocol::MAX_PACKET_PAYLOAD);
            sendPacket(nal.data() + offset, size, p, total, keyframe, 0);
            if ((p + 1) % protocol::FEC_GROUP_SIZE == 0 || p + 1 == total)
            {
                const uint32_t group = p / protocol::FEC_GROUP_SIZE;
                uint32_t start = 0;
                uint32_t end = 0;
                fec::GroupRange(group, total, start, end);
                std::vector<const uint8_t*> pointers;
                std::vector<uint16_t> sizes;
                for (uint32_t q = start; q < end; q++)
                {
                    const size_t qOffset = q * protocol::MAX_PACKET_PAYLOAD;
                    pointers.push_back(nal.data() + qOffset);
                    sizes.push_back(static_cast<uint16_t>(
                        std::min(nal.size() - qOffset, protocol::MAX_PACKET_PAYLOAD)));
                }
                uint8_t parity[protocol::MAX_PACKET_PAYLOAD];
                fec::Encode(pointers.data(), sizes.data(), end - start, parity);
                sendPacket(parity, sizeof(parity), group, total,
                           keyframe | protocol::VIDEO_FLAG_FEC, sizes.back());
            }
        }
    }
    h.SendFrame(8, 2, 1 * Ms);

    REQUIRE(h.frames.size() == 5);
    for (size_t i = 0; i < nals.size(); i++)
    {
        REQUIRE(h.frames[i].data == nals[i]);
    }
    REQUIRE(h.frames[4].data == Harness::Expected(8, 2));
    REQUIRE(h.nacks.empty());
    REQUIRE(h.reassembler.FramesDropped() == 0);
}

TEST_CASE("Quest reassembler delivers keyframe parameter sets queued behind an incomplete frame",
          "[quest][reassembly]")
{
    Harness h;
    const uint8_t keyframe = protocol::VIDEO_FLAG_STEREO | protocol::VIDEO_FLAG_KEYFRAME;
    h.SendFrame(6, 3, 0, 1); // frame 6 stays incomplete in slot 0

    const std::vector<std::vector<uint8_t>> nals = {
        std::vector<uint8_t>(24, 0x40),
        std::vector<uint8_t>(60, 0x42),
        std::vector<uint8_t>(8, 0x44),
        Harness::Payload(7, 0, 13 * protocol::MAX_PACKET_PAYLOAD + 500),
    };
    auto sendPacket = [&h](const uint8_t* data, size_t size, uint32_t index, uint32_t total,
                           uint8_t flags, uint16_t lastSize)
    {
        protocol::VideoPacketHeader header = {};
        header.frameIndex = 7;
        header.packetIndex = static_cast<uint16_t>(index);
        header.totalPackets = static_cast<uint16_t>(total);
        header.flags = flags;
        header.payloadSize = static_cast<uint16_t>(size);
        header.fecGroupLastPacketPayloadSize = lastSize;
        h.reassembler.OnPacket(header, data, size, 1 * Ms);
    };
    for (const std::vector<uint8_t>& nal : nals)
    {
        const uint32_t total = static_cast<uint32_t>(
            (nal.size() + protocol::MAX_PACKET_PAYLOAD - 1) / protocol::MAX_PACKET_PAYLOAD);
        for (uint32_t p = 0; p < total; p++)
        {
            const size_t offset = p * protocol::MAX_PACKET_PAYLOAD;
            const size_t size = std::min(nal.size() - offset, protocol::MAX_PACKET_PAYLOAD);
            sendPacket(nal.data() + offset, size, p, total, keyframe, 0);
            if ((p + 1) % protocol::FEC_GROUP_SIZE == 0 || p + 1 == total)
            {
                const uint32_t group = p / protocol::FEC_GROUP_SIZE;
                uint32_t start = 0;
                uint32_t end = 0;
                fec::GroupRange(group, total, start, end);
                std::vector<const uint8_t*> pointers;
                std::vector<uint16_t> sizes;
                for (uint32_t q = start; q < end; q++)
                {
                    const size_t qOffset = q * protocol::MAX_PACKET_PAYLOAD;
                    pointers.push_back(nal.data() + qOffset);
                    sizes.push_back(static_cast<uint16_t>(
                        std::min(nal.size() - qOffset, protocol::MAX_PACKET_PAYLOAD)));
                }
                uint8_t parity[protocol::MAX_PACKET_PAYLOAD];
                fec::Encode(pointers.data(), sizes.data(), end - start, parity);
                sendPacket(parity, sizeof(parity), group, total,
                           keyframe | protocol::VIDEO_FLAG_FEC, sizes.back());
            }
        }
    }

    REQUIRE(h.frames.size() == nals.size());
    for (size_t i = 0; i < nals.size(); i++)
    {
        REQUIRE(h.frames[i].data == nals[i]);
    }
    REQUIRE(h.reassembler.FramesDropped() == 1);
}

TEST_CASE("Quest reassembler recovers a one-packet group when FEC arrives before data",
          "[quest][reassembly]")
{
    Harness h;
    const std::vector<uint8_t> vps = {
        0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0x0c, 0x01, 0xff, 0xff, 0x01, 0x60,
    };
    const uint8_t* ptr = vps.data();
    const uint16_t sz = static_cast<uint16_t>(vps.size());
    uint8_t parity[protocol::MAX_PACKET_PAYLOAD];
    fec::Encode(&ptr, &sz, 1, parity);

    protocol::VideoPacketHeader header = {};
    header.frameIndex = 12;
    header.packetIndex = 0;
    header.totalPackets = 1;
    header.flags = protocol::VIDEO_FLAG_STEREO | protocol::VIDEO_FLAG_KEYFRAME |
                   protocol::VIDEO_FLAG_FEC;
    header.payloadSize = sizeof(parity);
    header.fecGroupLastPacketPayloadSize = sz;
    h.reassembler.OnPacket(header, parity, sizeof(parity), 1 * Ms);

    REQUIRE(h.frames.size() == 1);
    REQUIRE(h.frames[0].data == vps);
    REQUIRE((h.frames[0].flags & protocol::VIDEO_FLAG_KEYFRAME) != 0);
    REQUIRE((h.frames[0].flags & protocol::VIDEO_FLAG_FEC) == 0);
    REQUIRE(h.reassembler.FecRecoveries() == 1);
}
