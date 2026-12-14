// SPDX-License-Identifier: MPL-2.0

import Foundation
import os
import XCTest
@testable import OXRSysStreaming

final class ControlChannelTests: XCTestCase {
    /// A loopback UDP socket standing in for the runtime's control port.
    private final class FakeServer {
        let fd: Int32
        let port: UInt16

        init() throws {
            let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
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

    func testGoodbyeIsTheOneByteServerDisconnectMessage() throws {
        let server = try FakeServer()
        let channel = ControlChannel()
        channel.connect(serverIP: "127.0.0.1", port: server.port)
        channel.sendGoodbye()
        channel.disconnect()

        for _ in 0..<3 {
            XCTAssertEqual(server.receive()?.bytes, [0x03])
        }
    }

    func testServerDisconnectToClientConnectSourceIsReported() throws {
        let server = try FakeServer()
        let channel = ControlChannel()
        let disconnected = expectation(description: "server disconnect reported")
        channel.connect(serverIP: "127.0.0.1", port: server.port, onServerDisconnect: {
            disconnected.fulfill()
        })
        channel.sendClientConnect(DiscoveryClient.makeClientConnect(deviceName: "Test"))

        let connect = try XCTUnwrap(server.receive())
        XCTAssertEqual(connect.bytes.count, MemoryLayout<ClientConnect>.size)
        XCTAssertEqual(connect.bytes.first, MessageType.clientConnect.rawValue)
        XCTAssertEqual(connect.bytes[1], OXRProtocol.versionMajor)
        XCTAssertEqual(connect.bytes[2], OXRProtocol.versionMinor)

        // The runtime addresses its control messages to the ClientConnect source port.
        server.send([ControlType.haptics.rawValue, 0, 0, 0], to: connect.sender)
        server.send([MessageType.serverDisconnect.rawValue], to: connect.sender)
        wait(for: [disconnected], timeout: 2)
        channel.disconnect()
    }

    func testConnectResultAndStreamIdleToClientConnectSourceAreRecorded() throws {
        let server = try FakeServer()
        let channel = ControlChannel()
        channel.connect(serverIP: "127.0.0.1", port: server.port)
        channel.sendClientConnect(DiscoveryClient.makeClientConnect(deviceName: "Test"))
        let connect = try XCTUnwrap(server.receive())

        var result = ConnectResult()
        result.result = ConnectResultCode.busy.rawValue
        withUnsafeMutableBytes(of: &result.ownerName) { name in
            name.copyBytes(from: Array("Quest 3".utf8))
        }
        server.send(withUnsafeBytes(of: result) { Array($0) }, to: connect.sender)
        server.send(withUnsafeBytes(of: StreamIdle()) { Array($0) }, to: connect.sender)

        let deadline = Date().addingTimeInterval(2)
        while channel.serverReplies().lastStreamIdleNs == 0, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        let replies = channel.serverReplies()
        XCTAssertEqual(replies.connectResult, .busy)
        XCTAssertEqual(replies.ownerName, "Quest 3")
        XCTAssertNotEqual(replies.lastStreamIdleNs, 0)
        channel.disconnect()
    }

    func testStaleSocketDoesNotDeliverHapticsOrDisconnectAfterDisconnect() throws {
        let server = try FakeServer()
        let channel = ControlChannel()
        let counts = OSAllocatedUnfairLock(initialState: (disconnects: 0, haptics: 0))
        channel.connect(serverIP: "127.0.0.1", port: server.port, onServerDisconnect: {
            counts.withLock { $0.disconnects += 1 }
        }, onHaptics: { _ in
            counts.withLock { $0.haptics += 1 }
        })
        channel.sendClientConnect(DiscoveryClient.makeClientConnect(deviceName: "Test"))
        let connect = try XCTUnwrap(server.receive())

        // Immediately disconnect while the receive thread is still blocked in recvfrom, then send
        // haptics and ServerDisconnect to the old socket's bound port.
        channel.disconnect()

        var haptics = HapticsCommand()
        haptics.hand = 0
        haptics.amplitude = 0.8
        haptics.durationMs = 30
        haptics.frequency = 160
        server.send(withUnsafeBytes(of: haptics) { Array($0) }, to: connect.sender)
        server.send([MessageType.serverDisconnect.rawValue], to: connect.sender)

        // Wait past the 200 ms receive timeout so the old receive thread has processed and exited.
        Thread.sleep(forTimeInterval: 0.3)
        let observed = counts.withLock { $0 }
        XCTAssertEqual(observed.haptics, 0)
        XCTAssertEqual(observed.disconnects, 0)
    }

    func testConcurrentControlSendAndReconnectDoesNotRaceFileDescriptors() throws {
        let server = try FakeServer()
        let channel = ControlChannel()
        let stopSending = OSAllocatedUnfairLock(initialState: false)
        let group = DispatchGroup()

        for _ in 0..<2 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                while !stopSending.withLock({ $0 }) {
                    channel.requestKeyframe(reason: KeyframeReason.frameLoss.rawValue)
                    channel.sendLatencyReport(LatencyReport())
                }
            }
        }

        for _ in 0..<40 {
            channel.connect(serverIP: "127.0.0.1", port: server.port)
            Thread.sleep(forTimeInterval: 0.001)
            channel.disconnect()
        }

        stopSending.withLock { $0 = true }
        group.wait()

        // Verify the channel still works cleanly on a fresh server after heavy connect/disconnect churn.
        let verifyServer = try FakeServer()
        channel.connect(serverIP: "127.0.0.1", port: verifyServer.port)
        channel.sendGoodbye()
        channel.disconnect()

        XCTAssertEqual(verifyServer.receive()?.bytes, [MessageType.serverDisconnect.rawValue])
    }

    func testTrackingSenderConcurrentSendAndReconnectDoesNotRaceFileDescriptors() throws {
        let server = try FakeServer()
        let sender = TrackingSender()
        let stopSending = OSAllocatedUnfairLock(initialState: false)
        let group = DispatchGroup()

        for _ in 0..<2 {
            group.enter()
            DispatchQueue.global(qos: .userInteractive).async {
                defer { group.leave() }
                var packet = TrackingPacket()
                packet.timestampNs = 42
                while !stopSending.withLock({ $0 }) {
                    sender.send(packet)
                }
            }
        }

        for _ in 0..<60 {
            sender.connect(serverIP: "127.0.0.1", port: server.port)
            Thread.sleep(forTimeInterval: 0.001)
            sender.disconnect()
        }

        stopSending.withLock { $0 = true }
        group.wait()

        // Verify TrackingSender still delivers packets cleanly on a fresh server after churn.
        let verifyServer = try FakeServer()
        sender.connect(serverIP: "127.0.0.1", port: verifyServer.port)
        var finalPacket = TrackingPacket()
        finalPacket.timestampNs = 987_654_321
        sender.send(finalPacket)
        sender.disconnect()

        let received = try XCTUnwrap(verifyServer.receive())
        XCTAssertEqual(received.bytes.count, MemoryLayout<TrackingPacket>.size)
        let decoded = received.bytes.withUnsafeBytes { $0.loadUnaligned(as: TrackingPacket.self) }
        XCTAssertEqual(decoded.timestampNs, 987_654_321)
    }
}
