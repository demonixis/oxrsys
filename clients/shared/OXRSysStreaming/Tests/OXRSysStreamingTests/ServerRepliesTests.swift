// SPDX-License-Identifier: MPL-2.0

import XCTest
@testable import OXRSysStreaming

final class ServerRepliesTests: XCTestCase {
    private let second: Int64 = 1_000_000_000
    private let millisecond: Int64 = 1_000_000

    private func connectResultBytes(_ code: ConnectResultCode, owner: String = "") -> [UInt8] {
        var result = ConnectResult()
        result.result = code.rawValue
        withUnsafeMutableBytes(of: &result.ownerName) { name in
            name.copyBytes(from: Array(owner.utf8))
        }
        return withUnsafeBytes(of: result) { Array($0) }
    }

    private func apply(_ bytes: [UInt8], to replies: inout ServerReplies, nowNs: Int64) -> Bool {
        bytes.withUnsafeBytes { replies.apply($0, nowNs: nowNs) }
    }

    func testStreamIdleMeansWaitingForTheAppUntilItStops() {
        var replies = ServerReplies()
        XCTAssertTrue(apply(withUnsafeBytes(of: StreamIdle()) { Array($0) }, to: &replies, nowNs: 10 * second))
        XCTAssertEqual(replies.lastReplyNs, 10 * second)
        XCTAssertTrue(replies.isWaitingForApp(nowNs: 10 * second + 250 * millisecond))
        XCTAssertFalse(replies.isWaitingForApp(nowNs: 10 * second + ServerReplies.streamIdleFreshNs))
        XCTAssertTrue(replies.answered(withinNs: 2 * second, nowNs: 11 * second))
        XCTAssertFalse(replies.answered(withinNs: 2 * second, nowNs: 12 * second))
        XCTAssertEqual(replies.statusText(serverName: "Studio Mac", nowNs: 10 * second),
                       "Waiting for the app on Studio Mac…")
    }

    func testBusyReplyNamesTheOwnerAndBacksOffTheConnect() {
        var replies = ServerReplies()
        XCTAssertTrue(apply(connectResultBytes(.busy, owner: "Quest 3"), to: &replies, nowNs: 5 * second))
        XCTAssertTrue(replies.isRefused)
        XCTAssertEqual(replies.ownerName, "Quest 3")
        XCTAssertEqual(replies.statusText(serverName: "Studio Mac", nowNs: 5 * second),
                       "Studio Mac is streaming to Quest 3")
        XCTAssertFalse(replies.shouldResendClientConnect(lastSentNs: 5 * second, nowNs: 6 * second))
        XCTAssertTrue(replies.shouldResendClientConnect(lastSentNs: 5 * second,
                                                        nowNs: 5 * second + ServerReplies.connectRetryNs))
    }

    func testEncoderFailureIsShownAndRetried() {
        var replies = ServerReplies()
        XCTAssertTrue(apply(connectResultBytes(.encoderFailed, owner: "ignored"), to: &replies, nowNs: second))
        XCTAssertTrue(replies.isRefused)
        XCTAssertEqual(replies.ownerName, "")
        XCTAssertEqual(replies.statusText(serverName: "Studio Mac", nowNs: second),
                       "Studio Mac could not start its video encoder. Retrying…")
        XCTAssertTrue(replies.shouldResendClientConnect(lastSentNs: second,
                                                        nowNs: second + ServerReplies.connectRetryNs))
    }

    func testResendsUntilAnsweredAndStopsOnceAccepted() {
        var replies = ServerReplies()
        XCTAssertTrue(replies.shouldResendClientConnect(lastSentNs: second, nowNs: second))
        XCTAssertNil(replies.statusText(serverName: "Studio Mac", nowNs: second))

        XCTAssertTrue(apply(connectResultBytes(.busy, owner: "Quest 3"), to: &replies, nowNs: second))
        XCTAssertTrue(apply(connectResultBytes(.accepted), to: &replies, nowNs: 2 * second))
        XCTAssertFalse(replies.isRefused)
        XCTAssertFalse(replies.shouldResendClientConnect(lastSentNs: second, nowNs: 10 * second))
        XCTAssertNil(replies.statusText(serverName: "Studio Mac", nowNs: 2 * second))
    }

    func testIgnoresTruncatedAndUnrelatedMessages() {
        var replies = ServerReplies()
        let busy = connectResultBytes(.busy, owner: "Quest 3")
        XCTAssertFalse(apply(Array(busy.dropLast()), to: &replies, nowNs: second))
        XCTAssertFalse(apply([MessageType.streamIdle.rawValue], to: &replies, nowNs: second))
        XCTAssertFalse(apply([MessageType.serverDisconnect.rawValue], to: &replies, nowNs: second))
        XCTAssertFalse(apply([ControlType.haptics.rawValue, 0, 0, 0], to: &replies, nowNs: second))
        XCTAssertEqual(replies, ServerReplies())
    }

    func testStreamStatusDistinguishesStartupRecoveryAndLiveVideo() {
        var replies = ServerReplies()
        func status(hasDecodedVideo: Bool, videoStalled: Bool) -> String {
            replies.streamStatusText(serverName: "Studio Mac", nowNs: second,
                                     hasDecodedVideo: hasDecodedVideo, videoStalled: videoStalled,
                                     streamingStatus: "Streaming via Direct Wi-Fi")
        }

        XCTAssertEqual(status(hasDecodedVideo: false, videoStalled: false), "Waiting for video from Studio Mac…")
        XCTAssertEqual(status(hasDecodedVideo: true, videoStalled: true), "Recovering video…")
        XCTAssertEqual(status(hasDecodedVideo: true, videoStalled: false), "Streaming via Direct Wi-Fi")

        XCTAssertTrue(apply(connectResultBytes(.busy, owner: "Quest 3"), to: &replies, nowNs: second))
        XCTAssertEqual(status(hasDecodedVideo: false, videoStalled: false), "Studio Mac is streaming to Quest 3")
        XCTAssertEqual(status(hasDecodedVideo: true, videoStalled: false), "Streaming via Direct Wi-Fi")

        XCTAssertTrue(apply(withUnsafeBytes(of: StreamIdle()) { Array($0) }, to: &replies, nowNs: second))
        XCTAssertEqual(status(hasDecodedVideo: true, videoStalled: true), "Waiting for the app on Studio Mac…")
    }
}
