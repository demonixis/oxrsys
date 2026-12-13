// SPDX-License-Identifier: MPL-2.0

// FrameReassembler.swift — Turns UDP video packets back into NAL units.
//
// The server sends each NAL unit of an encoded frame as its own packet group: every group shares
// the frame index, carries its own packet count, and is followed by one XOR parity packet per
// FEC group. A keyframe's parameter sets are one-packet groups under the same frame index, so a
// finished group's key may legitimately reappear for the next NAL unit of that frame. Server frame indices may skip (frames dropped before sending), so a gap in indices
// is not a loss. Several groups are reassembled at once in a small, bounded set of slots and are
// delivered strictly in order. Missing packets are requested with the existing NackRequest
// message; a group that still cannot complete is abandoned, never delivered with holes, and every
// later inter frame is dropped until the next keyframe so a corrupt reference is never decoded.
//
// Not thread-safe: one receive thread owns an instance.

import Foundation

public final class FrameReassembler {
    public struct Frame {
        public let data: Data
        public let codec: VideoCodec
        public let presentationTimeNs: Int64
        public let frameIndex: UInt32
        public let isKeyframe: Bool
    }

    /// Hard cap on a single NAL unit. Large enough for high-bitrate keyframes, so they are never
    /// truncated, while keeping receiver memory bounded.
    public static let maxFrameBytes = 16 * 1024 * 1024
    public static let maxPacketsPerFrame = maxFrameBytes / OXRProtocol.maxPacketPayload
    /// Concurrent groups under reassembly. Memory is bounded by this many frame buffers.
    static let maxSlots = 4
    /// A group with a missing tail packet is NACKed once no packet has arrived for this long.
    static let nackIdleNs: Int64 = 5_000_000
    /// Minimum spacing between NACKs for the same group, and the number of NACK rounds per group.
    static let nackRetryNs: Int64 = 25_000_000
    static let maxNacksPerGroup = 3
    /// An incomplete group is abandoned this long after its first packet arrived.
    static let abandonAfterNs: Int64 = 80_000_000
    /// ...or when the stream has moved this many frames past it.
    static let maxFrameLag: Int32 = 6
    /// A keyframe packet this many frames behind the newest one means the server restarted its
    /// numbering (it resets to 0, with forced keyframes, whenever it rebuilds the encoder).
    static let streamRestartDistance: Int32 = 32
    /// Retired buffers above this size are released instead of being kept for reuse.
    static let retainedBufferBytes = 4 * 1024 * 1024
    static let retiredKeyCapacity = 16

    private struct GroupKey: Equatable {
        let frameIndex: UInt32
        let totalPackets: UInt16
    }

    private struct RetiredGroup {
        let key: GroupKey
        /// Retransmits may still arrive for a group that sent NACKs.
        let mayReceiveRetransmits: Bool
    }

    private final class Slot {
        var key = GroupKey(frameIndex: 0, totalPackets: 0)
        var sequence: UInt64 = 0
        var codec: VideoCodec = .h265
        var presentationTimeNs: Int64 = 0
        var isKeyframe = false
        var firstSeenNs: Int64 = 0
        var lastProgressNs: Int64 = 0
        var lastNackNs: Int64 = 0
        var nacksSent = 0
        var receivedCount = 0
        var highestIndex = -1
        var data: [UInt8] = []
        var received: [Bool] = []
        var sizes: [UInt16] = []
        var fecData: [UInt8] = []
        var fecReceived: [Bool] = []
        var fecLastSizes: [UInt16] = []

        var total: Int { Int(key.totalPackets) }
        var isComplete: Bool { receivedCount == total }
        var fecGroupCount: Int { (total + FEC.groupSize - 1) / FEC.groupSize }

