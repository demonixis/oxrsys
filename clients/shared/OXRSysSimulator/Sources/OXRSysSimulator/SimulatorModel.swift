// SPDX-License-Identifier: MPL-2.0

// SimulatorModel.swift — Unified cross-platform viewer model.

import CoreMedia
import CoreVideo
import Foundation
import Observation
import simd
import SwiftUI
import OXRSysStreaming

private final class KeyframeRecoveryState: @unchecked Sendable {
    private let lock = NSLock()
    private var consecutiveDecodeErrors = 0
    private var lastKeyframeRequestTime: UInt64 = 0

    func reset() {
        lock.lock()
        consecutiveDecodeErrors = 0
        lastKeyframeRequestTime = 0
        lock.unlock()
    }

    func noteDecodedFrame() {
        lock.lock()
        consecutiveDecodeErrors = 0
        lock.unlock()
    }

    func shouldRequestKeyframe(now: UInt64, threshold: Int, cooldownNs: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        consecutiveDecodeErrors += 1
        guard consecutiveDecodeErrors >= threshold else {
            return false
        }

        guard lastKeyframeRequestTime == 0 ||
                (now >= lastKeyframeRequestTime && now - lastKeyframeRequestTime > cooldownNs) else {
            return false
        }

        lastKeyframeRequestTime = now
        consecutiveDecodeErrors = 0
        return true
    }

    func shouldRequestKeyframeNow(now: UInt64, cooldownNs: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard lastKeyframeRequestTime == 0 ||
                (now >= lastKeyframeRequestTime && now - lastKeyframeRequestTime > cooldownNs) else {
            return false
        }

        lastKeyframeRequestTime = now
        return true
    }
}

@Observable
final class SimulatorModel {
    enum State {
        case disconnected
        case discovering
        case connecting
        case streaming
    }

    enum ViewerMode: String, CaseIterable, Identifiable {
        case simulator = "Simulator"
        case stereoView = "StereoView"

        var id: String { rawValue }

        var rendererMode: StereoDisplayMode {
            switch self {
            case .simulator:
                return .monoPreview
            case .stereoView:
                return .stereoView
            }
        }
    }

    struct StreamStats {
        var packetsReceived: UInt32 = 0
        var framesDelivered: UInt32 = 0
        var framesDropped: UInt32 = 0
        var totalFramesSeen: UInt32 = 0
        var decodeErrors: Int = 0
        var lossPercent: Double = 0
        var deliveryFps: Double = 0
    }

    var state: State = .disconnected
    var discoveredServer: DiscoveredServer?
    var statusText: String
    var framesDecoded: UInt64 = 0
    var isTracking: Bool = false
    var stats = StreamStats()
    var showStats: Bool = true
    var viewerMode: ViewerMode {
        didSet {
            renderer?.displayMode = viewerMode.rendererMode
            if state == .streaming {
                reconfigureTracking()
            }
        }
    }
    var ipdOffset: Float = 0 {
        didSet { renderer?.ipdOffset = ipdOffset }
    }
    var simulatorFovDegrees: Int = 100 {
        didSet { updateSimulatorProjection() }
    }

    private var statsTimer: Timer?
    private var lastStatsTime: Int64 = 0
    private var lastStatsFramesDelivered: UInt32 = 0

    let renderer: StereoRenderer?
    private let discovery = DiscoveryClient()
    private let videoReceiver = VideoReceiver()
    private let trackingSender = TrackingSender()
    private let controlChannel = ControlChannel()
    private let decoder = VideoDecoder()
    private let latencyReporter = LatencyReporter()
    let inputManager = SimulatorInputManager()

    private var trackingSource: DispatchSourceTimer?
    private var lastTrackingTimeNs: Int64 = 0

    private let keyframeRecoveryState = KeyframeRecoveryState()
    private var lastObservedDroppedFrames: UInt32 = 0
    private let keyframeErrorThreshold = 3
    private let keyframeRequestCooldownNs: UInt64 = 1_000_000_000

    #if os(iOS)
    private let arTracking = ARTrackingManager()
    #endif

