// SPDX-License-Identifier: MPL-2.0

// VideoReceiver.swift — Receives encoded video packets on UDP 9944 and hands them to
// FrameReassembler, which delivers complete NAL units in order.
//
// Hot path uses raw memory (UnsafeMutablePointer) to avoid Swift Data COW overhead
// which was causing the recv loop to be too slow → kernel UDP buffer overflow → packet loss.

import Foundation
import os

public final class VideoReceiver: @unchecked Sendable {
    public typealias OnNalUnit = @Sendable (Data, Int64, Int64) -> Void
    public typealias OnEncodedNalUnit = @Sendable (EncodedNalUnit) -> Void
    /// (presentationTimeNs, position xyz, orientation xyzw) — the head pose the server rendered
    /// this frame for, echoed back so the client can reproject the frame to the live head pose
    /// (rotation exactly; translation against an assumed depth plane).
    public typealias OnRenderPose = @Sendable (Int64, (Float, Float, Float), (Float, Float, Float, Float)) -> Void
    /// A NackRequest for the server's control port (UDP 9946), asking it to resend lost packets.
    public typealias OnNack = @Sendable (NackRequest) -> Void
    /// A frame was lost and inter frames are being dropped until the next keyframe. Called again
    /// for every dropped frame, so the receiver of this callback must rate-limit keyframe requests.
    public typealias OnFrameLoss = @Sendable () -> Void

    public struct EncodedNalUnit: Sendable {
        public let data: Data
        public let codec: VideoCodec
        public let presentationTimeNs: Int64
        public let receiveTimeNs: Int64
    }

    private struct State {
        var socket: Int32 = -1
        var workerDone: DispatchGroup?
        var running = false
        var generation: UInt64 = 0
        var packetsReceived: UInt32 = 0
        var nalUnitsDelivered: UInt32 = 0
        var groupsDropped: UInt32 = 0
        var totalFramesSeen: UInt32 = 0
        var lastFrameDeliveryTimeNs: Int64 = 0
        var lastPacketReceivedTimeNs: Int64 = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public var packetsReceived: UInt32 { state.withLock { $0.packetsReceived } }
    public var framesDelivered: UInt32 { state.withLock { $0.nalUnitsDelivered } }
    public var framesDropped: UInt32 { state.withLock { $0.groupsDropped } }
    public var totalFramesSeen: UInt32 { state.withLock { $0.totalFramesSeen } }
    public var lastFrameDeliveryTimeNs: Int64 { state.withLock { $0.lastFrameDeliveryTimeNs } }
    public var lastPacketReceivedTimeNs: Int64 { state.withLock { $0.lastPacketReceivedTimeNs } }

    private let port: UInt16

    public convenience init() {
        self.init(port: OXRProtocol.videoPort)
    }

    init(port: UInt16) {
        self.port = port
    }

    public func start(onNalUnit: @escaping OnNalUnit, onRenderPose: OnRenderPose? = nil) {
        startReceivingEncoded(onNalUnit: { frame in
            onNalUnit(frame.data, frame.presentationTimeNs, frame.receiveTimeNs)
        }, onRenderPose: onRenderPose)
    }

    /// Binds the socket before returning so callers can safely start the server stream.
    @discardableResult
    public func startReceivingEncoded(onNalUnit: @escaping OnEncodedNalUnit,
                                      onRenderPose: OnRenderPose? = nil,
                                      onNack: OnNack? = nil,
                                      onFrameLoss: OnFrameLoss? = nil) -> UInt16? {
        let startContext = state.withLock { state -> (generation: UInt64, previousWorkerDone: DispatchGroup?)? in
            guard !state.running else { return nil }
            let previousWorkerDone = state.workerDone
            // A new connection must wait for its own video. Old counters would suppress
            // ClientConnect retries and make a restarted stream appear to have stalled.
            state = State(running: true, generation: state.generation &+ 1)
            return (state.generation, previousWorkerDone)
        }
        guard let (generation, previousWorkerDone) = startContext else { return nil }
        if let previousWorkerDone {
            _ = previousWorkerDone.wait(timeout: .now() + .milliseconds(25))
            guard isRunning(generation: generation) else { return nil }
        }

        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else {
            state.withLock { if $0.generation == generation { $0.running = false } }
            print("[VideoRecv] Failed to create socket: \(errno)")
            return nil
        }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))