        func reset(key: GroupKey, header: VideoPacketHeader, codec: VideoCodec,
                   sequence: UInt64, nowNs: Int64) {
            self.key = key
            self.sequence = sequence
            self.codec = codec
            presentationTimeNs = header.presentationTimeNs
            isKeyframe = header.flags & VideoFlags.keyframe != 0
            firstSeenNs = nowNs
            lastProgressNs = nowNs
            lastNackNs = 0
            nacksSent = 0
            receivedCount = 0
            highestIndex = -1

            let bytes = total * OXRProtocol.maxPacketPayload
            if data.count < bytes {
                data = [UInt8](repeating: 0, count: bytes)
            }
            received = [Bool](repeating: false, count: total)
            sizes = [UInt16](repeating: 0, count: total)
            let fecBytes = fecGroupCount * OXRProtocol.maxPacketPayload
            if fecData.count < fecBytes {
                fecData = [UInt8](repeating: 0, count: fecBytes)
            }
            fecReceived = [Bool](repeating: false, count: fecGroupCount)
            fecLastSizes = [UInt16](repeating: 0, count: fecGroupCount)
        }

        func releaseOversizedBuffers() {
            if data.count > FrameReassembler.retainedBufferBytes {
                data = []
            }
            if fecData.count > FrameReassembler.retainedBufferBytes {
                fecData = []
            }
        }

        func missingBitmasks(tailClosed: Bool) -> [(start: Int, mask: UInt64)] {
            var result: [(start: Int, mask: UInt64)] = []
            var start = 0
            while start < total {
                let end = min(start + 64, total)
                var mask: UInt64 = 0
                for index in start..<end where !received[index] && (tailClosed || isFecGroupClosed(index / FEC.groupSize)) {
                    mask |= 1 << UInt64(index - start)
                }
                if mask != 0 {
                    result.append((start, mask))
                }
                start = end
            }
            return result
        }

        /// The server sends a FEC group's parity right after its last data packet, so once a later
        /// packet (or the parity itself) has arrived, a hole in that group is a real loss.
        private func isFecGroupClosed(_ group: Int) -> Bool {
            fecReceived[group] || highestIndex >= min((group + 1) * FEC.groupSize, total)
        }
    }

    public private(set) var framesDelivered: UInt32 = 0
    public private(set) var framesDropped: UInt32 = 0
    public private(set) var groupsSeen: UInt32 = 0
    public private(set) var nacksSent: UInt32 = 0
    public private(set) var fecRecoveries: UInt32 = 0
    /// True after a loss, until a keyframe group is delivered.
    public private(set) var isAwaitingKeyframe = false

    private let onFrame: (Frame) -> Void
    private let onNack: (NackRequest) -> Void
    private let onLoss: () -> Void

    private var slots: [Slot] = []
    private var spareSlots: [Slot] = []
    private var nextSequence: UInt64 = 0
    private var newestFrameIndex: UInt32?
    /// Newest frame index already delivered or abandoned. Older packets are late and ignored.
    private var retiredFrameIndex: UInt32?
    /// Recently finished groups, so trailing parity or a late retransmit cannot reopen one.
    private var retiredGroups: [RetiredGroup] = []

    /// - Parameters:
    ///   - onFrame: a complete NAL unit, in stream order.
    ///   - onNack: a NackRequest to send to the server.
    ///   - onLoss: a group was lost, or an inter frame was dropped while waiting for a keyframe.
    ///     The caller should request a keyframe, rate-limited.
    public init(onFrame: @escaping (Frame) -> Void,
                onNack: @escaping (NackRequest) -> Void,
                onLoss: @escaping () -> Void) {
        self.onFrame = onFrame
        self.onNack = onNack
        self.onLoss = onLoss
    }

