// SPDX-License-Identifier: MPL-2.0

// DiscoveryClient.swift — Receives ServerAnnounce through UDP broadcast or a bounded
// direct unicast request, then sends ClientConnect back to the server.

import Foundation
import os

public struct DiscoveredServer: Sendable {
    public let announce: ServerAnnounce
    public let address: String // Server IP

    public var name: String { announce.serverNameString }
    public var resolution: String { "\(announce.encodedWidth)x\(announce.encodedHeight)" }
    public var refreshRate: UInt32 { announce.refreshRateHz }

    public init(announce: ServerAnnounce, address: String) {
        self.announce = announce
        self.address = address
    }
}

public final class DiscoveryClient: @unchecked Sendable {
    private static let directDiscoveryAttempts = 3
    private static let directDiscoveryResolutionTimeout = DispatchTimeInterval.seconds(2)
    private static let directDiscoveryTimeoutMicroseconds: Int32 = 750_000
    private static let directDiscoveryTimeoutMilliseconds: Int32 = 750
    private static let discoveryPollTimeoutMilliseconds: Int32 = 250
    private static let probeIntervalNs: UInt64 = 1_000_000_000

    private struct WakePipe {
        let readFd: Int32
        let writeFd: Int32

        static func make() -> WakePipe {
            var fds: [Int32] = [-1, -1]
            guard Darwin.pipe(&fds) == 0 else {
                return WakePipe(readFd: -1, writeFd: -1)
            }
            for fd in fds {
                _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
                let flags = fcntl(fd, F_GETFL)
                if flags >= 0 {
                    _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
                }
            }
            return WakePipe(readFd: fds[0], writeFd: fds[1])
        }

        func closeAll() {
            if readFd >= 0 { Darwin.close(readFd) }
            if writeFd >= 0 { Darwin.close(writeFd) }
        }
    }

    private final class IPv4Resolution: @unchecked Sendable {
        private let result = OSAllocatedUnfairLock<sockaddr_in?>(initialState: nil)
        let completed = DispatchSemaphore(value: 0)

        func finish(with address: sockaddr_in?) {
            result.withLock { $0 = address }
            completed.signal()
        }

        func address() -> sockaddr_in? {
            result.withLock { $0 }
        }
    }

    private struct State {
        var socket: Int32 = -1
        var wakeWriteFd: Int32 = -1
        var workerDone: DispatchGroup?
        var running = false
        var generation: UInt64 = 0
        var additionalProbeHosts: Set<String> = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public func addProbeHost(_ host: String) {
        guard let host = Self.normalizedDirectHost(host) else { return }
        state.withLock { state in
            guard state.running else { return }
            state.additionalProbeHosts.insert(host)
            // A newly ready AWDL relay or resolved LAN address need not wait for the next sweep.
            if state.socket >= 0, let address = Self.numericIPv4Address(host) {
                Self.sendProbe(to: address, from: state.socket)
            }
        }
    }

    /// Returns a canonical IPv4 address or DNS hostname suitable for direct discovery.
    /// Ports and URL syntax are rejected because the runtime control port is fixed by protocol.
    public static func normalizedDirectHost(_ rawHost: String) -> String? {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.hasSuffix(".") {
            host.removeLast()
        }

        guard !host.isEmpty, host.utf8.count <= 253 else { return nil }
        guard !host.contains("://"), !host.contains(":"),
              !host.contains("/"), !host.contains("\\") else { return nil }
        guard !host.unicodeScalars.contains(where: CharacterSet.whitespacesAndNewlines.contains) else {
            return nil
        }

        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.isEmpty else { return nil }
        for label in labels {
            let bytes = label.utf8
            guard !bytes.isEmpty, bytes.count <= 63,
                  bytes.first != 45, bytes.last != 45 else { return nil }
            guard bytes.allSatisfy({ byte in
                (48...57).contains(byte) ||
                (65...90).contains(byte) ||
                (97...122).contains(byte) ||
                byte == 45
            }) else { return nil }
        }
        return host
    }

