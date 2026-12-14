// SPDX-License-Identifier: MPL-2.0

import Foundation
import XCTest
@testable import OXRSysStreaming

final class LatencyReporterTests: XCTestCase {
    private final class LoopbackReceiver {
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

        func receiveLatencyReport() -> LatencyReport? {
            var buffer = [UInt8](repeating: 0, count: 256)
            let count = recv(fd, &buffer, buffer.count, 0)
            guard count == MemoryLayout<LatencyReport>.size,
                  buffer[0] == ControlType.latencyReport.rawValue else { return nil }
            return buffer.withUnsafeBytes { $0.loadUnaligned(as: LatencyReport.self) }
        }
    }

    func testReportsReprojectionStaleReusesFallbacksAndResetsCounters() throws {
        let receiver = try LoopbackReceiver()
        let channel = ControlChannel()
        channel.connect(serverIP: "127.0.0.1", port: receiver.port)
        defer { channel.disconnect() }

        let reporter = LatencyReporter()
        reporter.setReprojectionMode(.poseWarp)

        let second: Int64 = 1_000_000_000
        let ms: Int64 = 1_000_000

        // Seed the report window at t = 1s.
        reporter.noteFrameReceived(presentationTimeNs: 1, receiveTimeNs: second)
        reporter.noteFrameDecoded(
            presentationTimeNs: 1,
            decodeTimeNs: second + 4 * ms,
            refreshRateHz: 90,
            controlChannel: channel
        )

        // Fresh frame with exact pose, fresh frame with fallback pose, and two reused frames
        // (one reprojected, one not reprojected).
        reporter.noteFrameDisplayed(
            displayLatencyMs: 12.0,
            isReusedFrame: false,
            reprojected: false,
            usedRenderPoseFallback: false,
            nowNs: second + 16 * ms,
            controlChannel: channel
        )
        reporter.noteFrameDisplayed(
            displayLatencyMs: 16.0,
            isReusedFrame: false,
            reprojected: false,
            usedRenderPoseFallback: true,
            nowNs: second + 30 * ms,
            controlChannel: channel
        )
        reporter.noteFrameDisplayed(
            displayLatencyMs: 28.0,
            isReusedFrame: true,
            reprojected: true,
            usedRenderPoseFallback: false,
            nowNs: second + 42 * ms,
            controlChannel: channel
        )
        reporter.noteFrameDisplayed(
            displayLatencyMs: 40.0,
            isReusedFrame: true,
            reprojected: false,
            usedRenderPoseFallback: false,
            nowNs: second + 54 * ms,
            controlChannel: channel
        )

        // Trigger the 1-second report flush at t = 2.01s.
        reporter.noteFrameReceived(presentationTimeNs: 2, receiveTimeNs: 2 * second + 10 * ms)
        reporter.noteFrameDecoded(
            presentationTimeNs: 2,
            decodeTimeNs: 2 * second + 16 * ms,
            refreshRateHz: 90,
            controlChannel: channel
        )

        let first = try XCTUnwrap(receiver.receiveLatencyReport())
        XCTAssertEqual(first.reprojectedFrames, 1)
        XCTAssertEqual(first.staleFrameReuses, 2)
        XCTAssertEqual(first.renderPoseFallbacks, 1)
        XCTAssertEqual(first.reprojectionMode, ClientReprojectionMode.poseWarp.rawValue)
        XCTAssertEqual(first.displayedFrameAgeMs, 24.0, accuracy: 0.01)
        XCTAssertEqual(first.decodeLatencyMs, 5.0, accuracy: 0.01)
        XCTAssertGreaterThan(first.compositorLatencyMs, 10.0)
        XCTAssertLessThan(first.compositorLatencyMs, 20.0)

        // Next clean window must reset all delta counters to zero while keeping the active mode.
        reporter.noteFrameDisplayed(
            displayLatencyMs: 11.0,
            isReusedFrame: false,
            reprojected: false,
            usedRenderPoseFallback: false,
            nowNs: 3 * second + 20 * ms,
            controlChannel: channel
        )
        let secondReport = try XCTUnwrap(receiver.receiveLatencyReport())
        XCTAssertEqual(secondReport.reprojectedFrames, 0)
        XCTAssertEqual(secondReport.staleFrameReuses, 0)
        XCTAssertEqual(secondReport.renderPoseFallbacks, 0)
        XCTAssertEqual(secondReport.reprojectionMode, ClientReprojectionMode.poseWarp.rawValue)
        XCTAssertEqual(secondReport.displayedFrameAgeMs, 11.0, accuracy: 0.01)
    }