    public func ingest(header: VideoPacketHeader, payload: UnsafeRawBufferPointer, nowNs: Int64) {
        let key = GroupKey(frameIndex: header.frameIndex, totalPackets: header.totalPackets)

        // A restarted stream numbers from 0 again; a late resend of an older keyframe does not.
        if let newest = newestFrameIndex,
           header.flags & VideoFlags.keyframe != 0,
           header.frameIndex < UInt32(Self.streamRestartDistance),
           Self.distance(header.frameIndex, from: newest) < -Self.streamRestartDistance {
            print("[VideoRecv] Frame index jumped back from \(newest) to \(header.frameIndex); treating it as a new stream")
            restart()
        }
        if let retired = retiredFrameIndex, Self.distance(header.frameIndex, from: retired) < 0 {
            return
        }

        let isFec = header.flags & VideoFlags.fec != 0
        let slot: Slot
        if let existing = slots.first(where: { $0.key == key && !$0.isComplete }) {
            slot = existing
        } else {
            // A finished group's parity follows its data, and retransmits follow only its NACKs.
            // The frame's next NAL unit with the same key starts at its first packet (for example
            // VPS, SPS, and PPS queued behind an incomplete earlier frame).
            if let finished = slots.last(where: { $0.key == key && $0.isComplete }),
               isFec || finished.nacksSent > 0 || header.packetIndex != 0 {
                return
            }
            if let retired = retiredGroups.last(where: { $0.key == key }),
               isFec || retired.mayReceiveRetransmits || header.packetIndex != 0 {
                return
            }
            guard let opened = openSlot(key: key, header: header, nowNs: nowNs) else { return }
            slot = opened
        }

        if isFec {
            let group = Int(header.packetIndex)
            guard group < slot.fecGroupCount, !slot.fecReceived[group] else { return }
            let length = min(payload.count, OXRProtocol.maxPacketPayload)
            slot.fecData.withUnsafeMutableBytes { fec in
                let dst = fec.baseAddress!.advanced(by: group * OXRProtocol.maxPacketPayload)
                if length > 0, let src = payload.baseAddress {
                    dst.copyMemory(from: src, byteCount: length)
                }
                if length < OXRProtocol.maxPacketPayload {
                    memset(dst.advanced(by: length), 0, OXRProtocol.maxPacketPayload - length)
                }
            }
            slot.fecLastSizes[group] = header.fecGroupLastPacketPayloadSize
            slot.fecReceived[group] = true
            recoverFecGroup(group, in: slot)
        } else {
            let index = Int(header.packetIndex)
            guard index < slot.total, !slot.received[index] else { return }
            let length = min(payload.count, Int(header.payloadSize), OXRProtocol.maxPacketPayload)
            slot.data.withUnsafeMutableBytes { data in
                data.baseAddress!.advanced(by: index * OXRProtocol.maxPacketPayload)
                    .copyMemory(from: payload.baseAddress!, byteCount: length)
            }
            slot.received[index] = true
            slot.sizes[index] = UInt16(length)
            slot.receivedCount += 1
            slot.highestIndex = max(slot.highestIndex, index)
            slot.lastProgressNs = nowNs
            recoverFecGroup(index / FEC.groupSize, in: slot)
        }

        drain(nowNs: nowNs)
        sendDueNacks(nowNs: nowNs)
    }

    /// Call periodically (every few ms) while packets are not arriving: abandons expired groups
    /// and sends NACKs for a group whose tail went missing.
    public func tick(nowNs: Int64) {
        drain(nowNs: nowNs)
        sendDueNacks(nowNs: nowNs)
    }

    /// Wrap-aware signed distance between two frame indices.
    static func distance(_ index: UInt32, from reference: UInt32) -> Int32 {
        Int32(bitPattern: index &- reference)
    }

    // MARK: - Slots

    private func openSlot(key: GroupKey, header: VideoPacketHeader, nowNs: Int64) -> Slot? {
        groupsSeen &+= 1
        if let newest = newestFrameIndex {
            if Self.distance(header.frameIndex, from: newest) > 0 {
                newestFrameIndex = header.frameIndex
            }
        } else {
            newestFrameIndex = header.frameIndex
        }

        let expected = Int(header.totalPackets)
        guard expected > 0, expected <= Self.maxPacketsPerFrame else {
            noteUnusableGroup(key, reason: "\(expected) packets exceed receiver cap \(Self.maxPacketsPerFrame)")
            return nil
        }
        guard let codec = VideoCodec(rawValue: UInt32(header.codec)) else {
            noteUnusableGroup(key, reason: "unknown codec \(header.codec)")
            return nil
        }

        // Old incomplete groups may now be past their lag limit.
        drain(nowNs: nowNs)
        if slots.count >= Self.maxSlots {
            // All slots hold incomplete groups (complete ones were drained): give up the oldest.
            sortSlots()
            abandon(slots[0], reason: "no free reassembly slot")
            drain(nowNs: nowNs)
        }

        let slot = spareSlots.popLast() ?? Slot()
        slot.reset(key: key, header: header, codec: codec, sequence: nextSequence, nowNs: nowNs)
        nextSequence &+= 1
        slots.append(slot)
        return slot
    }

