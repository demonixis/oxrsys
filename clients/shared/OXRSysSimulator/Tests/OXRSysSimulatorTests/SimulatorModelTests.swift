// SPDX-License-Identifier: MPL-2.0

import Foundation
import XCTest
@testable import OXRSysSimulator
import OXRSysStreaming

final class SimulatorModelTests: XCTestCase {
    private let second: Int64 = 1_000_000_000

    /// Minimal loopback UDP socket impersonating the runtime's control port.
    private final class FakeControlServer {
        let fd: Int32
        let port: UInt16

        init() throws {
            let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else { throw XCTSkip("no UDP socket") }
            self.fd = fd

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let bound = withUnsafeMutablePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.bind(fd, sa, length) == 0 && getsockname(fd, sa, &length) == 0
                }
            }
            guard bound else {
                close(fd)
                throw XCTSkip("cannot bind loopback UDP")
            }
            port = UInt16(bigEndian: addr.sin_port)
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        }

        deinit { close(fd) }

        func receive() -> (bytes: [UInt8], sender: sockaddr_in)? {
            var buffer = [UInt8](repeating: 0, count: 2048)
            var sender = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &sender) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    recvfrom(fd, &buffer, buffer.count, 0, sa, &length)
                }
            }
            guard count > 0 else { return nil }
            return (Array(buffer.prefix(count)), sender)
        }

        func send(_ bytes: [UInt8], to address: sockaddr_in) {
            var address = address
            _ = withUnsafePointer(to: &address) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(fd, bytes, bytes.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    private func makeIsolatedDefaults() -> (defaults: UserDefaults, suiteName: String) {
        let suiteName = "net.demonixis.oxrsys-simulator.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (defaults, suiteName)
    }

    private func makeDiscoveredServer(name: String = "Studio Mac", address: String = "127.0.0.1") -> DiscoveredServer {
        var announce = ServerAnnounce()
        announce.refreshRateHz = 90
        announce.renderWidth = 2400
        announce.renderHeight = 1200
        announce.encodedWidth = 2400
        announce.encodedHeight = 1200
        withUnsafeMutableBytes(of: &announce.serverName) { dest in
            dest.initializeMemory(as: UInt8.self, repeating: 0)
            let bytes = Array(name.utf8.prefix(63))
            for (index, byte) in bytes.enumerated() {
                dest[index] = byte
            }
        }
        return DiscoveredServer(announce: announce, address: address)
    }

    private func connectResultBytes(_ code: ConnectResultCode, owner: String = "") -> [UInt8] {
        var result = ConnectResult()
        result.result = code.rawValue
        withUnsafeMutableBytes(of: &result.ownerName) { dest in
            dest.initializeMemory(as: UInt8.self, repeating: 0)
            let bytes = Array(owner.utf8.prefix(63))
            for (index, byte) in bytes.enumerated() {
                dest[index] = byte
            }
        }
        return withUnsafeBytes(of: result) { Array($0) }
    }

    func testMakeClientConnectAdvertisesControlRepliesAndCodecs() {
        let connect = SimulatorModel.makeClientConnect(refreshRateHz: 90)
        XCTAssertEqual(connect.type, MessageType.clientConnect.rawValue)
        XCTAssertEqual(connect.refreshRateHz, 90)
        XCTAssertEqual(connect.preferredCodec, VideoCodec.h265.rawValue)
        XCTAssertEqual(connect.supportedCodecs, ClientCodecCapability.h265 | ClientCodecCapability.h264)
        XCTAssertNotEqual(connect.clientCapabilities & ClientCapabilityFlags.controlReplies, 0)

        let deviceName = withUnsafeBytes(of: connect.deviceName) { raw -> String in
            let bytes = raw.bindMemory(to: UInt8.self)
            let length = bytes.firstIndex(of: 0) ?? 64
            return String(decoding: bytes[..<length], as: UTF8.self)
        }
        XCTAssertEqual(deviceName, "OXRSys Simulator")
    }

    func testDirectConnectValidationAndUserDefaultsPersistence() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = SimulatorModel(userDefaults: defaults, createRenderer: false)
        XCTAssertFalse(model.directServerHostIsValid)

        model.directServerHost = "192.168.1.10:9946"
        XCTAssertFalse(model.directServerHostIsValid)
        model.connectDirect()
        XCTAssertEqual(model.state, .disconnected)
        XCTAssertTrue(model.statusText.contains("IPv4"))
        XCTAssertNil(defaults.string(forKey: SimulatorModel.directServerHostPreferenceKey))

        model.directServerHost = " 192.168.1.42 "
        XCTAssertTrue(model.directServerHostIsValid)
        model.connectDirect()
        XCTAssertEqual(model.state, .discovering)
        XCTAssertEqual(model.directServerHost, "192.168.1.42")
        XCTAssertEqual(defaults.string(forKey: SimulatorModel.directServerHostPreferenceKey), "192.168.1.42")
        model.disconnect()

        let reloaded = SimulatorModel(userDefaults: defaults, createRenderer: false)
        XCTAssertEqual(reloaded.directServerHost, "192.168.1.42")
        XCTAssertTrue(reloaded.directServerHostIsValid)
    }

    @MainActor
    func testConnectUsesLiveControlSocketForRepliesAndServerDisconnect() async throws {
        let server = try FakeControlServer()
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = SimulatorModel(
            userDefaults: defaults,
            controlPort: server.port,
            createRenderer: false
        )
        defer { model.disconnect() }

        model.discoveredServer = makeDiscoveredServer(name: "Studio Mac", address: "127.0.0.1")
        model.connect()

        XCTAssertEqual(model.state, .streaming)
        XCTAssertTrue(model.shouldDisableIdleTimer)

        let connectPacket = try XCTUnwrap(server.receive())
        XCTAssertEqual(connectPacket.bytes.count, MemoryLayout<ClientConnect>.size)
        XCTAssertEqual(connectPacket.bytes.first, MessageType.clientConnect.rawValue)

        let decodedConnect = connectPacket.bytes.withUnsafeBytes { raw in
            raw.loadUnaligned(as: ClientConnect.self)
        }
        XCTAssertNotEqual(decodedConnect.clientCapabilities & ClientCapabilityFlags.controlReplies, 0)

        // Reply directly to the ClientConnect source port with ConnectResult(.busy) and verify
        // the live ControlChannel receives it and surfaces the owner in SimulatorModel.
        server.send(connectResultBytes(.busy, owner: "Quest 3"), to: connectPacket.sender)
        let busyDeadline = Date().addingTimeInterval(2)
        while !model.isServerRefused, Date() < busyDeadline {
            model.updateStats()
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(model.isServerRefused)
        XCTAssertEqual(model.streamNotice, "Studio Mac is streaming to Quest 3")

        // Send StreamIdle to the same socket and verify waiting-for-app status.
        server.send(withUnsafeBytes(of: StreamIdle()) { Array($0) }, to: connectPacket.sender)
        let idleDeadline = Date().addingTimeInterval(2)
        while !model.isWaitingForApp, Date() < idleDeadline {
            model.updateStats()
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(model.isWaitingForApp)
        XCTAssertEqual(model.streamNotice, "Waiting for the app on Studio Mac…")

        // Send ServerDisconnect to the same socket and verify clean disconnect instead of freezing.
        server.send([MessageType.serverDisconnect.rawValue], to: connectPacket.sender)
        let disconnectDeadline = Date().addingTimeInterval(2)
        while model.state != .disconnected, Date() < disconnectDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(model.state, .disconnected)
        XCTAssertFalse(model.shouldDisableIdleTimer)
        XCTAssertEqual(model.statusText, "The server ended the session")
        XCTAssertNil(model.streamNotice)
    }

    @MainActor
    func testEvaluateStreamHealthSurfacesRepliesAndEnforcesWatchdogs() throws {
        let server = try FakeControlServer()
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = SimulatorModel(
            userDefaults: defaults,
            controlPort: server.port,
            createRenderer: false
        )
        defer { model.disconnect() }

        model.discoveredServer = makeDiscoveredServer(name: "Studio Mac", address: "127.0.0.1")
        model.connect()
        _ = server.receive()

        let base = VideoReceiver.monotonicNs()

        // 1. Busy reply backs off connect resend and surfaces owner name.
        var busyReplies = ServerReplies()
        let busyBytes = connectResultBytes(.busy, owner: "Vision Pro")
        XCTAssertTrue(busyBytes.withUnsafeBytes { busyReplies.apply($0, nowNs: base + second) })
        let busyAction = model.evaluateStreamHealth(
            nowNs: base + second,
            packetsReceived: 0,
            framesDelivered: 0,
            lastFrameDeliveryTimeNs: 0,
            framesDecoded: 0,
            replies: busyReplies
        )
        XCTAssertEqual(busyAction, .keepAlive(resendClientConnect: false, requestRecoveryKeyframe: false))
        XCTAssertTrue(model.isServerRefused)
        XCTAssertEqual(model.streamNotice, "Studio Mac is streaming to Vision Pro")

        // 2. Encoder failure retries after connectRetryNs and surfaces error.
        var failedReplies = ServerReplies()
        let failBytes = connectResultBytes(.encoderFailed)
        XCTAssertTrue(failBytes.withUnsafeBytes { failedReplies.apply($0, nowNs: base + 4 * second) })
        let failAction = model.evaluateStreamHealth(
            nowNs: base + 4 * second,
            packetsReceived: 0,
            framesDelivered: 0,
            lastFrameDeliveryTimeNs: 0,
            framesDecoded: 0,
            replies: failedReplies
        )
        XCTAssertEqual(failAction, .keepAlive(resendClientConnect: true, requestRecoveryKeyframe: false))
        XCTAssertTrue(model.isServerRefused)
        XCTAssertEqual(model.streamNotice, "Studio Mac could not start its video encoder. Retrying…")

        // 3. Live decoded video clears the notice banner.
        var acceptedReplies = ServerReplies()
        let acceptedBytes = connectResultBytes(.accepted)
        XCTAssertTrue(acceptedBytes.withUnsafeBytes { acceptedReplies.apply($0, nowNs: base + 5 * second) })
        let liveAction = model.evaluateStreamHealth(
            nowNs: base + 5 * second,
            packetsReceived: 40,
            framesDelivered: 10,
            lastFrameDeliveryTimeNs: base + 5 * second,
            framesDecoded: 10,
            replies: acceptedReplies
        )
        XCTAssertEqual(liveAction, .keepAlive(resendClientConnect: false, requestRecoveryKeyframe: false))
        XCTAssertNil(model.streamNotice)
        XCTAssertEqual(model.statusText, "Streaming")
        XCTAssertFalse(model.isServerRefused)

        // 4. StreamIdle mid-session keeps session alive without spamming keyframes.
        var idleReplies = acceptedReplies
        let idleBytes = withUnsafeBytes(of: StreamIdle()) { Array($0) }
        XCTAssertTrue(idleBytes.withUnsafeBytes { idleReplies.apply($0, nowNs: base + 8 * second) })
        let idleAction = model.evaluateStreamHealth(
            nowNs: base + 8 * second,
            packetsReceived: 40,
            framesDelivered: 10,
            lastFrameDeliveryTimeNs: base + 5 * second,
            framesDecoded: 10,
            replies: idleReplies
        )
        XCTAssertEqual(idleAction, .keepAlive(resendClientConnect: false, requestRecoveryKeyframe: false))
        XCTAssertTrue(model.isWaitingForApp)
        XCTAssertEqual(model.streamNotice, "Waiting for the app on Studio Mac…")

        // 5. Burst loss (packets still arriving, no frames > 2s, not waiting for app) requests recovery keyframe.
        let lossAction = model.evaluateStreamHealth(
            nowNs: base + 10 * second,
            packetsReceived: 45,
            framesDelivered: 10,
            lastFrameDeliveryTimeNs: base + 5 * second,
            framesDecoded: 10,
            replies: acceptedReplies
        )
        XCTAssertEqual(lossAction, .keepAlive(resendClientConnect: false, requestRecoveryKeyframe: true))
        XCTAssertEqual(model.streamNotice, "Recovering video…")

        // 6. Server stops sending both packets and replies for > 2s -> disconnect.
        let deadAction = model.evaluateStreamHealth(
            nowNs: base + 13 * second,
            packetsReceived: 45,
            framesDelivered: 10,
            lastFrameDeliveryTimeNs: base + 5 * second,
            framesDecoded: 10,
            replies: acceptedReplies
        )
        XCTAssertEqual(deadAction, .disconnect(reason: "Server stopped streaming"))
    }

    @MainActor
    func testBackgroundAndActiveLifecycleTransitions() throws {
        let server = try FakeControlServer()
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = SimulatorModel(
            userDefaults: defaults,
            controlPort: server.port,
            createRenderer: false
        )
        defer { model.disconnect() }

        // Disconnected stays disconnected across background/active.
        model.handleDidEnterBackground()
        XCTAssertEqual(model.state, .disconnected)
        model.handleDidBecomeActive()
        XCTAssertEqual(model.state, .disconnected)

        // Streaming disconnects cleanly on background (sending goodbye) and resumes on active.
        model.discoveredServer = makeDiscoveredServer(name: "Studio Mac", address: "127.0.0.1")
        model.connect()
        _ = server.receive() // consume ClientConnect
        XCTAssertEqual(model.state, .streaming)
        XCTAssertTrue(model.shouldDisableIdleTimer)

        // Stale disconnect generation must not tear down the active session.
        model.handleServerDisconnect(generation: 0)
        XCTAssertEqual(model.state, .streaming)

        model.handleDidEnterBackground()
        XCTAssertEqual(model.state, .disconnected)
        XCTAssertFalse(model.shouldDisableIdleTimer)
        XCTAssertEqual(model.statusText, "Paused while in the background")

        // Server should have received the goodbye message.
        let goodbye = try XCTUnwrap(server.receive())
        XCTAssertEqual(goodbye.bytes, [MessageType.serverDisconnect.rawValue])

        // Returning active initiates reconnect discovery to the remembered host.
        model.handleDidBecomeActive()
        XCTAssertEqual(model.state, .discovering)
        XCTAssertEqual(model.statusText, "Contacting 127.0.0.1...")

        model.disconnect()
        XCTAssertEqual(model.state, .disconnected)
    }
}
