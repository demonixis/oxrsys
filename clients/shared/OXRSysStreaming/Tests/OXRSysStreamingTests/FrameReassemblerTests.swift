// SPDX-License-Identifier: MPL-2.0

import XCTest
@testable import OXRSysStreaming

final class FrameReassemblerTests: XCTestCase {
    private final class Harness {
        var frames: [FrameReassembler.Frame] = []
        var nacks: [NackRequest] = []
        var losses = 0
        lazy var reassembler = FrameReassembler(
            onFrame: { [unowned self] in self.frames.append($0) },
            onNack: { [unowned self] in self.nacks.append($0) },
            onLoss: { [unowned self] in self.losses += 1 }
        )
    }

    /// One NAL unit split the way the server splits it: full 1400-byte packets, a short last
    /// packet, and one XOR parity packet per group of 10.
    private struct Group {
        let frameIndex: UInt32
        let payload: [UInt8]
        let keyframe: Bool
        let presentationTimeNs: Int64

        init(frameIndex: UInt32, packets: Int, lastPacketSize: Int = 700, keyframe: Bool = false, seed: Int = 0) {
            self.frameIndex = frameIndex
            self.keyframe = keyframe
            presentationTimeNs = Int64(frameIndex) * 11_000_000 + 1
            let size = (packets - 1) * OXRProtocol.maxPacketPayload + lastPacketSize
            payload = (0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(frameIndex) &* 7 &+ seed) }
        }

        var totalPackets: Int { (payload.count + OXRProtocol.maxPacketPayload - 1) / OXRProtocol.maxPacketPayload }

        func packetPayload(_ index: Int) -> [UInt8] {
            let start = index * OXRProtocol.maxPacketPayload
            return Array(payload[start..<min(start + OXRProtocol.maxPacketPayload, payload.count)])
        }

        func header(packet index: Int, fec: Bool = false) -> VideoPacketHeader {
            var header = VideoPacketHeader()
            header.frameIndex = frameIndex
            header.packetIndex = UInt16(index)
            header.totalPackets = UInt16(totalPackets)
            header.flags = VideoFlags.stereo | (keyframe ? VideoFlags.keyframe : 0) | (fec ? VideoFlags.fec : 0)
            header.codec = UInt8(VideoCodec.h265.rawValue)
            header.presentationTimeNs = presentationTimeNs
            return header
        }

        func send(packet index: Int, to reassembler: FrameReassembler, at nowNs: Int64) {
            var header = header(packet: index)
            let bytes = packetPayload(index)
            header.payloadSize = UInt16(bytes.count)
            bytes.withUnsafeBytes { reassembler.ingest(header: header, payload: $0, nowNs: nowNs) }
        }

        func sendParity(group: Int, to reassembler: FrameReassembler, at nowNs: Int64) {
            let start = group * FEC.groupSize
            let end = min(start + FEC.groupSize, totalPackets)
            var parity = [UInt8](repeating: 0, count: OXRProtocol.maxPacketPayload)
            for index in start..<end {
                for (offset, byte) in packetPayload(index).enumerated() {
                    parity[offset] ^= byte
                }
            }
            var header = header(packet: group, fec: true)
            header.payloadSize = UInt16(OXRProtocol.maxPacketPayload)
            header.fecGroupLastPacketPayloadSize = UInt16(packetPayload(end - 1).count)
            parity.withUnsafeBytes { reassembler.ingest(header: header, payload: $0, nowNs: nowNs) }
        }