    /// Groups in stream order: frame index (wrap-aware), then arrival order within one frame,
    /// which matches the server's NAL order (parameter sets before the slice).
    private func sortSlots() {
        guard slots.count > 1, let reference = retiredFrameIndex ?? slots.first?.key.frameIndex else { return }
        slots.sort { lhs, rhs in
            let l = Self.distance(lhs.key.frameIndex, from: reference)
            let r = Self.distance(rhs.key.frameIndex, from: reference)
            return l != r ? l < r : lhs.sequence < rhs.sequence
        }
    }

    /// Delivers complete groups in order. An incomplete group blocks the ones behind it until it
    /// completes or is abandoned, which bounds the added latency to the abandon limits.
    private func drain(nowNs: Int64) {
        sortSlots()
        while let first = slots.first {
            if first.isComplete {
                deliver(first)
                retire(first, mayReceiveRetransmits: first.nacksSent > 0)
                continue
            }
            let lag = newestFrameIndex.map { Self.distance($0, from: first.key.frameIndex) } ?? 0
            if nowNs - first.firstSeenNs > Self.abandonAfterNs {
                abandon(first, reason: "timed out")
            } else if lag > Self.maxFrameLag {
                abandon(first, reason: "stream moved \(lag) frames ahead")
            } else {
                return
            }
        }
    }

    private func deliver(_ slot: Slot) {
        if isAwaitingKeyframe {
            guard slot.isKeyframe else {
                framesDropped &+= 1
                onLoss()
                return
            }
            isAwaitingKeyframe = false
        }

        // Every packet but the group's last carries a full payload, so the slots are contiguous.
        let size = (slot.total - 1) * OXRProtocol.maxPacketPayload + Int(slot.sizes[slot.total - 1])
        let data = slot.data.withUnsafeBytes { Data(bytes: $0.baseAddress!, count: size) }
        framesDelivered &+= 1
        onFrame(Frame(data: data,
                      codec: slot.codec,
                      presentationTimeNs: slot.presentationTimeNs,
                      frameIndex: slot.key.frameIndex,
                      isKeyframe: slot.isKeyframe))
    }

    private func abandon(_ slot: Slot, reason: String) {
        framesDropped &+= 1
        if framesDropped <= 20 || framesDropped % 100 == 0 {
            print("[VideoRecv] Dropped frame \(slot.key.frameIndex): \(slot.receivedCount)/\(slot.total) packets, \(reason) (drop #\(framesDropped))")
        }
        isAwaitingKeyframe = true
        // Its missing packets may still arrive late; they must not reopen it.
        retire(slot, mayReceiveRetransmits: true)
        onLoss()
    }

    private func retire(_ slot: Slot, mayReceiveRetransmits: Bool) {
        slots.removeAll { $0 === slot }
        markRetired(slot.key, mayReceiveRetransmits: mayReceiveRetransmits)
        slot.releaseOversizedBuffers()
        spareSlots.append(slot)
    }

    /// Groups retire in stream order, so this only ever moves the in-order barrier forward.
    private func markRetired(_ key: GroupKey, mayReceiveRetransmits: Bool) {
        retiredFrameIndex = key.frameIndex
        rememberRetiredGroup(key, mayReceiveRetransmits: mayReceiveRetransmits)
    }

    private func rememberRetiredGroup(_ key: GroupKey, mayReceiveRetransmits: Bool) {
        retiredGroups.append(RetiredGroup(key: key, mayReceiveRetransmits: mayReceiveRetransmits))
        if retiredGroups.count > Self.retiredKeyCapacity {
            retiredGroups.removeFirst()
        }
    }