    init() {
        let initialViewerMode: ViewerMode
        let initialStatusText: String
        #if os(iOS)
        initialViewerMode = .stereoView
        initialStatusText = "Tap Search to find the runtime"
        #else
        initialViewerMode = .simulator
        initialStatusText = "Click Search to find the runtime"
        #endif
        viewerMode = initialViewerMode
        statusText = initialStatusText

        guard let device = MTLCreateSystemDefaultDevice() else {
            renderer = nil
            statusText = "Metal not available"
            return
        }

        let renderer = StereoRenderer(device: device)
        renderer?.displayMode = initialViewerMode.rendererMode
        renderer?.ipdOffset = 0
        self.renderer = renderer
    }

    var refreshRate: Int {
        Int(discoveredServer?.refreshRate ?? 60)
    }

    var modeLabel: String {
        viewerMode.rawValue
    }

    var showsSimulationControls: Bool {
        viewerMode == .simulator
    }

    var canResetPose: Bool {
        #if os(iOS)
        return viewerMode == .stereoView
        #else
        return false
        #endif
    }

    var controlHint: String {
        #if os(macOS)
        return "ZQSD/WASD move, mouse look, right-click captures the cursor"
        #else
        switch viewerMode {
        case .simulator:
            return "Use the touch joysticks to move and look around"
        case .stereoView:
            return "Move the device to drive the stereo headset pose"
        }
        #endif
    }

    func availableViewerModes() -> [ViewerMode] {
        #if os(iOS)
        return ViewerMode.allCases
        #else
        return [.simulator]
        #endif
    }

    func startDiscovery() {
        guard state == .disconnected else { return }
        state = .discovering
        statusText = "Searching for server..."

        discovery.start { [weak self] server in
            Task { @MainActor [weak self] in
                guard let self, self.state == .discovering else { return }
                self.discoveredServer = server
                self.updateSimulatorProjection()
                self.statusText = "Found: \(server.name) (\(server.resolution) @ \(server.refreshRate)Hz)"
            }
        }
    }

    func connect() {
        guard let server = discoveredServer else { return }
        state = .connecting
        statusText = "Connecting to \(server.name)..."

        keyframeRecoveryState.reset()
        lastObservedDroppedFrames = 0
        let refreshRateHz = refreshRate
        let keyframeErrorThreshold = keyframeErrorThreshold
        let keyframeRequestCooldownNs = keyframeRequestCooldownNs

        decoder.configure { [weak self] pixelBuffer, presentationTime in
            guard let self else { return }
            self.keyframeRecoveryState.noteDecodedFrame()
            self.renderer?.submitFrame(pixelBuffer)
            self.latencyReporter.noteFrameDecoded(
                presentationTimeNs: Self.nanoseconds(from: presentationTime),
                decodeTimeNs: VideoReceiver.monotonicNs(),
                refreshRateHz: refreshRateHz,
                controlChannel: self.controlChannel
            )
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.framesDecoded += 1
            }
        }

        decoder.onDecodeError = { [weak self] in
            guard let self else { return }
            let now = UInt64(max(0, VideoReceiver.monotonicNs()))
            if self.keyframeRecoveryState.shouldRequestKeyframe(
                now: now,
                threshold: keyframeErrorThreshold,
                cooldownNs: keyframeRequestCooldownNs
            ) {
                self.controlChannel.requestKeyframe(
                    reason: KeyframeReason.decodeStall.rawValue
                )
                print("[Viewer] Requested keyframe after decode errors")
            }
        }

        videoReceiver.startReceivingEncoded(onNalUnit: { [weak self] frame in
            guard let self else { return }
            self.latencyReporter.noteFrameReceived(
                presentationTimeNs: frame.presentationTimeNs,
                receiveTimeNs: frame.receiveTimeNs
            )
            self.decoder.decode(
                nalData: frame.data,
                codec: frame.codec,
                presentationTimeNs: frame.presentationTimeNs
            )
        }, onNack: { [weak self] nack in
            self?.controlChannel.sendNack(nack)
        })

        Thread.sleep(forTimeInterval: 0.05)

