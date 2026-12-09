// SPDX-License-Identifier: MPL-2.0

// PeerToPeerLink.swift — Carries the existing UDP datagrams over a direct Wi-Fi peer-to-peer
// (AWDL) Network.framework connection to the runtime's `_oxrsys-p2p._udp` service. The existing
// streaming components keep using BSD sockets against 127.0.0.1: a loopback relay tags each
// datagram with its channel and forwards it unchanged.

import Foundation
import Network

/// Channel tag carried as the first byte of every peer-to-peer datagram.
public enum PeerToPeerChannel: UInt8, Sendable {
    /// Server to client, delivered to the client's video port.
    case video = 0x01
    /// Client to server tracking port.
    case tracking = 0x02
    /// Both directions: client to server control port, server replies to the client's sender.
    case control = 0x03
}

public enum PeerToPeerFraming {
    /// The tag followed by the unmodified datagram.
    public static func frame(_ channel: PeerToPeerChannel, _ datagram: UnsafeRawBufferPointer) -> Data {
        var framed = Data(capacity: datagram.count + 1)
        framed.append(channel.rawValue)
        framed.append(contentsOf: datagram)
        return framed
    }

    /// The channel and original datagram, or nil for an unknown tag or a datagram with no payload.
    public static func unframe(_ framed: Data) -> (channel: PeerToPeerChannel, datagram: Data)? {
        guard framed.count >= 2, let channel = PeerToPeerChannel(rawValue: framed[framed.startIndex]) else {
            return nil
        }
        return (channel, framed.dropFirst())
    }
}

public struct PeerToPeerCounters: Equatable, Sendable {
    public struct Channel: Equatable, Sendable {
        public var packets: UInt64 = 0
        public var bytes: UInt64 = 0

        mutating func add(_ byteCount: Int) {
            packets &+= 1
            bytes &+= UInt64(byteCount)
        }
    }

    public var videoIn = Channel()
    public var trackingOut = Channel()
    public var controlOut = Channel()
    public var controlIn = Channel()
    public var rejectedIn: UInt64 = 0

    public var summary: String {
        func format(_ channel: Channel) -> String { "\(channel.packets) pkts/\(channel.bytes) B" }
        return "video in \(format(videoIn)), tracking out \(format(trackingOut)), " +
            "control out \(format(controlOut)), control in \(format(controlIn)), rejected \(rejectedIn)"
    }
}

/// Loopback half of the link. Binds the server's tracking and control ports on 127.0.0.1, so the
/// client's sockets aimed at 127.0.0.1 reach it, and delivers video to the client's video port.
/// All state is used only on `queue`.
public final class PeerToPeerRelay: @unchecked Sendable {
    private let queue: DispatchQueue
    private let videoPort: UInt16
    private let trackingPort: UInt16
    private let controlPort: UInt16
    private let send: @Sendable (Data) -> Void
    private var controlSocket: Int32 = -1
    private var trackingSocket: Int32 = -1
    private var sources: [DispatchSourceRead] = []
    /// The sender of the latest control datagram, which receives the server's control replies.
    private var controlSender: sockaddr_in?
    private var buffer = [UInt8](repeating: 0, count: 65_536)

    /// Counters since the last `takeCounters()`.
    private var counters = PeerToPeerCounters()

    /// `send` runs on `queue` with each tagged datagram for the peer-to-peer connection.
    public init(queue: DispatchQueue,
                videoPort: UInt16 = OXRProtocol.videoPort,
                trackingPort: UInt16 = OXRProtocol.trackingPort,
                controlPort: UInt16 = OXRProtocol.controlPort,
                send: @escaping @Sendable (Data) -> Void) {
        self.queue = queue
        self.videoPort = videoPort
        self.trackingPort = trackingPort
        self.controlPort = controlPort
        self.send = send
    }

