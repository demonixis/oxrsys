// SPDX-License-Identifier: MPL-2.0

import Foundation

public final class LatencyReporter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "oxr.latency.reporter", qos: .userInitiated)
    private var receiveTimesByPresentationNs: [Int64: Int64] = [:]
    private var receiveToDecodeSamplesMs: [Double] = []
    private var totalClientSamplesMs: [Double] = []
    private var displayedFrameAgeSamplesMs: [Double] = []
    private var reprojectedFrames: UInt32 = 0
    private var staleFrameReuses: UInt32 = 0
    private var renderPoseFallbacks: UInt32 = 0
    private var reprojectionMode: ClientReprojectionMode = .off
    private var lastReportTimeNs: Int64 = 0
    // Measured decode-to-photon time (EMA), fed by the renderer when it first draws each frame.
    // 0 = no measurement yet; the report then falls back to a one-refresh compositor budget.
    private var measuredDisplayLatencyMs: Double = 0
    private var lastDecodeLatencyMs: Double = 0
    private var lastRefreshRateHz: Int = 90

    public init() {}

    public func setReprojectionMode(_ mode: ClientReprojectionMode) {
        queue.async { [self] in
            reprojectionMode = mode
        }
    }

    /// Record presentation telemetry for a displayed frame (fresh or reused). For freshly
    /// displayed frames under 200 ms, updates the measured decode-to-photon EMA so the server's
    /// pose prediction horizon covers the real client display path. For all presented frames
    /// (including stale/stalled reuses), records displayed frame age and reprojection/fallback
    /// counters, and flushes periodic reports even when decoding has stalled.
    public func noteFrameDisplayed(
        displayLatencyMs: Double,
        isReusedFrame: Bool = false,
        reprojected: Bool = false,
        usedRenderPoseFallback: Bool = false,
        reprojectionMode: ClientReprojectionMode? = nil,
        nowNs: Int64? = nil,
        controlChannel: ControlChannel? = nil
    ) {
        queue.async { [self] in
            if let reprojectionMode {
                self.reprojectionMode = reprojectionMode
            }
            if !isReusedFrame, displayLatencyMs.isFinite, displayLatencyMs > 0, displayLatencyMs < 200 {
                measuredDisplayLatencyMs = measuredDisplayLatencyMs == 0
                    ? displayLatencyMs
                    : measuredDisplayLatencyMs * 0.9 + displayLatencyMs * 0.1
            }
            if displayLatencyMs.isFinite, displayLatencyMs >= 0, displayLatencyMs < 60_000 {
                if displayedFrameAgeSamplesMs.count >= 600 {
                    displayedFrameAgeSamplesMs.removeFirst()
                }
                displayedFrameAgeSamplesMs.append(displayLatencyMs)
            }
            if isReusedFrame {
                staleFrameReuses &+= 1
            }
            if reprojected {
                reprojectedFrames &+= 1
            }
            if usedRenderPoseFallback {
                renderPoseFallbacks &+= 1
            }
            if let nowNs, let controlChannel {
                maybeFlushReportLocked(
                    nowNs: nowNs,
                    refreshRateHz: lastRefreshRateHz,
                    controlChannel: controlChannel
                )
            }
        }
    }

    public func noteFrameReceived(presentationTimeNs: Int64, receiveTimeNs: Int64) {
        guard presentationTimeNs != 0 else { return }

        queue.async { [self] in
            receiveTimesByPresentationNs[presentationTimeNs] = receiveTimeNs

            if receiveTimesByPresentationNs.count > 24,
               let oldestPresentationTimeNs = receiveTimesByPresentationNs.keys.min() {
                receiveTimesByPresentationNs.removeValue(forKey: oldestPresentationTimeNs)
            }
        }
    }

    public func noteFrameDecoded(
        presentationTimeNs: Int64,
        decodeTimeNs: Int64,
        refreshRateHz: Int,
        controlChannel: ControlChannel
    ) {
        guard presentationTimeNs != 0 else { return }

        queue.async { [self] in
            guard let receiveTimeNs = receiveTimesByPresentationNs.removeValue(forKey: presentationTimeNs),
                  decodeTimeNs >= receiveTimeNs else {
                return
            }

            let effectiveRefreshRateHz = max(refreshRateHz, 1)
            lastRefreshRateHz = effectiveRefreshRateHz
            let receiveToDecodeMs = Double(decodeTimeNs - receiveTimeNs) / 1_000_000.0
            let compositorBudgetMs = 1_000.0 / Double(effectiveRefreshRateHz)
            // Prefer the measured decode-to-photon time over the one-refresh guess: it includes
            // the pickup wait, the in-flight buffer queue, and the compositor present pipeline.
            let displayMs = measuredDisplayLatencyMs > 0 ? measuredDisplayLatencyMs : compositorBudgetMs

            receiveToDecodeSamplesMs.append(receiveToDecodeMs)
            totalClientSamplesMs.append(receiveToDecodeMs + displayMs)

            maybeFlushReportLocked(
                nowNs: decodeTimeNs,
                refreshRateHz: effectiveRefreshRateHz,
                controlChannel: controlChannel
            )
        }
    }

    public func reset() {
        queue.async { [self] in
            receiveTimesByPresentationNs.removeAll(keepingCapacity: false)
            receiveToDecodeSamplesMs.removeAll(keepingCapacity: false)
            totalClientSamplesMs.removeAll(keepingCapacity: false)
            displayedFrameAgeSamplesMs.removeAll(keepingCapacity: false)
            reprojectedFrames = 0
            staleFrameReuses = 0
            renderPoseFallbacks = 0
            reprojectionMode = .off
            lastReportTimeNs = 0
            measuredDisplayLatencyMs = 0
            lastDecodeLatencyMs = 0
            lastRefreshRateHz = 90
        }
    }

    private func maybeFlushReportLocked(
        nowNs: Int64,
        refreshRateHz: Int,
        controlChannel: ControlChannel
    ) {
        if lastReportTimeNs == 0 {
            lastReportTimeNs = nowNs
            return
        }

        if nowNs - lastReportTimeNs < 1_000_000_000 {
            return
        }

        let hasTimingSamples = !receiveToDecodeSamplesMs.isEmpty && !totalClientSamplesMs.isEmpty
        let hasPresentationTelemetry = !displayedFrameAgeSamplesMs.isEmpty ||
            reprojectedFrames > 0 ||
            staleFrameReuses > 0 ||
            renderPoseFallbacks > 0
        guard hasTimingSamples || hasPresentationTelemetry else {
            lastReportTimeNs = nowNs
            return
        }

        let compositorBudgetMs = 1_000.0 / Double(max(refreshRateHz, 1))
        let displayMs = measuredDisplayLatencyMs > 0 ? measuredDisplayLatencyMs : compositorBudgetMs
        let decodeMs: Double
        let totalMs: Double
        if hasTimingSamples {
            decodeMs = Self.average(receiveToDecodeSamplesMs)
            totalMs = Self.average(totalClientSamplesMs)
            lastDecodeLatencyMs = decodeMs
        } else {
            // During a decode stall, keep reporting the last known pipeline decode latency so
            // pose prediction does not collapse to zero while displayedFrameAgeMs and
            // staleFrameReuses signal congestion to server ABR.
            decodeMs = lastDecodeLatencyMs
            totalMs = lastDecodeLatencyMs + displayMs
        }

        let frameAgeMs = displayedFrameAgeSamplesMs.isEmpty
            ? measuredDisplayLatencyMs
            : Self.average(displayedFrameAgeSamplesMs)

        var report = LatencyReport()
        report.receiveToDecoderSubmitMs = 0
        report.decodeLatencyMs = Float(decodeMs)
        report.compositorLatencyMs = Float(displayMs)
        report.displayedFrameAgeMs = Float(frameAgeMs)
        report.totalClientLatencyMs = Float(totalMs)
        report.reprojectedFrames = reprojectedFrames
        report.staleFrameReuses = staleFrameReuses
        report.renderPoseFallbacks = renderPoseFallbacks
        report.reprojectionMode = reprojectionMode.rawValue
        controlChannel.sendLatencyReport(report)

        receiveToDecodeSamplesMs.removeAll(keepingCapacity: true)
        totalClientSamplesMs.removeAll(keepingCapacity: true)
        displayedFrameAgeSamplesMs.removeAll(keepingCapacity: true)
        reprojectedFrames = 0
        staleFrameReuses = 0
        renderPoseFallbacks = 0
        lastReportTimeNs = nowNs
    }

    private static func average(_ values: [Double]) -> Double {
        values.reduce(0, +) / Double(values.count)
    }
}
