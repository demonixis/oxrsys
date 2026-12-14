// SPDX-License-Identifier: MPL-2.0

// ControlChannel.swift — Control traffic with the server on UDP 9946.
// Sends ClientConnect, latency reports, keyframe requests, packet NACKs and the ServerDisconnect
// goodbye from one socket, so the server's replies to the ClientConnect source port reach it.
// Of the server's messages ServerDisconnect, StreamIdle, ConnectResult and haptics are handled;
// stream reconfiguration is not implemented.

import Foundation
import os

public final class ControlChannel: @unchecked Sendable {
    public typealias OnServerDisconnect = @Sendable () -> Void
    public typealias OnHaptics = @Sendable (HapticsCommand) -> Void

    private struct State {
        var socket: Int32 = -1
        var serverAddr = sockaddr_in()
        var replies = ServerReplies()
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    /// Opens the control socket. `onServerDisconnect` runs on a background thread when the server
    /// at `serverIP` sends ServerDisconnect, and `onHaptics` for each haptics command it sends.
    public func connect(serverIP: String,
                        port: UInt16 = OXRProtocol.controlPort,
                        onServerDisconnect: OnServerDisconnect? = nil,
                        onHaptics: OnHaptics? = nil) {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return }

        // Bind now so the receive thread has a port before the first send.
        var local = sockaddr_in()
        local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        local.sin_family = sa_family_t(AF_INET)
        local.sin_addr.s_addr = INADDR_ANY
        let bound = withUnsafePointer(to: &local) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            print("[Control] Bind failed: \(errno)")
            close(fd)
            return
        }
        var timeout = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, serverIP, &addr.sin_addr)
        let serverAddr = addr

        // The previous socket, if any, is closed by its own receive thread once it sees it has
        // been replaced, so its descriptor cannot be reused while that thread still reads it.
        state.withLock { state in
            state.socket = fd
            state.serverAddr = serverAddr
            state.replies = ServerReplies()
        }

        let thread = Thread { [self] in
            receiveLoop(fd: fd, serverAddress: serverAddr.sin_addr.s_addr,
                        onServerDisconnect: onServerDisconnect, onHaptics: onHaptics)
            close(fd)
        }
        thread.qualityOfService = .userInitiated
        thread.name = "oxr.control.recv"
        thread.start()
        print("[Control] Connected to \(serverIP):\(port)")
    }

    public func sendClientConnect(_ connect: ClientConnect) {
        sendValue(connect)
    }

    public func sendLatencyReport(_ report: LatencyReport) {
        sendValue(report)
    }

    public func requestKeyframe(reason: UInt32 = KeyframeReason.frameLoss.rawValue, detail: UInt32 = 0) {
        var req = RequestKeyframe()
        req.reasonFlags = reason
        req.detail = detail
        sendValue(req)
    }

    public func sendNack(_ nack: NackRequest) {
        sendValue(nack)
    }

    /// Tells the server this client is leaving: the one-byte ServerDisconnect message, the same
    /// one the Android client sends. UDP is best-effort, so it is sent a few times; the server
    /// acts on the first and ignores the rest once the client is gone.
    public func sendGoodbye() {
        let message = MessageType.serverDisconnect.rawValue
        for _ in 0..<3 {
            sendValue(message)
        }
    }

    /// The StreamIdle and ConnectResult replies received since `connect`.
    public func serverReplies() -> ServerReplies {
        state.withLock { $0.replies }
    }

    public func disconnect() {
        let hadSocket = state.withLock { state in
            let socket = state.socket
            state.socket = -1
            return socket >= 0
        }
        if hadSocket {
            print("[Control] Disconnected")
        }
    }

    private func receiveLoop(fd: Int32, serverAddress: in_addr_t, onServerDisconnect: OnServerDisconnect?,
                             onHaptics: OnHaptics?) {
        var buffer = [UInt8](repeating: 0, count: 256)
        while state.withLock({ $0.socket == fd }) {
            var sender = sockaddr_in()
            var senderLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let received = withUnsafeMutablePointer(to: &sender) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    recvfrom(fd, &buffer, buffer.count, 0, sa, &senderLength)
                }
            }
            guard received >= 1, sender.sin_addr.s_addr == serverAddress else { continue }
            let nowNs = VideoReceiver.monotonicNs()
            let message = Array(buffer.prefix(received))
            enum Received {
                case stale
                case reply
                case message
            }
            let classification = state.withLock { state -> Received in
                guard state.socket == fd else { return .stale }
                if message.withUnsafeBytes({ state.replies.apply($0, nowNs: nowNs) }) {
                    return .reply
                }
                return .message
            }
            switch classification {
            case .stale:
                return
            case .reply:
                continue
            case .message:
                break
            }
            if let haptics = message.withUnsafeBytes({ HapticsCommand.decode($0) }) {
                onHaptics?(haptics)
                continue
            }
            if buffer[0] == MessageType.serverDisconnect.rawValue {
                print("[Control] Server ended the session")
                onServerDisconnect?()
            }
        }
    }

    private func sendValue<T: Sendable>(_ value: T) {
        // Non-blocking sendto inside the lock guarantees every send using `fd` finishes before
        // connect()/disconnect() detaches `fd` and the receive thread closes it, preventing
        // sendto() from ever targeting a closed or reused descriptor.
        state.withLock { state in
            guard state.socket >= 0 else { return }
            let fd = state.socket
            var serverAddr = state.serverAddr
            var copy = value
            withUnsafeBytes(of: &copy) { raw in
                withUnsafePointer(to: &serverAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        _ = sendto(fd, raw.baseAddress, raw.count, MSG_DONTWAIT, sa,
                                   socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
    }
}