    /// Listens for broadcast announces until stopped. Every second it also sends a unicast
    /// DiscoveryRequest to each of `probeHosts` (IPv4 addresses or hostnames) from the same
    /// socket, so a known runtime is found even where broadcast never arrives. A runtime answers
    /// only while it is waiting for a client, so probing continues until one does.
    public func start(probeHosts: [String] = [],
                      onServerFound: @escaping @Sendable (DiscoveredServer) -> Void) {
        guard let (generation, previousWorkerDone) = beginSearch() else { return }

        let thread = Thread { [self] in
            if let previousWorkerDone {
                _ = previousWorkerDone.wait(timeout: .now() + .milliseconds(50))
                guard isRunning(generation: generation) else { return }
            }

            let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else {
                _ = finishPendingStart(generation: generation)
                print("[Discovery] Failed to create socket: \(errno)")
                return
            }

            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = OXRProtocol.discoveryPort.bigEndian
            addr.sin_addr.s_addr = INADDR_ANY

            let bindResult = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindResult == 0 else {
                print("[Discovery] Bind failed: \(errno)")
                close(fd)
                _ = finishPendingStart(generation: generation)
                return
            }

            // Short enough to keep the once-a-second probes on schedule.
            var tv = timeval(tv_sec: 0, tv_usec: 250_000)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            let wakePipe = WakePipe.make()
            let workerDone = DispatchGroup()
            workerDone.enter()
            let shouldContinue = state.withLock { state in
                guard state.running, state.generation == generation else { return false }
                state.socket = fd
                state.wakeWriteFd = wakePipe.writeFd
                state.workerDone = workerDone
                return true
            }
            guard shouldContinue else {
                close(fd)
                wakePipe.closeAll()
                workerDone.leave()
                return
            }
            print("[Discovery] Listening on port \(OXRProtocol.discoveryPort)")

            var buf = [UInt8](repeating: 0, count: 2048)
            var senderAddr = sockaddr_in()
            var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            var probeTargets: [String: sockaddr_in] = [:]
            var resolvingHosts: [String: IPv4Resolution] = [:]
            var lastProbeNs: UInt64 = 0

            while isRunning(generation: generation) {
                for (host, lookup) in resolvingHosts where lookup.completed.wait(timeout: .now()) == .success {
                    resolvingHosts.removeValue(forKey: host)
                    if let address = lookup.address() {
                        probeTargets[host] = address
                        Self.sendProbe(to: address, from: fd)
                    }
                }
                let nowNs = DispatchTime.now().uptimeNanoseconds
                if lastProbeNs == 0 || nowNs - lastProbeNs >= Self.probeIntervalNs {
                    lastProbeNs = nowNs
                    let additionalHosts = state.withLock { $0.additionalProbeHosts }
                    for host in probeHosts + additionalHosts.filter({ !probeHosts.contains($0) }) {
                        if let target = probeTargets[host] {
                            Self.sendProbe(to: target, from: fd)
                        } else if let address = Self.numericIPv4Address(host) {
                            probeTargets[host] = address
                            Self.sendProbe(to: address, from: fd)
                        } else if resolvingHosts[host] == nil {
                            let lookup = IPv4Resolution()
                            resolvingHosts[host] = lookup
                            DispatchQueue.global(qos: .userInitiated).async {
                                lookup.finish(with: Self.resolveIPv4Address(host))
                            }
                        }
                    }
                }

                guard Self.waitForReadable(
                    fd: fd,
                    wakeReadFd: wakePipe.readFd,
                    timeoutMs: Self.discoveryPollTimeoutMilliseconds
                ) else { continue }
                guard isRunning(generation: generation) else { break }

                senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &senderAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        recvfrom(fd, &buf, buf.count, MSG_DONTWAIT, sa, &senderLen)
                    }
                }

                guard n > 0, isRunning(generation: generation) else { continue }
                guard buf[0] == MessageType.serverAnnounce.rawValue else { continue }
                guard n >= OXRProtocol.serverAnnounceBaseSize else { continue }

                var announce = ServerAnnounce()
                withUnsafeMutableBytes(of: &announce) { announceBytes in
                    buf.withUnsafeBytes { raw in
                        announceBytes.copyBytes(from: raw.prefix(min(n, announceBytes.count)))
                    }
                }

                let ip = withUnsafePointer(to: senderAddr.sin_addr) { ptr in
                    var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    inet_ntop(AF_INET, ptr, &ipBuf, socklen_t(INET_ADDRSTRLEN))
                    return String(cString: ipBuf)
                }

                let server = DiscoveredServer(announce: announce, address: ip)
                print("[Discovery] Found server: \(server.name) at \(ip)")
                onServerFound(server)
            }

