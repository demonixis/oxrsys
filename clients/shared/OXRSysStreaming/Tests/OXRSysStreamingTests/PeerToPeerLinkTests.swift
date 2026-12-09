// SPDX-License-Identifier: MPL-2.0

import Foundation
import Network
import os
import XCTest
@testable import OXRSysStreaming

final class PeerToPeerLinkTests: XCTestCase {
    func testDirectRouteRequiresOnlyPeerToPeerInterfaces() {
        XCTAssertEqual(PeerToPeerLink.directInterfaceName(in: ["awdl0"]), "awdl0")
        XCTAssertEqual(PeerToPeerLink.directInterfaceName(in: ["llw0", "awdl0"]), "llw0")
        XCTAssertNil(PeerToPeerLink.directInterfaceName(in: ["awdl0", "en0"]))
        XCTAssertNil(PeerToPeerLink.directInterfaceName(in: ["en5"]))
        XCTAssertNil(PeerToPeerLink.directInterfaceName(in: []))
        XCTAssertEqual(PeerToPeerLink.directInterfaceName(in: ["awdl0", "en0"], endpoint: "awdl0"), "awdl0")
        XCTAssertEqual(PeerToPeerLink.directInterfaceName(in: ["awdl0", "en0"], required: "awdl0"), "awdl0")
        XCTAssertNil(PeerToPeerLink.directInterfaceName(in: ["awdl0"], endpoint: "en0"))
        XCTAssertNil(PeerToPeerLink.directInterfaceName(in: ["awdl0"], required: "awdl0", endpoint: "en0"))
    }

    func testFallbackUsesTheRuntimesIPv4Address() {
        func address(_ host: NWEndpoint.Host) -> String? {
            PeerToPeerLink.localIPv4Address(for: .hostPort(host: host, port: 9946))
        }
        XCTAssertEqual(address("192.168.1.42"), "192.168.1.42")
        XCTAssertNil(address("127.0.0.1"))
        XCTAssertNil(address("0.0.0.0"))
        XCTAssertNil(address("255.255.255.255"))
        XCTAssertNil(address("fe80::1234"))
    }

    func testFrameTagsTheUnmodifiedDatagram() {
        let datagram: [UInt8] = [0x04]
        let framed = datagram.withUnsafeBytes { PeerToPeerFraming.frame(.control, $0) }
        XCTAssertEqual(Array(framed), [0x03, 0x04])

        let tracking: [UInt8] = [9, 8, 7]
        XCTAssertEqual(Array(tracking.withUnsafeBytes { PeerToPeerFraming.frame(.tracking, $0) }), [0x02, 9, 8, 7])
    }

    func testUnframeReturnsChannelAndDatagram() {
        let unframed = PeerToPeerFraming.unframe(Data([0x01, 0xAA, 0xBB]))
        XCTAssertEqual(unframed?.channel, .video)
        XCTAssertEqual(unframed.map { Array($0.datagram) }, [0xAA, 0xBB])
    }

    func testUnframeRejectsUnknownTagsAndEmptyDatagrams() {
        XCTAssertNil(PeerToPeerFraming.unframe(Data()))
        XCTAssertNil(PeerToPeerFraming.unframe(Data([0x03])))
        XCTAssertNil(PeerToPeerFraming.unframe(Data([0x00, 0x01])))
        XCTAssertNil(PeerToPeerFraming.unframe(Data([0x04, 0x01])))
    }