    /// Binds the loopback sockets. Call on `queue`. False if either port cannot be bound.
    public func start() -> Bool {
        let control = Self.bindLoopback(port: controlPort)
        let tracking = Self.bindLoopback(port: trackingPort)
        guard control >= 0, tracking >= 0 else {
            print("[P2P] Could not bind loopback ports \(controlPort)/\(trackingPort): \(errno)")
            if control >= 0 {
                close(control)
            }
            if tracking >= 0 {
                close(tracking)
            }
            return false
        }
        controlSocket = control
        trackingSocket = tracking
        for (fd, channel) in [(control, PeerToPeerChannel.control), (tracking, .tracking)] {
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.forwardPending(fd: fd, channel: channel) }
            source.setCancelHandler { close(fd) }
            source.resume()
            sources.append(source)
        }
        return true
    }

    /// Forwards what is already queued on the loopback sockets, such as a goodbye sent just
    /// before, then closes them. Call on `queue`.
    public func stop() {
        guard controlSocket >= 0 else { return }
        forwardPending(fd: controlSocket, channel: .control)
        forwardPending(fd: trackingSocket, channel: .tracking)
        for source in sources {
            source.cancel()
        }
        sources = []
        controlSocket = -1
        trackingSocket = -1
        controlSender = nil
    }

    /// Delivers a tagged datagram from the peer-to-peer connection. Call on `queue`.
    public func deliver(_ framed: Data) {
        guard controlSocket >= 0, let (channel, datagram) = PeerToPeerFraming.unframe(framed) else {
            counters.rejectedIn &+= 1
            return
        }
        switch channel {
        case .video:
            var target = Self.loopbackAddress(port: videoPort)
            sendDatagram(datagram, from: trackingSocket, to: &target)
            counters.videoIn.add(datagram.count)
        case .control:
            guard var target = controlSender else {
                counters.rejectedIn &+= 1
                return
            }
            sendDatagram(datagram, from: controlSocket, to: &target)
            counters.controlIn.add(datagram.count)
        case .tracking:
            counters.rejectedIn &+= 1
        }
    }

    /// Returns the counters since the previous call and resets them. Call on `queue`.
    public func takeCounters() -> PeerToPeerCounters {
        defer { counters = PeerToPeerCounters() }
        return counters
    }

    private func forwardPending(fd: Int32, channel: PeerToPeerChannel) {
        while true {
            var sender = sockaddr_in()
            var senderLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let received = buffer.withUnsafeMutableBytes { raw in
                withUnsafeMutablePointer(to: &sender) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                        recvfrom(fd, raw.baseAddress, raw.count, MSG_DONTWAIT, address, &senderLength)
                    }
                }
            }
            guard received > 0 else { return }
            if channel == .control {
                controlSender = sender
                counters.controlOut.add(received)
            } else {
                counters.trackingOut.add(received)
            }
            send(buffer.withUnsafeBytes { PeerToPeerFraming.frame(channel, UnsafeRawBufferPointer(rebasing: $0.prefix(received))) })
        }
    }

    private func sendDatagram(_ datagram: Data, from fd: Int32, to target: inout sockaddr_in) {
        datagram.withUnsafeBytes { raw in
            withUnsafePointer(to: &target) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                    _ = sendto(fd, raw.baseAddress, raw.count, 0, address,
                               socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    private static func loopbackAddress(port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return address
    }

    private static func bindLoopback(port: UInt16) -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return -1 }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = loopbackAddress(port: port)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            close(fd)
            return -1
        }
        return fd
    }
}

/// Browses for the runtime's peer-to-peer service, connects to the first one found, and relays
/// the loopback ports over that connection while it is ready.
public final class PeerToPeerLink: @unchecked Sendable {
    public static let serviceType = "_oxrsys-p2p._udp"
    /// The server address the streaming components use to go through the link.
    public static let relayHost = "127.0.0.1"
    /// Time to finish the direct attempt and receive a runtime discovery reply through the relay.
    public static let discoveryPreferenceWindow =
        Duration.seconds(directAttemptTimeoutSeconds + 1)

    public enum Event: Sendable {
        /// Datagrams to `relayHost` now reach the runtime advertised as `serviceName`.
        case ready(serviceName: String, directInterfaceName: String)
        /// The direct attempt failed. Resolve the advertised Mac over infrastructure IPv4.
        case directUnavailable
        case localAddress(String)
        /// A ready connection failed or was cancelled.
        case lost
        /// Whether the browser currently lists a runtime advertising the service.
        case advertised(Bool)
    }

    private static let retryDelay = DispatchTimeInterval.seconds(1)
    /// How long a connection limited to the peer-to-peer radio may take before the link settles
    /// for the shared Wi-Fi network instead.
    private static let directAttemptTimeoutSeconds = 3
    private static let interruptionGrace = DispatchTimeInterval.milliseconds(750)
    private static let counterLogInterval = DispatchTimeInterval.seconds(5)

    // All state below is used only on `queue`.
    private let queue = DispatchQueue(label: "oxr.p2p", qos: .userInteractive)
    private var running = false
    private var onEvent: (@Sendable (Event) -> Void)?
    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var relay: PeerToPeerRelay?
    /// Infrastructure interfaces excluded so the connection has to use the peer-to-peer radio
    /// (awdl). Network.framework picks the shared Wi-Fi network whenever both devices are on it.
    private var prohibitedInterfaces: [NWInterface] = []
    private var requiredDirectInterface: NWInterface?
    private var directAttemptFailed = false
    private var counterTimer: DispatchSourceTimer?
    private var interruptionCheck: DispatchWorkItem?