    func testStallWindowReportsGrowingFrameAgeWithoutNewDecodedFrames() throws {
        let receiver = try LoopbackReceiver()
        let channel = ControlChannel()
        channel.connect(serverIP: "127.0.0.1", port: receiver.port)
        defer { channel.disconnect() }

        let reporter = LatencyReporter()
        reporter.setReprojectionMode(.poseWarp)

        let second: Int64 = 1_000_000_000
        let ms: Int64 = 1_000_000

        // Initial healthy frame establishes baseline decode + display latency.
        reporter.noteFrameReceived(presentationTimeNs: 10, receiveTimeNs: second)
        reporter.noteFrameDecoded(
            presentationTimeNs: 10,
            decodeTimeNs: second + 5 * ms,
            refreshRateHz: 90,
            controlChannel: channel
        )
        reporter.noteFrameDisplayed(
            displayLatencyMs: 12.0,
            isReusedFrame: false,
            reprojected: false,
            usedRenderPoseFallback: false,
            nowNs: second + 17 * ms,
            controlChannel: channel
        )

        // Complete decode stall for >1s: no noteFrameDecoded calls arrive, only reused frames
        // with growing stall ages.
        reporter.noteFrameDisplayed(
            displayLatencyMs: 250.0,
            isReusedFrame: true,
            reprojected: true,
            nowNs: second + 250 * ms,
            controlChannel: channel
        )
        reporter.noteFrameDisplayed(
            displayLatencyMs: 650.0,
            isReusedFrame: true,
            reprojected: true,
            nowNs: second + 650 * ms,
            controlChannel: channel
        )
        reporter.noteFrameDisplayed(
            displayLatencyMs: 1_050.0,
            isReusedFrame: true,
            reprojected: true,
            nowNs: 2 * second + 50 * ms,
            controlChannel: channel
        )

        let stallReport = try XCTUnwrap(receiver.receiveLatencyReport())
        XCTAssertEqual(stallReport.staleFrameReuses, 3)
        XCTAssertEqual(stallReport.reprojectedFrames, 3)
        XCTAssertEqual(stallReport.renderPoseFallbacks, 0)
        XCTAssertEqual(stallReport.reprojectionMode, ClientReprojectionMode.poseWarp.rawValue)
        XCTAssertEqual(stallReport.displayedFrameAgeMs, (12.0 + 250.0 + 650.0 + 1_050.0) / 4.0, accuracy: 0.1)
        // Compositor EMA stays at the fresh-frame baseline rather than being corrupted by stall age.
        XCTAssertEqual(stallReport.compositorLatencyMs, 12.0, accuracy: 0.01)

        // A second pure-stall window (zero decode samples in the window) still flushes stall age.
        reporter.noteFrameDisplayed(
            displayLatencyMs: 1_600.0,
            isReusedFrame: true,
            reprojected: true,
            nowNs: 2 * second + 600 * ms,
            controlChannel: channel
        )
        reporter.noteFrameDisplayed(
            displayLatencyMs: 2_100.0,
            isReusedFrame: true,
            reprojected: true,
            nowNs: 3 * second + 100 * ms,
            controlChannel: channel
        )

        let secondStall = try XCTUnwrap(receiver.receiveLatencyReport())
        XCTAssertEqual(secondStall.staleFrameReuses, 2)
        XCTAssertEqual(secondStall.reprojectedFrames, 2)
        XCTAssertEqual(secondStall.displayedFrameAgeMs, 1_850.0, accuracy: 0.1)
        XCTAssertEqual(secondStall.compositorLatencyMs, 12.0, accuracy: 0.01)
        XCTAssertEqual(secondStall.decodeLatencyMs, 5.0, accuracy: 0.01)
    }

    func testDefaultArgumentsPreserveLegacySimulatorCallSitesAndResetClearsState() throws {
        let receiver = try LoopbackReceiver()
        let channel = ControlChannel()
        channel.connect(serverIP: "127.0.0.1", port: receiver.port)
        defer { channel.disconnect() }

        let reporter = LatencyReporter()
        reporter.setReprojectionMode(.pose)
        reporter.noteFrameDisplayed(displayLatencyMs: 14.0)
        reporter.reset()

        let second: Int64 = 1_000_000_000
        let ms: Int64 = 1_000_000

        reporter.noteFrameReceived(presentationTimeNs: 1, receiveTimeNs: second)
        reporter.noteFrameDecoded(
            presentationTimeNs: 1,
            decodeTimeNs: second + 3 * ms,
            refreshRateHz: 60,
            controlChannel: channel
        )
        reporter.noteFrameReceived(presentationTimeNs: 2, receiveTimeNs: 2 * second + 5 * ms)
        reporter.noteFrameDecoded(
            presentationTimeNs: 2,
            decodeTimeNs: 2 * second + 8 * ms,
            refreshRateHz: 60,
            controlChannel: channel
        )

        let report = try XCTUnwrap(receiver.receiveLatencyReport())
        XCTAssertEqual(report.reprojectionMode, ClientReprojectionMode.off.rawValue)
        XCTAssertEqual(report.reprojectedFrames, 0)
        XCTAssertEqual(report.staleFrameReuses, 0)
        XCTAssertEqual(report.renderPoseFallbacks, 0)
        XCTAssertEqual(report.displayedFrameAgeMs, 0.0, accuracy: 0.01)
        XCTAssertEqual(report.decodeLatencyMs, 3.0, accuracy: 0.01)
        XCTAssertEqual(report.compositorLatencyMs, 1000.0 / 60.0, accuracy: 0.01)
    }
}