    private func noteUnusableGroup(_ key: GroupKey, reason: String) {
        framesDropped &+= 1
        if framesDropped <= 20 || framesDropped % 100 == 0 {
            print("[VideoRecv] Dropping frame \(key.frameIndex): \(reason)")
        }
        // Remember it so its remaining packets are ignored, without moving the in-order barrier
        // past groups that are still being reassembled.
        rememberRetiredGroup(key, mayReceiveRetransmits: true)
        isAwaitingKeyframe = true
        onLoss()
    }

    private func restart() {
        for slot in slots {
            slot.releaseOversizedBuffers()
            spareSlots.append(slot)
        }
        slots.removeAll()
        newestFrameIndex = nil
        retiredFrameIndex = nil
        retiredGroups.removeAll()
        isAwaitingKeyframe = false
    }

    // MARK: - FEC

    /// XOR parity recovers exactly one missing data packet in a FEC group.
    private func recoverFecGroup(_ group: Int, in slot: Slot) {
        guard group < slot.fecGroupCount, slot.fecReceived[group] else { return }
        let start = group * FEC.groupSize
        let end = min(start + FEC.groupSize, slot.total)
        var missing = -1
        for index in start..<end where !slot.received[index] {
            guard missing < 0 else { return }
            missing = index
        }
        guard missing >= 0 else { return }

        let payload = OXRProtocol.maxPacketPayload
        slot.data.withUnsafeMutableBytes { data in
            slot.fecData.withUnsafeBytes { fec in
                let dst = data.baseAddress!.assumingMemoryBound(to: UInt8.self) + missing * payload
                let parity = fec.baseAddress!.assumingMemoryBound(to: UInt8.self) + group * payload
                dst.update(from: parity, count: payload)
                for index in start..<end where index != missing {
                    let src = data.baseAddress!.assumingMemoryBound(to: UInt8.self) + index * payload
                    for byte in 0..<Int(slot.sizes[index]) {
                        dst[byte] ^= src[byte]
                    }
                }
            }
        }

        var recoveredSize = UInt16(payload)
        if missing == end - 1 {
            let lastSize = slot.fecLastSizes[group]
            if lastSize > 0 && Int(lastSize) <= payload {
                recoveredSize = lastSize
            }
        }
        slot.received[missing] = true
        slot.sizes[missing] = recoveredSize
        slot.receivedCount += 1
        fecRecoveries &+= 1
        if fecRecoveries <= 10 || fecRecoveries % 100 == 0 {
            print("[VideoRecv] FEC recovered packet \(missing)/\(slot.total) in frame \(slot.key.frameIndex) (recovery #\(fecRecoveries))")
        }
    }

    // MARK: - NACK

    private func sendDueNacks(nowNs: Int64) {
        for slot in slots where !slot.isComplete {
            guard slot.nacksSent < Self.maxNacksPerGroup,
                  slot.lastNackNs == 0 || nowNs - slot.lastNackNs >= Self.nackRetryNs else { continue }

            // The tail of a group is known to be missing once a newer group has started or the
            // group has gone quiet; a hole below the highest received packet is known at once.
            let newerGroupExists = slots.contains { $0.sequence > slot.sequence }
            let tailClosed = newerGroupExists || nowNs - slot.lastProgressNs >= Self.nackIdleNs
            let holeBelowHighest = slot.receivedCount < slot.highestIndex + 1
            guard tailClosed || holeBelowHighest else { continue }

            let masks = slot.missingBitmasks(tailClosed: tailClosed)
            guard !masks.isEmpty else { continue }
            for (start, mask) in masks {
                var nack = NackRequest()
                nack.frameIndex = slot.key.frameIndex
                nack.packetIndexStart = UInt16(start)
                nack.totalPackets = slot.key.totalPackets
                nack.missingBitmask = mask
                onNack(nack)
                nacksSent &+= 1
            }
            slot.nacksSent += 1
            slot.lastNackNs = nowNs
        }
    }
}