    public init() {}

    /// Starts browsing unless already running. `onEvent` runs on the link's queue.
    public func start(onEvent: @escaping @Sendable (Event) -> Void) {
        queue.async { [self] in
            guard !running else { return }
            running = true
            self.onEvent = onEvent

            let parameters = NWParameters()
            parameters.includePeerToPeer = true
            let browser = NWBrowser(for: .bonjour(type: Self.serviceType, domain: nil), using: parameters)
            browser.stateUpdateHandler = { state in
                print("[P2P] Browser \(state)")
            }
            browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
                print("[P2P] Browse results: \(results.map { "\($0.endpoint)" })")
                guard let self, let browser, self.browser === browser else { return }
                if let connection, !results.contains(where: { $0.endpoint == connection.endpoint }) {
                    dropConnectionToStoppedRuntime()
                }
                if connection == nil && results.isEmpty {
                    resetRouteAttempt()
                }
                self.onEvent?(.advertised(!results.isEmpty))
                connectIfIdle()
            }
            browser.start(queue: queue)
            self.browser = browser
            print("[P2P] Browsing for \(Self.serviceType)")
        }
    }

    /// Stops browsing and closes the connection and relay.
    public func stop() {
        queue.async { [self] in
            guard running else { return }
            running = false
            onEvent = nil
            browser?.cancel()
            browser = nil
            closeConnection()
            resetRouteAttempt()
            print("[P2P] Stopped")
        }
    }

    private func connectIfIdle(to endpoint: NWEndpoint? = nil) {
        guard running, connection == nil,
              let result = browser?.browseResults.first(where: { endpoint == nil || $0.endpoint == endpoint }),
              case let .service(name, _, _, _) = result.endpoint else { return }

        let parameters = NWParameters.udp
        parameters.includePeerToPeer = !directAttemptFailed
        // Wi-Fi video access category: the link is dominated by real-time video, and tracking and
        // control share its latency needs. Voice is meant for small low-rate flows.
        parameters.serviceClass = .interactiveVideo
        if directAttemptFailed {
            (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        } else {
            parameters.requiredInterface = requiredDirectInterface ?? result.interfaces.first(where: Self.isPeerToPeer)
            parameters.prohibitedInterfaces = prohibitedInterfaces
        }
        let connection = NWConnection(to: result.endpoint, using: parameters)
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            self?.handle(state, of: connection, serviceName: name)
        }
        connection.pathUpdateHandler = { [weak self] path in
            guard let self, connection === self.connection, case .ready = connection.state else { return }
            self.handleReadyPath(path, connection: connection, serviceName: name)
        }
        print("[P2P] Connecting to \(name)")
        connection.start(queue: queue)
        if !directAttemptFailed {
            queue.asyncAfter(deadline: .now() + .seconds(Self.directAttemptTimeoutSeconds)) { [weak self] in
                guard let self, connection === self.connection, self.relay == nil else { return }
                self.useLocalNetwork()
            }
        }
    }

    private func handle(_ state: NWConnection.State, of connection: NWConnection, serviceName: String) {
        guard connection === self.connection else { return }
        let interfaces = connection.currentPath?.availableInterfaces.map { "\($0.name) (\($0.type))" } ?? []
        print("[P2P] Connection \(state) via \(interfaces)")

        switch state {
        case .ready:
            interruptionCheck?.cancel()
            interruptionCheck = nil
            handleReadyPath(connection.currentPath, connection: connection, serviceName: serviceName)
        case .waiting where relay != nil:
            guard interruptionCheck == nil else { return }
            let check = DispatchWorkItem { [weak self] in
                guard let self, connection === self.connection, case .waiting = connection.state else { return }
                self.retryDirectLink(on: connection)
            }
            interruptionCheck = check
            queue.asyncAfter(deadline: .now() + Self.interruptionGrace, execute: check)
        case .failed, .cancelled:
            if relay != nil {
                retryDirectLink(on: connection)
                return
            }
            if !directAttemptFailed {
                useLocalNetwork()
                return
            }
            closeConnection()
            queue.asyncAfter(deadline: .now() + Self.retryDelay) { [weak self] in self?.connectIfIdle() }
        default:
            break
        }
    }

    private func handleReadyPath(_ path: NWPath?, connection: NWConnection, serviceName: String) {
        guard let path, path.status == .satisfied else { return }
        if directAttemptFailed {
            if let address = Self.localIPv4Address(for: path.remoteEndpoint) {
                onEvent?(.localAddress(address))
            }
            return
        }

        let interfaces = path.availableInterfaces
        let required = connection.parameters.requiredInterface?.name
        let endpointInterface: String? = if case let .hostPort(host, _) = path.remoteEndpoint {
            host.interface?.name
        } else {
            nil
        }
        if let name = Self.directInterfaceName(in: interfaces.map(\.name),
                                               required: required, endpoint: endpointInterface) {
            if relay == nil {
                startRelay(on: connection)
            }
            if relay != nil {
                onEvent?(.ready(serviceName: serviceName, directInterfaceName: name))
            }
            return
        }
        if relay != nil {
            // A path update can briefly omit its effective interface. Recover only when the
            // replacement path actually reports infrastructure.
            if endpointInterface != nil ||
                (!interfaces.isEmpty && !interfaces.contains(where: Self.isPeerToPeer)) {
                retryDirectLink(on: connection)
            }
            return
        }
        guard required == nil, prohibitedInterfaces.isEmpty else {
            useLocalNetwork()
            return
        }
        requiredDirectInterface = interfaces.first(where: Self.isPeerToPeer)
        prohibitedInterfaces = interfaces.filter { !Self.isPeerToPeer($0) }
        guard requiredDirectInterface != nil || !prohibitedInterfaces.isEmpty else {
            useLocalNetwork()
            return
        }
        closeConnection()
        connectIfIdle(to: connection.endpoint)
    }

    private func retryDirectLink(on connection: NWConnection) {
        print("[P2P] AWDL link interrupted; trying the same Mac again")
        let endpoint = connection.endpoint
        closeConnection()
        resetRouteAttempt()
        onEvent?(.lost)
        connectIfIdle(to: endpoint)
    }

    /// A removed service is a runtime that stopped its listener. A UDP connection to it stays
    /// ready but carries nothing, so the link would never reach the next runtime: drop it so the
    /// browser reconnects to whatever is advertised now.
    private func dropConnectionToStoppedRuntime() {
        guard connection != nil else { return }
        print("[P2P] Runtime stopped advertising; dropping its connection")
        let wasReady = relay != nil
        closeConnection()
        resetRouteAttempt()
        if wasReady {
            onEvent?(.lost)
        }
    }

    private static func isPeerToPeer(_ interface: NWInterface) -> Bool {
        isPeerToPeerInterfaceName(interface.name)
    }

    private static func isPeerToPeerInterfaceName(_ name: String) -> Bool {
        name.hasPrefix("awdl") || name.hasPrefix("llw")
    }

    static func directInterfaceName(in names: [String], required: String? = nil,
                                    endpoint: String? = nil) -> String? {
        if let endpoint {
            return isPeerToPeerInterfaceName(endpoint) ? endpoint : nil
        }
        if let required {
            return isPeerToPeerInterfaceName(required) ? required : nil
        }
        guard names.allSatisfy(isPeerToPeerInterfaceName) else { return nil }
        return names.first
    }

    static func localIPv4Address(for endpoint: NWEndpoint?) -> String? {
        guard case let .hostPort(.ipv4(address), _) = endpoint, !address.isLoopback,
              !address.isMulticast, address != .any, address != .broadcast else { return nil }
        return IPv4Address(address.rawValue)?.debugDescription
    }

    private func resetRouteAttempt() {
        directAttemptFailed = false
        prohibitedInterfaces = []
        requiredDirectInterface = nil
    }

    private func useLocalNetwork() {
        print("[P2P] AWDL unavailable; resolving the runtime on the local network")
        let endpoint = connection?.endpoint
        directAttemptFailed = true
        closeConnection()
        onEvent?(.directUnavailable)
        connectIfIdle(to: endpoint)
    }

    private func startRelay(on connection: NWConnection) {
        let relay = PeerToPeerRelay(queue: queue) { framed in
            connection.send(content: framed, completion: .idempotent)
        }
        guard relay.start() else {
            connection.cancel()
            return
        }
        self.relay = relay
        receive(on: connection, relay: relay)
        startCounterLog()
    }

    private func receive(on connection: NWConnection, relay: PeerToPeerRelay) {
        connection.receiveMessage { [weak self] content, _, _, error in
            guard let self, connection === self.connection, error == nil else { return }
            if let content {
                relay.deliver(content)
            }
            receive(on: connection, relay: relay)
        }
    }

    private func startCounterLog() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.counterLogInterval, repeating: Self.counterLogInterval)
        timer.setEventHandler { [weak self] in
            guard let relay = self?.relay else { return }
            print("[P2P] Last 5 s: \(relay.takeCounters().summary)")
        }
        timer.resume()
        counterTimer = timer
    }

    private func closeConnection() {
        interruptionCheck?.cancel()
        interruptionCheck = nil
        counterTimer?.cancel()
        counterTimer = nil
        relay?.stop()
        relay = nil
        let connection = self.connection
        self.connection = nil
        connection?.cancel()
    }
}