            _ = finish(socket: fd, wakePipe: wakePipe, workerDone: workerDone, generation: generation)
            print("[Discovery] Stopped")
        }
        thread.qualityOfService = .userInitiated
        thread.name = "oxr.discovery"
        thread.start()
    }

    /// Requests a real ServerAnnounce from a known runtime address. The request is a one-byte,
    /// append-only protocol message sent to UDP 9946 from an ephemeral source port. Retries and
    /// receive waits are bounded so a missing runtime cannot leave the UI spinning indefinitely.
    public func requestServer(
        at rawHost: String,
        onServerFound: @escaping @Sendable (DiscoveredServer) -> Void,
        onError: @escaping @Sendable (String) -> Void
    ) {
        guard let host = Self.normalizedDirectHost(rawHost) else {
            onError("Enter a valid IPv4 address or hostname without a port.")
            return
        }

        guard let (generation, previousWorkerDone) = beginSearch() else {
            onError("A server search is already in progress.")
            return
        }

        let thread = Thread { [self] in
            if let previousWorkerDone {
                _ = previousWorkerDone.wait(timeout: .now() + .milliseconds(50))
                guard isRunning(generation: generation) else { return }
            }

            let resolution = IPv4Resolution()
            DispatchQueue.global(qos: .userInitiated).async {
                resolution.finish(with: Self.resolveIPv4Address(host))
            }

            let resolutionResult = resolution.completed.wait(
                timeout: .now() + Self.directDiscoveryResolutionTimeout
            )
            guard resolutionResult == .success else {
                if finishPendingStart(generation: generation) {
                    onError("Timed out resolving \(host) to an IPv4 address.")
                }
                return
            }
            guard var targetAddress = resolution.address() else {
                if finishPendingStart(generation: generation) {
                    onError("Could not resolve \(host) to an IPv4 address.")
                }
                return
            }
            targetAddress.sin_port = OXRProtocol.controlPort.bigEndian

            let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else {
                if finishPendingStart(generation: generation) {
                    onError("Could not create the direct discovery socket.")
                }
                return
            }

            var timeout = timeval(tv_sec: 0, tv_usec: Self.directDiscoveryTimeoutMicroseconds)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                       socklen_t(MemoryLayout<timeval>.size))

            let wakePipe = WakePipe.make()
            let workerDone = DispatchGroup()
            workerDone.enter()
            let shouldContinue = state.withLock { state in
                guard state.running, state.generation == generation else { return false }
                state.socket = fd
                state.wakeWriteFd = wakePipe.writeFd
                state.workerDone = workerDone
                return true
            }
            guard shouldContinue else {
                close(fd)
                wakePipe.closeAll()
                workerDone.leave()
                return
            }

            var request = MessageType.discoveryRequest.rawValue
            var buffer = [UInt8](repeating: 0, count: 2048)

            for _ in 0..<Self.directDiscoveryAttempts where isRunning(generation: generation) {
                let sent = withUnsafePointer(to: &targetAddress) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                        sendto(fd, &request, MemoryLayout<UInt8>.size, 0, socketAddress,
                               socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                guard sent == MemoryLayout<UInt8>.size else { continue }

                let attemptDeadlineNs = DispatchTime.now().uptimeNanoseconds +
                    UInt64(Self.directDiscoveryTimeoutMilliseconds) * 1_000_000
                while isRunning(generation: generation) {
                    let nowNs = DispatchTime.now().uptimeNanoseconds
                    guard nowNs < attemptDeadlineNs else { break }
                    let remainingMs = Int32(min(
                        UInt64(Int32.max),
                        (attemptDeadlineNs - nowNs + 999_999) / 1_000_000
                    ))
                    guard Self.waitForReadable(fd: fd, wakeReadFd: wakePipe.readFd, timeoutMs: remainingMs),
                          isRunning(generation: generation) else {
                        break
                    }

                    var senderAddress = sockaddr_in()
                    var senderLength = socklen_t(MemoryLayout<sockaddr_in>.size)
                    let received = withUnsafeMutablePointer(to: &senderAddress) { pointer in
                        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                            recvfrom(fd, &buffer, buffer.count, MSG_DONTWAIT, socketAddress, &senderLength)
                        }
                    }

                    guard received >= OXRProtocol.serverAnnounceBaseSize,
                          buffer[0] == MessageType.serverAnnounce.rawValue,
                          senderAddress.sin_family == sa_family_t(AF_INET),
                          senderAddress.sin_port == targetAddress.sin_port,
                          senderAddress.sin_addr.s_addr == targetAddress.sin_addr.s_addr else {
                        continue
                    }

                    var announce = ServerAnnounce()
                    withUnsafeMutableBytes(of: &announce) { announceBytes in
                        buffer.withUnsafeBytes { raw in
                            announceBytes.copyBytes(from: raw.prefix(min(received, announceBytes.count)))
                        }
                    }

                    guard let address = Self.ipv4String(senderAddress.sin_addr) else { continue }
                    let server = DiscoveredServer(announce: announce, address: address)
                    guard finish(socket: fd, wakePipe: wakePipe, workerDone: workerDone, generation: generation) else {
                        return
                    }
                    print("[Discovery] Directly found server: \(server.name) at \(address)")
                    onServerFound(server)
                    return
                }
            }

            guard finish(socket: fd, wakePipe: wakePipe, workerDone: workerDone, generation: generation) else {
                return
            }
            onError(
                "No OXRSys runtime responded at \(host):\(OXRProtocol.controlPort). " +
                "Check the address, runtime state, and local network."
            )
        }
        thread.qualityOfService = .userInitiated
        thread.name = "oxr.discovery.direct"
        thread.start()
    }

    public func stop() {
        // Detach the socket and wake the receive thread; the worker closes its own socket and pipe
        // descriptors after leaving poll/recvfrom so no fd can be closed and reused early.
        state.withLock { state in
            state.running = false
            state.socket = -1
            if state.wakeWriteFd >= 0 {
                var byte: UInt8 = 1
                _ = Darwin.write(state.wakeWriteFd, &byte, 1)
                state.wakeWriteFd = -1
            }
        }
    }

    /// The ClientConnect this client sends: H.265 preferred, H.264 also supported.
    public static func makeClientConnect(
        deviceName: String,
        maxBitrateMbps: UInt32 = OXRProtocol.clientMaxBitrateUseServerConfig,
        refreshRateHz: UInt32 = 0,
        clientCapabilities: UInt32 = 0
    ) -> ClientConnect {
        var connect = ClientConnect()
        connect.versionMajor = OXRProtocol.versionMajor
        connect.versionMinor = OXRProtocol.versionMinor
        connect.preferredCodec = VideoCodec.h265.rawValue
        connect.supportedCodecs = ClientCodecCapability.h265 | ClientCodecCapability.h264
        connect.maxBitrateMbps = maxBitrateMbps
        connect.refreshRateHz = refreshRateHz
        connect.clientCapabilities = clientCapabilities
        connect.setDeviceName(deviceName)
        return connect
    }

    /// Send ClientConnect and stop discovery. Does NOT block — sends immediately.
    public func sendConnect(
        to server: DiscoveredServer,
        deviceName: String = "OXRSys Client",
        maxBitrateMbps: UInt32 = OXRProtocol.clientMaxBitrateUseServerConfig,
        refreshRateHz: UInt32 = 0,
        clientCapabilities: UInt32 = 0
    ) {
        // Send on a separate socket — no dependency on the discovery thread.
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else {
            print("[Discovery] Failed to create socket for connect: \(errno)")
            return
        }

        var connect = Self.makeClientConnect(
            deviceName: deviceName,
            maxBitrateMbps: maxBitrateMbps,
            refreshRateHz: refreshRateHz,
            clientCapabilities: clientCapabilities
        )

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = OXRProtocol.controlPort.bigEndian
        inet_pton(AF_INET, server.address, &addr.sin_addr)

        let sent = withUnsafeBytes(of: &connect) { raw in
            withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(fd, raw.baseAddress, raw.count, 0, sa,
                           socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }

        close(fd)

        if sent > 0 {
            print("[Discovery] Sent ClientConnect to \(server.address) (\(sent) bytes)")
        } else {
            print("[Discovery] Failed to send ClientConnect: \(errno)")
        }

        stop()
    }

    private func beginSearch() -> (generation: UInt64, previousWorkerDone: DispatchGroup?)? {
        state.withLock { state in
            guard !state.running else { return nil }
            let previousWorkerDone = state.workerDone
            state.workerDone = nil
            state.running = true
            state.generation &+= 1
            state.additionalProbeHosts.removeAll()
            return (state.generation, previousWorkerDone)
        }
    }

    private func isRunning(generation: UInt64) -> Bool {
        state.withLock { $0.running && $0.generation == generation }
    }

    private func finishPendingStart(generation: UInt64) -> Bool {
        state.withLock { state in
            guard state.running, state.generation == generation, state.socket < 0 else { return false }
            state.running = false
            return true
        }
    }

    /// Detaches and always closes this worker's socket and wake pipe. Returns false when stop()
    /// already cancelled the search, which suppresses stale callbacks.
    private func finish(
        socket fd: Int32,
        wakePipe: WakePipe,
        workerDone: DispatchGroup,
        generation: UInt64
    ) -> Bool {
        let stillActive = state.withLock { state in
            if state.socket == fd {
                state.socket = -1
            }
            if state.wakeWriteFd == wakePipe.writeFd {
                state.wakeWriteFd = -1
            }
            guard state.running, state.generation == generation else { return false }
            state.running = false
            return true
        }
        close(fd)
        wakePipe.closeAll()
        workerDone.leave()
        return stillActive
    }

    private static func waitForReadable(fd: Int32, wakeReadFd: Int32, timeoutMs: Int32) -> Bool {
        let deadlineNs = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, timeoutMs)) * 1_000_000
        while true {
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let remainingMs: Int32
            if nowNs >= deadlineNs {
                remainingMs = 0
            } else {
                remainingMs = Int32(min(UInt64(Int32.max), (deadlineNs - nowNs + 999_999) / 1_000_000))
            }
            var pollFds = [
                pollfd(fd: fd, events: Int16(POLLIN), revents: 0),
                pollfd(fd: wakeReadFd, events: Int16(POLLIN), revents: 0),
            ]
            let count: nfds_t = wakeReadFd >= 0 ? 2 : 1
            let ready = pollFds.withUnsafeMutableBufferPointer { buffer in
                Darwin.poll(buffer.baseAddress, count, remainingMs)
            }
            if ready < 0 && errno == EINTR {
                if remainingMs == 0 { return false }
                continue
            }
            guard ready > 0 else { return false }
            if wakeReadFd >= 0 && (pollFds[1].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                return false
            }
            return (pollFds[0].revents & Int16(POLLIN)) != 0
        }
    }

    private static func sendProbe(to address: sockaddr_in, from fd: Int32) {
        var target = address
        target.sin_port = OXRProtocol.controlPort.bigEndian
        var request = MessageType.discoveryRequest.rawValue
        withUnsafePointer(to: &target) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                _ = sendto(fd, &request, MemoryLayout<UInt8>.size, MSG_DONTWAIT, socketAddress,
                           socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    private static func numericIPv4Address(_ host: String) -> sockaddr_in? {
        var result = sockaddr_in()
        result.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        result.sin_family = sa_family_t(AF_INET)
        return inet_pton(AF_INET, host, &result.sin_addr) == 1 ? result : nil
    }

    private static func resolveIPv4Address(_ host: String) -> sockaddr_in? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_protocol = IPPROTO_UDP

        var results: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &results) == 0, let results else { return nil }
        defer { freeaddrinfo(results) }

        var current: UnsafeMutablePointer<addrinfo>? = results
        while let entry = current {
            if entry.pointee.ai_family == AF_INET,
               entry.pointee.ai_addrlen >= socklen_t(MemoryLayout<sockaddr_in>.size),
               let address = entry.pointee.ai_addr {
                return UnsafeRawPointer(address).load(as: sockaddr_in.self)
            }
            current = entry.pointee.ai_next
        }
        return nil
    }

    private static func ipv4String(_ address: in_addr) -> String? {
        var address = address
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &address, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
            return nil
        }
        return String(cString: buffer)
    }
}