    /// Exercises the loopback relay with real sockets: control goes out tagged and its reply
    /// returns to the sender, tracking goes out tagged, and video reaches the video port.
    func testRelayForwardsLoopbackChannels() throws {
        let video = try LoopbackSocket()
        let client = try LoopbackSocket()
        let controlPort = try LoopbackSocket.unusedPort()
        let trackingPort = try LoopbackSocket.unusedPort()

        let queue = DispatchQueue(label: "test.p2p")
        let sent = OSAllocatedUnfairLock(initialState: [Data]())
        let relay = PeerToPeerRelay(queue: queue, videoPort: video.port, trackingPort: trackingPort,
                                    controlPort: controlPort) { framed in
            sent.withLock { $0.append(framed) }
        }
        XCTAssertTrue(queue.sync { relay.start() })
        defer { queue.sync { relay.stop() } }

        // A reply before any control datagram has nowhere to go.
        queue.sync { relay.deliver(Data([0x03, 0x05])) }

        client.send([0x04], toPort: controlPort)
        client.send([0x10, 0x11], toPort: trackingPort)
        let deadline = Date().addingTimeInterval(2)
        while sent.withLock({ $0.count }) < 2, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertEqual(Set(sent.withLock { $0 }), [Data([0x03, 0x04]), Data([0x02, 0x10, 0x11])])

        queue.sync {
            relay.deliver(Data([0x03, 0x05, 0x06]))
            relay.deliver(Data([0x01, 0x20, 0x21, 0x22]))
            relay.deliver(Data([0x02, 0x30]))
        }

        let reply = try XCTUnwrap(client.receive())
        XCTAssertEqual(reply.bytes, [0x05, 0x06])
        XCTAssertEqual(UInt16(bigEndian: reply.sender.sin_port), controlPort)
        XCTAssertEqual(reply.sender.sin_addr.s_addr, inet_addr("127.0.0.1"))
        XCTAssertEqual(try XCTUnwrap(video.receive()).bytes, [0x20, 0x21, 0x22])

        var expected = PeerToPeerCounters()
        expected.controlOut = .init(packets: 1, bytes: 1)
        expected.trackingOut = .init(packets: 1, bytes: 2)
        expected.controlIn = .init(packets: 1, bytes: 2)
        expected.videoIn = .init(packets: 1, bytes: 3)
        expected.rejectedIn = 2
        XCTAssertEqual(queue.sync { relay.takeCounters() }, expected)
        XCTAssertEqual(queue.sync { relay.takeCounters() }, PeerToPeerCounters())
    }

    func testRelayStopForwardsQueuedControlDatagrams() throws {
        let client = try LoopbackSocket()
        let controlPort = try LoopbackSocket.unusedPort()
        let trackingPort = try LoopbackSocket.unusedPort()
        let queue = DispatchQueue(label: "test.p2p.stop")
        let sent = OSAllocatedUnfairLock(initialState: [Data]())
        let relay = PeerToPeerRelay(queue: queue, videoPort: 9, trackingPort: trackingPort,
                                    controlPort: controlPort) { framed in
            sent.withLock { $0.append(framed) }
        }

        // Send while the queue is busy, so only stop() can forward the goodbye.
        queue.sync {
            XCTAssertTrue(relay.start())
            client.send([0x05], toPort: controlPort)
            Thread.sleep(forTimeInterval: 0.05)
            relay.stop()
        }
        XCTAssertEqual(sent.withLock { $0 }, [Data([0x03, 0x05])])
    }
}

/// A loopback UDP socket on an ephemeral port.
private final class LoopbackSocket {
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

    /// A loopback port nothing is bound to right now.
    static func unusedPort() throws -> UInt16 {
        try LoopbackSocket().port
    }

    func send(_ bytes: [UInt8], toPort port: UInt16) {
        var target = sockaddr_in()
        target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = port.bigEndian
        target.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = bytes.withUnsafeBytes { raw in
            withUnsafePointer(to: &target) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(fd, raw.baseAddress, raw.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    func receive() -> (bytes: [UInt8], sender: sockaddr_in)? {
        var buffer = [UInt8](repeating: 0, count: 2048)
        var sender = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let received = withUnsafeMutablePointer(to: &sender) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                recvfrom(fd, &buffer, buffer.count, 0, sa, &length)
            }
        }
        guard received > 0 else { return nil }
        return (Array(buffer.prefix(received)), sender)
    }
}
