// SPDX-License-Identifier: MPL-2.0

import Darwin
import XCTest
@testable import OXRSysStreaming

final class VideoReceiverTests: XCTestCase {
    func testReconnectStartsWithFreshVideoCounters() throws {
        let sender = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        XCTAssertGreaterThanOrEqual(sender, 0)
        guard sender >= 0 else { return }
        defer { close(sender) }

        let receiver = VideoReceiver(port: 0)
        defer { receiver.stop() }

        func receivePose(timestamp: Int64) throws {
            let received = expectation(description: "pose from this stream")
            let port = try XCTUnwrap(receiver.startReceivingEncoded(onNalUnit: { _ in }, onRenderPose: { time, _, _ in
                if time == timestamp { received.fulfill() }
            }))
            XCTAssertEqual(receiver.packetsReceived, 0)
            XCTAssertEqual(receiver.lastPacketReceivedTimeNs, 0)

            var header = VideoPacketHeader()
            header.flags = VideoFlags.renderPose
            header.presentationTimeNs = timestamp
            header.payloadSize = 7 * UInt16(MemoryLayout<Float>.size)
            let packet = withUnsafeBytes(of: header) { Array($0) } + [UInt8](repeating: 0, count: Int(header.payloadSize))
            var target = sockaddr_in()
            target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            target.sin_family = sa_family_t(AF_INET)
            target.sin_port = port.bigEndian
            target.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
            let sent = withUnsafePointer(to: &target) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                    sendto(sender, packet, packet.count, 0, address, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            XCTAssertEqual(sent, packet.count)
            wait(for: [received], timeout: 2)
            XCTAssertGreaterThan(receiver.packetsReceived, 0)
            XCTAssertGreaterThan(receiver.lastPacketReceivedTimeNs, 0)
        }

        try receivePose(timestamp: 100)
        receiver.stop()
        try receivePose(timestamp: 200)
    }

    func testRapidStopAndRestartOnSamePortReceivesPacketsCleanly() throws {
        let probe = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        XCTAssertGreaterThanOrEqual(probe, 0)
        guard probe >= 0 else { return }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = INADDR_ANY
        addr.sin_port = 0
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(probe, sa, len) == 0 && getsockname(probe, sa, &len) == 0
            }
        }
        close(probe)
        guard bound else { throw XCTSkip("Unable to reserve a test UDP port") }
        let fixedPort = UInt16(bigEndian: addr.sin_port)

        let sender = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        XCTAssertGreaterThanOrEqual(sender, 0)
        guard sender >= 0 else { return }
        defer { close(sender) }

        let receiver = VideoReceiver(port: fixedPort)
        defer { receiver.stop() }

        for cycle in 1...3 {
            let expectedTimestamp = Int64(cycle * 1000)
            let received = expectation(description: "pose on restart cycle \(cycle)")
            let boundPort = try XCTUnwrap(receiver.startReceivingEncoded(onNalUnit: { _ in }, onRenderPose: { time, _, _ in
                if time == expectedTimestamp { received.fulfill() }
            }))
            XCTAssertEqual(boundPort, fixedPort)

            var header = VideoPacketHeader()
            header.flags = VideoFlags.renderPose
            header.presentationTimeNs = expectedTimestamp
            header.payloadSize = 7 * UInt16(MemoryLayout<Float>.size)
            let packet = withUnsafeBytes(of: header) { Array($0) } + [UInt8](repeating: 0, count: Int(header.payloadSize))
            var target = sockaddr_in()
            target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            target.sin_family = sa_family_t(AF_INET)
            target.sin_port = fixedPort.bigEndian
            target.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
            let sent = withUnsafePointer(to: &target) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                    sendto(sender, packet, packet.count, 0, address, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            XCTAssertEqual(sent, packet.count)
            wait(for: [received], timeout: 2)
            receiver.stop()
        }
    }
}