        // Request large receive buffer — critical for high-bitrate UDP video
        var rcvBuf: Int32 = 8 * 1024 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size))

        // Verify actual buffer size
        var actualBuf: Int32 = 0
        var optLen = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_RCVBUF, &actualBuf, &optLen)
        print("[VideoRecv] Requested \(rcvBuf) byte recv buffer, got \(actualBuf)")

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            print("[VideoRecv] Bind failed: \(errno)")
            close(fd)
            state.withLock { if $0.generation == generation { $0.running = false } }
            return nil
        }

        if port == 0 {
            var addressLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let result = withUnsafeMutablePointer(to: &addr) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(fd, $0, &addressLength)
                }
            }
            guard result == 0 else {
                print("[VideoRecv] getsockname failed: \(errno)")
                close(fd)
                state.withLock { if $0.generation == generation { $0.running = false } }
                return nil
            }
        }
        let boundPort = UInt16(bigEndian: addr.sin_port)

        // Short timeout: responsive stop(), and the reassembler's NACK and abandon timers run
        // on the idle path.
        var tv = timeval(tv_sec: 0, tv_usec: 5_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let workerDone = DispatchGroup()
        workerDone.enter()
        let shouldContinue = state.withLock { state in
            guard state.running, state.generation == generation else { return false }
            state.socket = fd
            state.workerDone = workerDone
            return true
        }
        guard shouldContinue else {
            close(fd)
            workerDone.leave()
            return nil
        }
        print("[VideoRecv] Listening on port \(boundPort)")

        let thread = Thread { [self] in
            self.receiveLoop(fd: fd, generation: generation, onNalUnit: onNalUnit, onRenderPose: onRenderPose,
                             onNack: onNack, onFrameLoss: onFrameLoss)

            state.withLock { state in
                if state.generation == generation && state.socket == fd {
                    state.running = false
                    state.socket = -1
                }
            }
            close(fd)
            workerDone.leave()
            print("[VideoRecv] Stopped")
        }
        thread.qualityOfService = .userInteractive
        thread.name = "oxr.video.recv"
        thread.start()
        return boundPort
    }

    public func stop() {
        // The receive thread closes its own socket after exiting recv() (bounded by SO_RCVTIMEO),
        // so the descriptor cannot be closed and reused while that thread is still reading it.
        state.withLock { state in
            state.running = false
            state.socket = -1
        }
    }

    private func isRunning(generation: UInt64) -> Bool {
        state.withLock { $0.running && $0.generation == generation }
    }

    // MARK: - Receive loop (raw memory, zero-copy hot path)

    private func receiveLoop(fd: Int32, generation: UInt64, onNalUnit: @escaping OnEncodedNalUnit, onRenderPose: OnRenderPose?,
                             onNack: OnNack?, onFrameLoss: OnFrameLoss?) {
        let headerSize = MemoryLayout<VideoPacketHeader>.size
        let maxPacketSize = headerSize + OXRProtocol.maxPacketPayload

        // Receive buffer — stack-like, reused every iteration
        let recvBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: maxPacketSize)
        defer { recvBuf.deallocate() }

        let reassembler = FrameReassembler(onFrame: { [self] frame in
            let deliveryTimeNs = Self.monotonicNs()
            let deliveredCount = state.withLock { state -> UInt32? in
                guard state.running, state.generation == generation else { return nil }
                state.nalUnitsDelivered &+= 1
                state.lastFrameDeliveryTimeNs = deliveryTimeNs
                return state.nalUnitsDelivered
            }
            guard let deliveredCount else { return }
            if deliveredCount <= 10 || deliveredCount % 200 == 0 {
                print("[VideoRecv] NAL #\(deliveredCount) (\(frame.data.count) bytes, frame \(frame.frameIndex))")
            }
            onNalUnit(EncodedNalUnit(
                data: frame.data,
                codec: frame.codec,
                presentationTimeNs: frame.presentationTimeNs,
                receiveTimeNs: deliveryTimeNs
            ))
        }, onNack: { nack in
            onNack?(nack)
        }, onLoss: {
            onFrameLoss?()
        })

        func publishCounters() {
            state.withLock { state in
                guard state.running, state.generation == generation else { return }
                state.groupsDropped = reassembler.framesDropped
                state.totalFramesSeen = reassembler.groupsSeen
            }
        }

        while isRunning(generation: generation) {
            let n = recv(fd, recvBuf, maxPacketSize, 0)
            guard isRunning(generation: generation) else { break }

            guard n > headerSize else {
                // Timeout or runt: let the reassembler NACK quiet groups and abandon expired ones.
                reassembler.tick(nowNs: Self.monotonicNs())
                publishCounters()
                continue
            }

            let nowNs = Self.monotonicNs()
            state.withLock {
                guard $0.running, $0.generation == generation else { return }
                $0.packetsReceived &+= 1
                $0.lastPacketReceivedTimeNs = nowNs
            }

            // Parse header directly from raw memory (no Data, no copies)
            let header = UnsafeRawPointer(recvBuf).loadUnaligned(as: VideoPacketHeader.self)
            let payloadSize = min(Int(header.payloadSize), n - headerSize)

            // Render pose packet — the head pose the server rendered this frame for. The payload
            // is position xyz then orientation xyzw (7 floats).
            if header.flags & VideoFlags.renderPose != 0 {
                if let onRenderPose, payloadSize >= MemoryLayout<Float>.size * 7 {
                    let base = UnsafeRawPointer(recvBuf + headerSize)
                    let px = base.loadUnaligned(fromByteOffset: 0, as: Float.self)
                    let py = base.loadUnaligned(fromByteOffset: 4, as: Float.self)
                    let pz = base.loadUnaligned(fromByteOffset: 8, as: Float.self)
                    let ox = base.loadUnaligned(fromByteOffset: 12, as: Float.self)
                    let oy = base.loadUnaligned(fromByteOffset: 16, as: Float.self)
                    let oz = base.loadUnaligned(fromByteOffset: 20, as: Float.self)
                    let ow = base.loadUnaligned(fromByteOffset: 24, as: Float.self)
                    onRenderPose(header.presentationTimeNs, (px, py, pz), (ox, oy, oz, ow))
                }
                continue
            }

            reassembler.ingest(header: header,
                               payload: UnsafeRawBufferPointer(start: recvBuf + headerSize, count: payloadSize),
                               nowNs: nowNs)
            publishCounters()
        }
    }

    public static func monotonicNs() -> Int64 {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        let ticks = mach_absolute_time()
        return Int64(ticks * UInt64(info.numer) / UInt64(info.denom))
    }
}