        func sendAll(to reassembler: FrameReassembler, at nowNs: Int64, skipping: Set<Int> = []) {
            for index in 0..<totalPackets where !skipping.contains(index) {
                send(packet: index, to: reassembler, at: nowNs)
            }
        }
    }

    func testCompleteGroupIsDeliveredIntact() {
        let harness = Harness()
        let group = Group(frameIndex: 1, packets: 12, keyframe: true)
        group.sendAll(to: harness.reassembler, at: 1_000_000)

        XCTAssertEqual(harness.frames.count, 1)
        XCTAssertEqual(Array(harness.frames[0].data), group.payload)
        XCTAssertEqual(harness.frames[0].presentationTimeNs, group.presentationTimeNs)
        XCTAssertTrue(harness.frames[0].isKeyframe)
        XCTAssertTrue(harness.nacks.isEmpty)
        XCTAssertEqual(harness.losses, 0)
    }

    func testKeyframeParameterSetsSharingOneFrameIndexAreAllDelivered() {
        let harness = Harness()
        // The server sends VPS, SPS, and PPS as one-packet groups, each followed by its parity,
        // then the slice, all under one frame index.
        let nals = [
            Group(frameIndex: 7, packets: 1, lastPacketSize: 24, keyframe: true, seed: 1),
            Group(frameIndex: 7, packets: 1, lastPacketSize: 60, keyframe: true, seed: 2),
            Group(frameIndex: 7, packets: 1, lastPacketSize: 8, keyframe: true, seed: 3),
            Group(frameIndex: 7, packets: 14, keyframe: true, seed: 4),
        ]
        let now: Int64 = 1_000_000
        for nal in nals {
            for index in 0..<nal.totalPackets {
                nal.send(packet: index, to: harness.reassembler, at: now)
                if (index + 1) % FEC.groupSize == 0 || index + 1 == nal.totalPackets {
                    nal.sendParity(group: index / FEC.groupSize, to: harness.reassembler, at: now)
                }
            }
        }
        Group(frameIndex: 8, packets: 2, seed: 5).sendAll(to: harness.reassembler, at: now)

        XCTAssertEqual(harness.frames.map { Array($0.data) }, nals.map(\.payload) + [Group(frameIndex: 8, packets: 2, seed: 5).payload])
        XCTAssertTrue(harness.nacks.isEmpty)
        XCTAssertEqual(harness.losses, 0)
    }

    func testKeyframeParameterSetsBehindIncompleteEarlierFrameAreAllDelivered() {
        let harness = Harness()
        let incomplete = Group(frameIndex: 6, packets: 3, seed: 9)
        let nals = [
            Group(frameIndex: 7, packets: 1, lastPacketSize: 24, keyframe: true, seed: 1),
            Group(frameIndex: 7, packets: 1, lastPacketSize: 60, keyframe: true, seed: 2),
            Group(frameIndex: 7, packets: 1, lastPacketSize: 8, keyframe: true, seed: 3),
            Group(frameIndex: 7, packets: 14, keyframe: true, seed: 4),
        ]
        let now: Int64 = 1_000_000
        incomplete.sendAll(to: harness.reassembler, at: now, skipping: [1])

        for nal in nals {
            for index in 0..<nal.totalPackets {
                nal.send(packet: index, to: harness.reassembler, at: now)
                if (index + 1) % FEC.groupSize == 0 || index + 1 == nal.totalPackets {
                    nal.sendParity(group: index / FEC.groupSize, to: harness.reassembler, at: now)
                }
            }
        }

        XCTAssertEqual(harness.frames.map { Array($0.data) }, nals.map(\.payload))
        XCTAssertEqual(harness.reassembler.framesDropped, 1)
    }

    func testKeyframeParameterSetsBehindCompletingEarlierFrameStayInOrder() {
        let harness = Harness()
        let earlier = Group(frameIndex: 6, packets: 3, seed: 9)
        let vps = Group(frameIndex: 7, packets: 1, lastPacketSize: 24, keyframe: true, seed: 1)
        let sps = Group(frameIndex: 7, packets: 1, lastPacketSize: 60, keyframe: true, seed: 2)
        let pps = Group(frameIndex: 7, packets: 1, lastPacketSize: 8, keyframe: true, seed: 3)
        let idr = Group(frameIndex: 7, packets: 4, keyframe: true, seed: 4)
        let now: Int64 = 1_000_000

        earlier.sendAll(to: harness.reassembler, at: now, skipping: [1])
        for paramSet in [vps, sps, pps] {
            paramSet.send(packet: 0, to: harness.reassembler, at: now)
            paramSet.sendParity(group: 0, to: harness.reassembler, at: now)
        }
        XCTAssertTrue(harness.frames.isEmpty, "queued parameter sets must wait for frame 6")

        earlier.send(packet: 1, to: harness.reassembler, at: now + 1_000_000)
        idr.sendAll(to: harness.reassembler, at: now + 2_000_000)

        XCTAssertEqual(harness.frames.map { Array($0.data) },
                       [earlier.payload, vps.payload, sps.payload, pps.payload, idr.payload])
        XCTAssertEqual(harness.losses, 0)
    }

    func testReorderedPacketsAndFramesAreDeliveredInOrder() {
        let harness = Harness()
        let first = Group(frameIndex: 10, packets: 5, keyframe: true)
        let second = Group(frameIndex: 11, packets: 3)
        let now: Int64 = 1_000_000

        // Packets of both frames interleave and arrive out of order; frame 11 completes first.
        first.send(packet: 3, to: harness.reassembler, at: now)
        first.send(packet: 0, to: harness.reassembler, at: now)
        second.sendAll(to: harness.reassembler, at: now)
        XCTAssertTrue(harness.frames.isEmpty, "frame 11 must wait for the older frame 10")

        first.send(packet: 4, to: harness.reassembler, at: now)
        first.send(packet: 2, to: harness.reassembler, at: now)
        first.send(packet: 1, to: harness.reassembler, at: now)

        XCTAssertEqual(harness.frames.map(\.frameIndex), [10, 11])
        XCTAssertEqual(Array(harness.frames[0].data), first.payload)
        XCTAssertEqual(Array(harness.frames[1].data), second.payload)
        XCTAssertEqual(harness.losses, 0)
    }

    func testSkippedServerFrameIndicesAreNotLoss() {
        let harness = Harness()
        Group(frameIndex: 1, packets: 2, keyframe: true).sendAll(to: harness.reassembler, at: 1_000_000)
        Group(frameIndex: 4, packets: 2).sendAll(to: harness.reassembler, at: 2_000_000)
        XCTAssertEqual(harness.frames.map(\.frameIndex), [1, 4])
        XCTAssertEqual(harness.losses, 0)
    }

    func testGroupsOfOneFrameKeepTheirOrder() {
        let harness = Harness()
        let parameterSet = Group(frameIndex: 7, packets: 1, lastPacketSize: 30, keyframe: true)
        let slice = Group(frameIndex: 7, packets: 4, keyframe: true)
        parameterSet.sendAll(to: harness.reassembler, at: 1_000_000)
        slice.sendAll(to: harness.reassembler, at: 1_000_000)

        XCTAssertEqual(harness.frames.map(\.data.count), [30, slice.payload.count])
        XCTAssertEqual(Array(harness.frames[1].data), slice.payload)
    }

    func testHoleRevealedByLaterPacketIsNackedAndRetransmitFillsIt() {
        let harness = Harness()
        let group = Group(frameIndex: 3, packets: 25, keyframe: true)
        let now: Int64 = 1_000_000

        // Packet 4 is lost; packet 12 (in the next FEC group) proves the loss.
        group.sendAll(to: harness.reassembler, at: now, skipping: [4])
        XCTAssertEqual(harness.nacks.count, 1)
        XCTAssertEqual(harness.nacks[0].frameIndex, 3)
        XCTAssertEqual(harness.nacks[0].packetIndexStart, 0)
        XCTAssertEqual(harness.nacks[0].totalPackets, 25)
        XCTAssertEqual(harness.nacks[0].missingBitmask, 1 << 4)
        XCTAssertEqual(harness.nacks[0].type, ControlType.nackRequest.rawValue)
        XCTAssertTrue(harness.frames.isEmpty)

        group.send(packet: 4, to: harness.reassembler, at: now + 8_000_000)
        XCTAssertEqual(harness.frames.count, 1)
        XCTAssertEqual(Array(harness.frames[0].data), group.payload)
        XCTAssertEqual(harness.losses, 0)
    }

    func testNacksAreRateLimitedAndBounded() {
        let harness = Harness()
        let group = Group(frameIndex: 3, packets: 25)
        var now: Int64 = 1_000_000
        group.sendAll(to: harness.reassembler, at: now, skipping: [4])
        XCTAssertEqual(harness.nacks.count, 1)

        // Within the retry interval nothing more is sent, even as packets keep arriving.
        harness.reassembler.tick(nowNs: now + FrameReassembler.nackRetryNs - 1)
        XCTAssertEqual(harness.nacks.count, 1)

        for _ in 0..<10 {
            now += FrameReassembler.nackRetryNs
            harness.reassembler.tick(nowNs: now)
        }
        XCTAssertEqual(harness.nacks.count, FrameReassembler.maxNacksPerGroup)
    }

    func testMissingTailIsNackedOnlyAfterTheGroupGoesQuiet() {
        let harness = Harness()
        let group = Group(frameIndex: 3, packets: 8)
        let now: Int64 = 1_000_000
        group.sendAll(to: harness.reassembler, at: now, skipping: [6, 7])

        harness.reassembler.tick(nowNs: now + FrameReassembler.nackIdleNs - 1)
        XCTAssertTrue(harness.nacks.isEmpty, "the tail may still be in flight")

        harness.reassembler.tick(nowNs: now + FrameReassembler.nackIdleNs)
        XCTAssertEqual(harness.nacks.count, 1)
        XCTAssertEqual(harness.nacks[0].missingBitmask, (1 << 6) | (1 << 7))
    }

    func testLargeGroupNacksUseSixtyFourPacketChunks() {
        let harness = Harness()
        let group = Group(frameIndex: 3, packets: 150)
        let now: Int64 = 1_000_000
        group.sendAll(to: harness.reassembler, at: now, skipping: [5, 6, 70, 130])

        // The first hole triggers a NACK at once; later holes wait for the retry interval.
        XCTAssertEqual(harness.nacks.count, 1)
        XCTAssertEqual(harness.nacks[0].packetIndexStart, 0)
        XCTAssertEqual(harness.nacks[0].missingBitmask, (1 << 5) | (1 << 6))

        harness.reassembler.tick(nowNs: now + FrameReassembler.nackRetryNs)
        let retry = Array(harness.nacks.dropFirst())
        XCTAssertEqual(retry.map(\.packetIndexStart), [0, 64, 128])
        XCTAssertEqual(retry.map(\.missingBitmask), [(1 << 5) | (1 << 6), 1 << (70 - 64), 1 << (130 - 128)])
        XCTAssertTrue(retry.allSatisfy { $0.totalPackets == 150 && $0.frameIndex == 3 })
    }

    func testFecRecoversOneLostPacketPerGroupIncludingTheShortLastPacket() {
        let harness = Harness()
        let group = Group(frameIndex: 5, packets: 13, lastPacketSize: 321, keyframe: true)
        let now: Int64 = 1_000_000

        for index in 0..<10 where index != 2 {
            group.send(packet: index, to: harness.reassembler, at: now)
        }
        group.sendParity(group: 0, to: harness.reassembler, at: now)
        group.send(packet: 10, to: harness.reassembler, at: now)
        group.send(packet: 11, to: harness.reassembler, at: now)
        group.sendParity(group: 1, to: harness.reassembler, at: now)

        XCTAssertEqual(harness.frames.count, 1)
        XCTAssertEqual(Array(harness.frames[0].data), group.payload)
        XCTAssertEqual(harness.reassembler.fecRecoveries, 2)
        XCTAssertTrue(harness.nacks.isEmpty)
    }

    func testFecParityArrivingBeforeDataStillRecovers() {
        let harness = Harness()
        let group = Group(frameIndex: 5, packets: 4, keyframe: true)
        group.sendParity(group: 0, to: harness.reassembler, at: 1_000_000)
        group.sendAll(to: harness.reassembler, at: 1_000_000, skipping: [1])

        XCTAssertEqual(harness.frames.count, 1)
        XCTAssertEqual(Array(harness.frames[0].data), group.payload)
    }

    func testIncompleteGroupIsAbandonedNeverDeliveredWithHoles() {
        let harness = Harness()
        let keyframe = Group(frameIndex: 1, packets: 3, keyframe: true)
        let lossy = Group(frameIndex: 2, packets: 40)
        let now: Int64 = 1_000_000
        keyframe.sendAll(to: harness.reassembler, at: now)
        lossy.sendAll(to: harness.reassembler, at: now, skipping: [17])

        harness.reassembler.tick(nowNs: now + FrameReassembler.abandonAfterNs)
        XCTAssertEqual(harness.frames.count, 1)
        harness.reassembler.tick(nowNs: now + FrameReassembler.abandonAfterNs + 1)

        XCTAssertEqual(harness.frames.map(\.frameIndex), [1], "a partial frame must never be delivered")
        XCTAssertEqual(harness.losses, 1)
        XCTAssertEqual(harness.reassembler.framesDropped, 1)
        XCTAssertTrue(harness.reassembler.isAwaitingKeyframe)

        // A retransmit arriving after the abandon cannot reopen the group.
        lossy.send(packet: 17, to: harness.reassembler, at: now + 90_000_000)
        XCTAssertEqual(harness.frames.count, 1)
    }

    func testAfterLossInterFramesAreDroppedUntilKeyframe() {
        let harness = Harness()
        var now: Int64 = 1_000_000
        Group(frameIndex: 1, packets: 2, keyframe: true).sendAll(to: harness.reassembler, at: now)
        Group(frameIndex: 2, packets: 6).sendAll(to: harness.reassembler, at: now, skipping: [5])
        now += FrameReassembler.abandonAfterNs + 1
        harness.reassembler.tick(nowNs: now)
        XCTAssertEqual(harness.losses, 1)

        Group(frameIndex: 3, packets: 2).sendAll(to: harness.reassembler, at: now)
        Group(frameIndex: 4, packets: 2).sendAll(to: harness.reassembler, at: now)
        XCTAssertEqual(harness.frames.map(\.frameIndex), [1])
        XCTAssertEqual(harness.losses, 3, "every dropped inter frame re-signals the loss")

        Group(frameIndex: 5, packets: 2, keyframe: true).sendAll(to: harness.reassembler, at: now)
        Group(frameIndex: 6, packets: 2).sendAll(to: harness.reassembler, at: now)
        XCTAssertEqual(harness.frames.map(\.frameIndex), [1, 5, 6])
        XCTAssertFalse(harness.reassembler.isAwaitingKeyframe)
    }

    func testGroupFarBehindTheStreamIsAbandoned() {
        let harness = Harness()
        let now: Int64 = 1_000_000
        Group(frameIndex: 1, packets: 2, keyframe: true).sendAll(to: harness.reassembler, at: now)
        Group(frameIndex: 2, packets: 4).sendAll(to: harness.reassembler, at: now, skipping: [3])

        let next = 2 + UInt32(FrameReassembler.maxFrameLag) + 1
        Group(frameIndex: next, packets: 1, keyframe: true).sendAll(to: harness.reassembler, at: now)

        XCTAssertEqual(harness.frames.map(\.frameIndex), [1, next])
        XCTAssertEqual(harness.losses, 1)
    }

    func testSlotPressureAbandonsTheOldestIncompleteGroup() {
        let harness = Harness()
        let now: Int64 = 1_000_000
        // Each frame is missing its last packet, so every slot stays occupied.
        for frame in 1...UInt32(FrameReassembler.maxSlots) {
            Group(frameIndex: frame, packets: 3, keyframe: true)
                .sendAll(to: harness.reassembler, at: now, skipping: [2])
        }
        XCTAssertEqual(harness.losses, 0)

        Group(frameIndex: 5, packets: 3, keyframe: true).sendAll(to: harness.reassembler, at: now, skipping: [2])
        XCTAssertEqual(harness.losses, 1)
        XCTAssertEqual(harness.reassembler.framesDropped, 1)
    }

    func testFrameIndexWraparound() {
        let harness = Harness()
        let now: Int64 = 1_000_000
        let last = Group(frameIndex: UInt32.max, packets: 3, keyframe: true)
        let wrapped = Group(frameIndex: 0, packets: 2)

        last.send(packet: 0, to: harness.reassembler, at: now)
        wrapped.sendAll(to: harness.reassembler, at: now)
        XCTAssertTrue(harness.frames.isEmpty, "frame 0 follows UInt32.max")
        last.send(packet: 1, to: harness.reassembler, at: now)
        last.send(packet: 2, to: harness.reassembler, at: now)

        XCTAssertEqual(harness.frames.map(\.frameIndex), [UInt32.max, 0])
        XCTAssertEqual(harness.losses, 0)
    }

    func testLatePacketsForDeliveredFramesAreIgnored() {
        let harness = Harness()
        let group = Group(frameIndex: 9, packets: 2, keyframe: true)
        group.sendAll(to: harness.reassembler, at: 1_000_000)
        group.send(packet: 1, to: harness.reassembler, at: 2_000_000)
        Group(frameIndex: 10, packets: 1).sendAll(to: harness.reassembler, at: 2_000_000)
        Group(frameIndex: 8, packets: 1).sendAll(to: harness.reassembler, at: 2_000_000)

        XCTAssertEqual(harness.frames.map(\.frameIndex), [9, 10])
    }

    func testServerRestartingFrameNumbersIsANewStream() {
        let harness = Harness()
        let now: Int64 = 1_000_000
        Group(frameIndex: 500, packets: 1, keyframe: true).sendAll(to: harness.reassembler, at: now)
        Group(frameIndex: 501, packets: 1).sendAll(to: harness.reassembler, at: now)
        // An old stray inter packet is ignored, but a restarted stream begins with keyframes.
        Group(frameIndex: 2, packets: 1).sendAll(to: harness.reassembler, at: now)
        Group(frameIndex: 0, packets: 1, keyframe: true).sendAll(to: harness.reassembler, at: now)
        Group(frameIndex: 1, packets: 1).sendAll(to: harness.reassembler, at: now)

        XCTAssertEqual(harness.frames.map(\.frameIndex), [500, 501, 0, 1])
    }

    func testLateResendOfAnOldKeyframeIsNotANewStream() {
        let harness = Harness()
        let now: Int64 = 1_000_000
        Group(frameIndex: 7244, packets: 1, keyframe: true).sendAll(to: harness.reassembler, at: now)
        for frameIndex in UInt32(7245)...7277 {
            Group(frameIndex: frameIndex, packets: 1).sendAll(to: harness.reassembler, at: now)
        }
        // A resent keyframe packet arriving 33 frames late must not reset the stream.
        Group(frameIndex: 7244, packets: 2, keyframe: true).send(packet: 1, to: harness.reassembler, at: now)
        Group(frameIndex: 7278, packets: 1).sendAll(to: harness.reassembler, at: now)

        XCTAssertEqual(harness.frames.count, 35)
        XCTAssertEqual(harness.frames.last?.frameIndex, 7278)
        XCTAssertEqual(harness.losses, 0)
    }

    func testOversizedGroupIsDroppedOnce() {
        let harness = Harness()
        var header = VideoPacketHeader()
        header.frameIndex = 4
        header.totalPackets = UInt16(FrameReassembler.maxPacketsPerFrame + 1)
        header.payloadSize = 10
        let bytes = [UInt8](repeating: 1, count: 10)
        for index in 0..<3 {
            header.packetIndex = UInt16(index)
            bytes.withUnsafeBytes { harness.reassembler.ingest(header: header, payload: $0, nowNs: 1_000_000) }
        }
        XCTAssertEqual(harness.reassembler.framesDropped, 1)
        XCTAssertTrue(harness.frames.isEmpty)
    }

    func testLargeKeyframeIsNotTruncated() {
        let harness = Harness()
        // ~2 MB keyframe: well above the old single-slot assumptions, below the 16 MB cap.
        let group = Group(frameIndex: 1, packets: 1500, lastPacketSize: 99, keyframe: true)
        group.sendAll(to: harness.reassembler, at: 1_000_000)
        XCTAssertEqual(harness.frames.count, 1)
        XCTAssertEqual(harness.frames[0].data.count, group.payload.count)
        XCTAssertEqual(Array(harness.frames[0].data), group.payload)
    }
}