        discovery.sendConnect(
            to: server,
            deviceName: "OXRSys Simulator",
            refreshRateHz: UInt32(refreshRate)
        )
        trackingSender.connect(serverIP: server.address)
        controlChannel.connect(serverIP: server.address)

        startStatsTimer()
        reconfigureTracking()

        state = .streaming
        statusText = "Streaming"
    }

    func disconnect() {
        stopTracking()
        stopStatsTimer()
        videoReceiver.stop()
        trackingSender.disconnect()
        controlChannel.sendGoodbye()
        controlChannel.disconnect()
        decoder.invalidate()
        discovery.stop()
        latencyReporter.reset()
        keyframeRecoveryState.reset()
        lastObservedDroppedFrames = 0

        state = .disconnected
        discoveredServer = nil
        updateSimulatorProjection()
        framesDecoded = 0
        isTracking = false
        statusText = {
            #if os(iOS)
            "Tap Search to find the runtime"
            #else
            "Click Search to find the runtime"
            #endif
        }()
    }

    func requestKeyframe() {
        controlChannel.requestKeyframe()
    }

    func resetPose() {
        #if os(iOS)
        guard viewerMode == .stereoView else { return }
        arTracking.resetPose()
        #endif
    }

    private func reconfigureTracking() {
        stopTracking()
        renderer?.displayMode = viewerMode.rendererMode

        switch viewerMode {
        case .simulator:
            startSimulatorTracking()
        case .stereoView:
            #if os(iOS)
            startDeviceTracking()
            #else
            startSimulatorTracking()
            #endif
        }
    }

    private func startSimulatorTracking() {
        updateSimulatorProjection()
        isTracking = true
        lastTrackingTimeNs = VideoReceiver.monotonicNs()

        let source = DispatchSource.makeTimerSource(
            flags: .strict,
            queue: DispatchQueue.global(qos: .userInteractive)
        )
        source.schedule(
            deadline: .now(),
            repeating: .nanoseconds(11_111_111),
            leeway: .microseconds(500)
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let now = VideoReceiver.monotonicNs()
            let dt = Float(now - self.lastTrackingTimeNs) / 1_000_000_000.0
            self.lastTrackingTimeNs = now
            self.inputManager.update(deltaTime: max(dt, 0.001))
            let packet = self.inputManager.buildTrackingPacket()
            self.trackingSender.send(packet)
        }
        source.resume()
        trackingSource = source
    }

    #if os(iOS)
    private func startDeviceTracking() {
        arTracking.onTrackingUpdate = { [weak self] snapshot in
            guard let self else { return }
            self.trackingSender.send(Self.makeTrackingPacket(from: snapshot))
            Task { @MainActor in
                self.isTracking = snapshot.isTracking
            }
        }
        arTracking.start()
    }

    nonisolated private static func makeTrackingPacket(from snapshot: TrackingSnapshot) -> TrackingPacket {
        var packet = TrackingPacket()
        packet.timestampNs = snapshot.timestampNs
        packet.headPosition = (snapshot.position.x, snapshot.position.y, snapshot.position.z)

        let orientation = snapshot.orientation
        packet.headOrientation = (
            orientation.imag.x,
            orientation.imag.y,
            orientation.imag.z,
            orientation.real
        )

        if let left = snapshot.leftHand {
            packet.trackingFlags |= TrackingFlagsValues.leftHandActive
            packet.leftControllerPos = (
                left.wristPosition.x,
                left.wristPosition.y,
                left.wristPosition.z
            )
            packet.leftControllerRot = (
                left.wristRotation.imag.x,
                left.wristRotation.imag.y,
                left.wristRotation.imag.z,
                left.wristRotation.real
            )
            for (index, joint) in left.joints.enumerated() {
                packet.leftHandJoints.setJoint(
                    index: index,
                    x: joint.x,
                    y: joint.y,
                    z: joint.z,
                    radius: 0.01
                )
            }
        }

        if let right = snapshot.rightHand {
            packet.trackingFlags |= TrackingFlagsValues.rightHandActive
            packet.rightControllerPos = (
                right.wristPosition.x,
                right.wristPosition.y,
                right.wristPosition.z
            )
            packet.rightControllerRot = (
                right.wristRotation.imag.x,
                right.wristRotation.imag.y,
                right.wristRotation.imag.z,
                right.wristRotation.real
            )
            for (index, joint) in right.joints.enumerated() {
                packet.rightHandJoints.setJoint(
                    index: index,
                    x: joint.x,
                    y: joint.y,
                    z: joint.z,
                    radius: 0.01
                )
            }
        }

        return packet
    }
    #endif

    private func stopTracking() {
        trackingSource?.cancel()
        trackingSource = nil
        #if os(iOS)
        arTracking.stop()
        #endif
        isTracking = false
    }

    private func updateSimulatorProjection() {
        inputManager.setProjection(
            verticalFovDegrees: Float(simulatorFovDegrees),
            eyeAspect: simulatorPerEyeAspect()
        )
    }

    private func simulatorPerEyeAspect() -> Float {
        guard let announce = discoveredServer?.announce else {
            return 1
        }
        if announce.renderWidth > 0, announce.renderHeight > 0 {
            return max(0.1, Float(announce.renderWidth) * 0.5 / Float(announce.renderHeight))
        }
        if announce.encodedWidth > 0, announce.encodedHeight > 0 {
            return max(0.1, Float(announce.encodedWidth) * 0.5 / Float(announce.encodedHeight))
        }
        return 1
    }

    nonisolated private static func nanoseconds(from time: CMTime) -> Int64 {
        guard time.isValid else { return 0 }
        return CMTimeConvertScale(time, timescale: 1_000_000_000, method: .default).value
    }

    private func startStatsTimer() {
        lastStatsTime = VideoReceiver.monotonicNs()
        lastStatsFramesDelivered = 0
        statsTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateStats()
            }
        }
    }

    private func stopStatsTimer() {
        statsTimer?.invalidate()
        statsTimer = nil
    }

    @MainActor
    private func updateStats() {
        let now = VideoReceiver.monotonicNs()
        let dtSec = Double(now - lastStatsTime) / 1_000_000_000.0
        guard dtSec > 0 else { return }

        let delivered = videoReceiver.framesDelivered
        let deltaDelivered = delivered - lastStatsFramesDelivered

        stats.packetsReceived = videoReceiver.packetsReceived
        stats.framesDelivered = delivered
        stats.framesDropped = videoReceiver.framesDropped
        stats.totalFramesSeen = videoReceiver.totalFramesSeen
        stats.decodeErrors = decoder.totalDecodeErrors
        stats.deliveryFps = Double(deltaDelivered) / dtSec

        if stats.totalFramesSeen > 0 {
            stats.lossPercent = Double(stats.framesDropped) / Double(stats.totalFramesSeen) * 100.0
        }

        lastStatsTime = now
        lastStatsFramesDelivered = delivered

        let currentDropped = videoReceiver.framesDropped
        if currentDropped > lastObservedDroppedFrames {
            let nowMono = UInt64(max(0, now))
            if keyframeRecoveryState.shouldRequestKeyframeNow(
                now: nowMono,
                cooldownNs: keyframeRequestCooldownNs
            ) {
                controlChannel.requestKeyframe(
                    reason: KeyframeReason.frameLoss.rawValue,
                    detail: UInt32(currentDropped - lastObservedDroppedFrames)
                )
            }
        }
        lastObservedDroppedFrames = currentDropped

        let lastPacket = videoReceiver.lastPacketReceivedTimeNs
        if lastPacket > 0 && framesDecoded > 0 {
            let stallMs = Double(now - lastPacket) / 1_000_000.0
            if stallMs > 2000.0 {
                let nowMono = UInt64(max(0, now))
                if keyframeRecoveryState.shouldRequestKeyframeNow(
                    now: nowMono,
                    cooldownNs: keyframeRequestCooldownNs
                ) {
                    controlChannel.requestKeyframe(
                        reason: KeyframeReason.decodeStall.rawValue,
                        detail: UInt32(stallMs)
                    )
                }
            }
        }
    }
}
