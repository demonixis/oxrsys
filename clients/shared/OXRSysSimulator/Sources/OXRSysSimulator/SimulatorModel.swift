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
    static let directServerHostPreferenceKey = "simulatorDirectServerHost"
    private static let lastStreamingServerPreferenceKey = "simulatorLastStreamingServer"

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

    enum StreamHealthAction: Equatable {
        case keepAlive(resendClientConnect: Bool, requestRecoveryKeyframe: Bool)
        case disconnect(reason: String)
    }

    private enum BackgroundResumeAction: Equatable {
        case none
        case discover
        case reconnect(host: String)
    }

    var state: State = .disconnected
    var discoveredServer: DiscoveredServer?
    var statusText: String
    var streamNotice: String?
    var isServerRefused: Bool = false
    var isWaitingForApp: Bool = false
    var directServerHost: String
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

    private let userDefaults: UserDefaults
    private let controlPort: UInt16

    private var statsTimer: Timer?
    private var lastStatsTime: Int64 = 0
    private var lastStatsFramesDelivered: UInt32 = 0
    private var searchGeneration: UInt64 = 0
    private var connectionGeneration: UInt64 = 0
    private var resumeAfterBackground: BackgroundResumeAction = .none

    private var pendingClientConnect: ClientConnect?
    private var lastClientConnectSentNs: Int64 = 0
    private var connectedAtNs: Int64 = 0
    private var connectedServerName = ""
    private var connectedServerAddress = ""
    private var rememberedConnectedServer = false
    private var lastPacketsReceived: UInt32 = 0
    private var lastPacketProgressNs: Int64 = 0
    private var lastDecodedFrames: UInt64 = 0
    private var lastDecodeProgressNs: Int64 = 0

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
    private let keyframeErrorThreshold = 3
    private let keyframeRequestCooldownNs: UInt64 = 1_000_000_000
    private let lossKeyframeRequestCooldownNs: UInt64 = 250_000_000

    #if os(iOS)
    private let arTracking = ARTrackingManager()
    #endif

    private static var defaultIdleStatusText: String {
        #if os(iOS)
        "Tap Search or enter your Mac's address"
        #else
        "Click Search or enter a host address"
        #endif
    }

    init(
        userDefaults: UserDefaults = .standard,
        controlPort: UInt16 = OXRProtocol.controlPort,
        createRenderer: Bool = true
    ) {
        self.userDefaults = userDefaults
        self.controlPort = controlPort

        let initialViewerMode: ViewerMode
        #if os(iOS)
        initialViewerMode = .stereoView
        #else
        initialViewerMode = .simulator
        #endif
        viewerMode = initialViewerMode
        statusText = Self.defaultIdleStatusText
        directServerHost = userDefaults.string(forKey: Self.directServerHostPreferenceKey) ?? ""

        guard createRenderer else {
            renderer = nil
            return
        }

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

    var shouldDisableIdleTimer: Bool {
        state == .streaming
    }

    var directServerHostIsValid: Bool {
        DiscoveryClient.normalizedDirectHost(directServerHost) != nil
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

    static func makeClientConnect(refreshRateHz: UInt32) -> ClientConnect {
        DiscoveryClient.makeClientConnect(
            deviceName: "OXRSys Simulator",
            refreshRateHz: refreshRateHz,
            clientCapabilities: ClientCapabilityFlags.controlReplies
        )
    }

    func startDiscovery() {
        guard state == .disconnected else { return }
        resumeAfterBackground = .none
        state = .discovering
        discoveredServer = nil
        statusText = "Searching for server..."

        searchGeneration &+= 1
        let generation = searchGeneration

        var probeHosts: [String] = []
        if let remembered = userDefaults.string(forKey: Self.lastStreamingServerPreferenceKey),
           let normalized = DiscoveryClient.normalizedDirectHost(remembered) {
            probeHosts.append(normalized)
        }
        if let direct = DiscoveryClient.normalizedDirectHost(directServerHost),
           !probeHosts.contains(direct) {
            probeHosts.append(direct)
        }

        discovery.start(probeHosts: probeHosts) { [weak self] server in
            Task { @MainActor [weak self] in
                guard let self,
                      self.state == .discovering,
                      self.searchGeneration == generation else { return }
                self.discoveredServer = server
                self.updateSimulatorProjection()
                self.statusText = "Found: \(server.name) (\(server.resolution) @ \(server.refreshRate)Hz)"
            }
        }
    }

    func connectDirect() {
        guard state == .disconnected else { return }
        guard let host = DiscoveryClient.normalizedDirectHost(directServerHost) else {
            statusText = "Enter a valid IPv4 address or hostname without a port"
            return
        }

        directServerHost = host
        userDefaults.set(host, forKey: Self.directServerHostPreferenceKey)
        requestDirectConnect(to: host)
    }

    private func requestDirectConnect(to host: String) {
        resumeAfterBackground = .none
        state = .discovering
        discoveredServer = nil
        statusText = "Contacting \(host)..."

        searchGeneration &+= 1
        let generation = searchGeneration

        discovery.requestServer(at: host) { [weak self] server in
            Task { @MainActor [weak self] in
                guard let self,
                      self.state == .discovering,
                      self.searchGeneration == generation else { return }
                self.discoveredServer = server
                self.updateSimulatorProjection()
                self.statusText = "Found: \(server.name) (\(server.resolution) @ \(server.refreshRate)Hz)"
                self.connect()
            }
        } onError: { [weak self] message in
            Task { @MainActor [weak self] in
                guard let self,
                      self.state == .discovering,
                      self.searchGeneration == generation else { return }
                self.state = .disconnected
                self.statusText = message
            }
        }
    }

    func connect() {
        guard let server = discoveredServer else { return }
        discovery.stop()
        searchGeneration &+= 1
        resumeAfterBackground = .none
        state = .connecting
        statusText = "Connecting to \(server.name)..."
        streamNotice = statusText
        isServerRefused = false
        isWaitingForApp = false

        keyframeRecoveryState.reset()
        let refreshRateHz = refreshRate
        let keyframeErrorThreshold = keyframeErrorThreshold
        let keyframeRequestCooldownNs = keyframeRequestCooldownNs
        let lossKeyframeRequestCooldownNs = lossKeyframeRequestCooldownNs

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

        let videoPort = videoReceiver.startReceivingEncoded(onNalUnit: { [weak self] frame in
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
        }, onFrameLoss: { [weak self] in
            guard let self else { return }
            let now = UInt64(max(0, VideoReceiver.monotonicNs()))
            if self.keyframeRecoveryState.shouldRequestKeyframeNow(
                now: now,
                cooldownNs: lossKeyframeRequestCooldownNs
            ) {
                self.controlChannel.requestKeyframe(
                    reason: KeyframeReason.frameLoss.rawValue
                )
            }
        })

        guard videoPort != nil else {
            decoder.invalidate()
            state = .disconnected
            streamNotice = nil
            statusText = "Could not open the video receiver"
            return
        }

        connectionGeneration &+= 1
        let generation = connectionGeneration

        // ClientConnect goes out on the live control socket so ServerDisconnect,
        // ConnectResult, and StreamIdle come back to the same socket.
        controlChannel.connect(
            serverIP: server.address,
            port: controlPort,
            onServerDisconnect: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleServerDisconnect(generation: generation)
                }
            }
        )
        let clientConnect = Self.makeClientConnect(refreshRateHz: UInt32(refreshRateHz))
        trackingSender.connect(serverIP: server.address)
        controlChannel.sendClientConnect(clientConnect)

        let now = VideoReceiver.monotonicNs()
        pendingClientConnect = clientConnect
        lastClientConnectSentNs = now
        connectedAtNs = now
        connectedServerName = server.name
        connectedServerAddress = server.address
        rememberedConnectedServer = false
        lastPacketsReceived = 0
        lastPacketProgressNs = 0
        lastDecodedFrames = 0
        lastDecodeProgressNs = now

        startStatsTimer()
        reconfigureTracking()

        state = .streaming
        statusText = "Waiting for video from \(server.name)…"
        streamNotice = statusText
    }

    func disconnect(
        sendGoodbye: Bool = true,
        statusText overrideStatusText: String? = nil,
        clearBackgroundResume: Bool = true
    ) {
        connectionGeneration &+= 1
        searchGeneration &+= 1
        if clearBackgroundResume {
            resumeAfterBackground = .none
        }

        #if os(macOS)
        if inputManager.mouseCaptured {
            inputManager.setMouseCaptured(false)
            SimulatorPlatform.setPointerCaptured(false)
        }
        #endif

        let hadActiveSession = connectedAtNs != 0
        connectedAtNs = 0
        pendingClientConnect = nil
        lastClientConnectSentNs = 0
        connectedServerName = ""
        connectedServerAddress = ""
        rememberedConnectedServer = false
        lastPacketsReceived = 0
        lastPacketProgressNs = 0
        lastDecodedFrames = 0
        lastDecodeProgressNs = 0

        stopTracking()
        stopStatsTimer()
        videoReceiver.stop()
        trackingSender.disconnect()
        if sendGoodbye && hadActiveSession {
            controlChannel.sendGoodbye()
        }
        controlChannel.disconnect()
        decoder.invalidate()
        discovery.stop()
        latencyReporter.reset()
        keyframeRecoveryState.reset()

        state = .disconnected
        discoveredServer = nil
        updateSimulatorProjection()
        framesDecoded = 0
        isTracking = false
        stats = StreamStats()
        streamNotice = nil
        isServerRefused = false
        isWaitingForApp = false
        statusText = overrideStatusText ?? Self.defaultIdleStatusText
    }

    func handleDidEnterBackground() {
        switch state {
        case .disconnected:
            return
        case .discovering:
            resumeAfterBackground = .discover
            disconnect(
                sendGoodbye: false,
                statusText: "Paused while in the background",
                clearBackgroundResume: false
            )
        case .connecting, .streaming:
            let host = connectedServerAddress.isEmpty
                ? (discoveredServer?.address ?? "")
                : connectedServerAddress
            resumeAfterBackground = host.isEmpty ? .discover : .reconnect(host: host)
            disconnect(
                sendGoodbye: true,
                statusText: "Paused while in the background",
                clearBackgroundResume: false
            )
        }
    }

    func handleDidBecomeActive() {
        guard state == .disconnected else { return }
        let action = resumeAfterBackground
        resumeAfterBackground = .none
        switch action {
        case .none:
            break
        case .discover:
            startDiscovery()
        case .reconnect(let host):
            requestDirectConnect(to: host)
        }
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

    @MainActor
    func handleServerDisconnect(generation: UInt64) {
        guard generation == connectionGeneration,
              state == .streaming || state == .connecting else { return }
        disconnect(sendGoodbye: false, statusText: "The server ended the session")
    }

    /// Evaluates control replies and packet/decode progress for the active stream, updating
    /// user-facing status fields and returning whether to resend ClientConnect, request a
    /// recovery keyframe, or tear down a dead session.
    @MainActor
    func evaluateStreamHealth(
        nowNs: Int64,
        packetsReceived: UInt32,
        framesDelivered: UInt32,
        lastFrameDeliveryTimeNs: Int64,
        framesDecoded: UInt64,
        replies: ServerReplies
    ) -> StreamHealthAction {
        if packetsReceived != lastPacketsReceived {
            lastPacketsReceived = packetsReceived
            lastPacketProgressNs = nowNs
        }

        let linkAlive = (lastPacketProgressNs != 0 && nowNs - lastPacketProgressNs < 2_000_000_000) ||
            replies.answered(withinNs: 2_000_000_000, nowNs: nowNs)

        var shouldResendConnect = false
        if pendingClientConnect != nil {
            if packetsReceived != 0 {
                pendingClientConnect = nil
            } else if replies.shouldResendClientConnect(
                lastSentNs: lastClientConnectSentNs,
                nowNs: nowNs
            ) {
                shouldResendConnect = true
                lastClientConnectSentNs = nowNs
            }
        }

        if framesDecoded != lastDecodedFrames {
            if !rememberedConnectedServer, !connectedServerAddress.isEmpty {
                rememberedConnectedServer = true
                userDefaults.set(connectedServerAddress, forKey: Self.lastStreamingServerPreferenceKey)
            }
            lastDecodedFrames = framesDecoded
            lastDecodeProgressNs = nowNs
        }

        var requestRecoveryKeyframe = false
        if framesDelivered == 0 {
            if connectedAtNs != 0,
               nowNs - connectedAtNs > 10_000_000_000,
               !linkAlive,
               !replies.answered(withinNs: 10_000_000_000, nowNs: nowNs) {
                return .disconnect(reason: "No video from the server")
            }
        } else if lastFrameDeliveryTimeNs != 0, nowNs - lastFrameDeliveryTimeNs > 2_000_000_000 {
            guard linkAlive else {
                return .disconnect(reason: "Server stopped streaming")
            }
            if !replies.isWaitingForApp(nowNs: nowNs) {
                requestRecoveryKeyframe = true
            }
        } else if framesDecoded > 0,
                  lastDecodeProgressNs != 0,
                  nowNs - lastDecodeProgressNs > 5_000_000_000 {
            return .disconnect(reason: "Video stopped decoding")
        }

        let hasDecodedVideo = framesDecoded > 0
        let stalled = hasDecodedVideo && (nowNs - lastDecodeProgressNs > 500_000_000)
        let serverName = connectedServerName.isEmpty ? "server" : connectedServerName
        let computedStatus = replies.streamStatusText(
            serverName: serverName,
            nowNs: nowNs,
            hasDecodedVideo: hasDecodedVideo,
            videoStalled: stalled,
            streamingStatus: "Streaming"
        )
        statusText = computedStatus
        isWaitingForApp = replies.isWaitingForApp(nowNs: nowNs)
        isServerRefused = replies.isRefused && !hasDecodedVideo
        streamNotice = (hasDecodedVideo && !stalled) ? nil : computedStatus

        return .keepAlive(
            resendClientConnect: shouldResendConnect,
            requestRecoveryKeyframe: requestRecoveryKeyframe
        )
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
        inputManager.resetJoysticks()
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
        stopStatsTimer()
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
    func updateStats() {
        guard state == .streaming else { return }
        let now = VideoReceiver.monotonicNs()

        let packets = videoReceiver.packetsReceived
        let delivered = videoReceiver.framesDelivered
        let action = evaluateStreamHealth(
            nowNs: now,
            packetsReceived: packets,
            framesDelivered: delivered,
            lastFrameDeliveryTimeNs: videoReceiver.lastFrameDeliveryTimeNs,
            framesDecoded: framesDecoded,
            replies: controlChannel.serverReplies()
        )

        switch action {
        case .disconnect(let reason):
            disconnect(sendGoodbye: true, statusText: reason)
            return
        case .keepAlive(let resendClientConnect, let requestRecoveryKeyframe):
            if resendClientConnect, let clientConnect = pendingClientConnect {
                controlChannel.sendClientConnect(clientConnect)
            }
            if requestRecoveryKeyframe {
                let nowMono = UInt64(max(0, now))
                if keyframeRecoveryState.shouldRequestKeyframeNow(
                    now: nowMono,
                    cooldownNs: keyframeRequestCooldownNs
                ) {
                    controlChannel.requestKeyframe(
                        reason: KeyframeReason.streamRecovery.rawValue
                    )
                }
            }
        }

        let dtSec = Double(now - lastStatsTime) / 1_000_000_000.0
        guard dtSec > 0 else { return }

        let deltaDelivered = delivered - lastStatsFramesDelivered

        stats.packetsReceived = packets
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
    }
}
