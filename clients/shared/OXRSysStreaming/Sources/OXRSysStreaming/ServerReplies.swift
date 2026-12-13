// SPDX-License-Identifier: MPL-2.0

import Foundation

/// What the server's control replies said about the current connection. The server sends
/// StreamIdle and ConnectResult only to clients that advertise `ClientCapabilityFlags.controlReplies`.
public struct ServerReplies: Sendable, Equatable {
    /// A refused (busy) or failed (encoder) ClientConnect is retried this often.
    public static let connectRetryNs: Int64 = 3_000_000_000
    /// The server sends StreamIdle about every 250 ms; two intervals without one mean video resumed
    /// or the server went away.
    public static let streamIdleFreshNs: Int64 = 500_000_000

    /// The last StreamIdle or ConnectResult.
    public var lastReplyNs: Int64 = 0
    public var lastStreamIdleNs: Int64 = 0
    public var connectResult: ConnectResultCode?
    /// The session owner named by a busy result.
    public var ownerName = ""

    public init() {}

    public var isRefused: Bool {
        connectResult == .busy || connectResult == .encoderFailed
    }

    /// Records a StreamIdle or ConnectResult message. Returns false for any other message.
    public mutating func apply(_ bytes: UnsafeRawBufferPointer, nowNs: Int64) -> Bool {
        guard let type = bytes.first else { return false }
        if type == MessageType.streamIdle.rawValue, bytes.count >= MemoryLayout<StreamIdle>.size {
            lastReplyNs = nowNs
            lastStreamIdleNs = nowNs
            return true
        }
        guard type == MessageType.connectResult.rawValue,
              bytes.count >= MemoryLayout<ConnectResult>.size else { return false }
        var message = ConnectResult()
        withUnsafeMutableBytes(of: &message) { destination in
            destination.copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes.prefix(destination.count)))
        }
        lastReplyNs = nowNs
        connectResult = ConnectResultCode(rawValue: message.result)
        ownerName = connectResult == .busy ? message.ownerNameString : ""
        return true
    }

    /// The server answered within `windowNs`.
    public func answered(withinNs windowNs: Int64, nowNs: Int64) -> Bool {
        lastReplyNs != 0 && nowNs - lastReplyNs < windowNs
    }

    /// The server is connected but the OpenXR app submits no frames.
    public func isWaitingForApp(nowNs: Int64) -> Bool {
        lastStreamIdleNs != 0 && nowNs - lastStreamIdleNs < Self.streamIdleFreshNs
    }

    /// Until video arrives the client resends ClientConnect on every health tick while the server
    /// has not answered, every `connectRetryNs` after it refused, and not at all once it accepted.
    public func shouldResendClientConnect(lastSentNs: Int64, nowNs: Int64) -> Bool {
        switch connectResult {
        case nil:
            return true
        case .accepted:
            return false
        case .busy, .encoderFailed:
            return nowNs - lastSentNs >= Self.connectRetryNs
        }
    }

    /// Status text for what the replies say, or nil when they say nothing to show.
    public func statusText(serverName: String, nowNs: Int64) -> String? {
        if isWaitingForApp(nowNs: nowNs) {
            return "Waiting for the app on \(serverName)…"
        }
        switch connectResult {
        case .busy:
            return "\(serverName) is streaming to \(ownerName.isEmpty ? "another headset" : ownerName)"
        case .encoderFailed:
            return "\(serverName) could not start its video encoder. Retrying…"
        case .accepted, nil:
            return nil
        }
    }

    public func streamStatusText(serverName: String, nowNs: Int64, hasDecodedVideo: Bool,
                                 videoStalled: Bool, streamingStatus: String) -> String {
        if hasDecodedVideo && !videoStalled {
            return streamingStatus
        }
        return statusText(serverName: serverName, nowNs: nowNs) ??
            (hasDecodedVideo ? "Recovering video…" : "Waiting for video from \(serverName)…")
    }
}
