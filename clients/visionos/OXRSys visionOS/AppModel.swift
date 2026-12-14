// SPDX-License-Identifier: MPL-2.0

import ARKit
import CoreMedia
import CoreVideo
import Foundation
import GameController
import Observation
import OXRSysStreaming
import os
import QuartzCore
import SwiftUI
import simd

private nonisolated final class PixelBufferState: @unchecked Sendable {
    private let lock = NSLock()
    private var pixelBuffer: CVPixelBuffer?
    private var presentationTimeNs: Int64 = 0
    private var decodeTimeNs: Int64 = 0

    func set(_ newValue: CVPixelBuffer?, presentationTimeNs: Int64, decodeTimeNs: Int64) {
        lock.lock()
        pixelBuffer = newValue
        self.presentationTimeNs = presentationTimeNs
        self.decodeTimeNs = decodeTimeNs
        lock.unlock()
    }

    func get() -> CVPixelBuffer? {
        lock.lock()
        let value = pixelBuffer
        lock.unlock()
        return value
    }

    /// The displayed frame, the presentation timestamp it was tagged with, and the wall time it
    /// finished decoding — read together so the renderer reprojects that exact frame with the
    /// render pose that belongs to it and can measure real decode-to-photon latency.
    func getWithTimestamp() -> (pixelBuffer: CVPixelBuffer?, presentationTimeNs: Int64, decodeTimeNs: Int64) {
        lock.lock()
        defer { lock.unlock() }
        return (pixelBuffer, presentationTimeNs, decodeTimeNs)
    }
}

private nonisolated final class KeyframeRecoveryState: @unchecked Sendable {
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

        guard now - lastKeyframeRequestTime > cooldownNs else {
            return false
        }

        lastKeyframeRequestTime = now
        consecutiveDecodeErrors = 0
        return true
    }

    /// For a known loss (no error threshold): true at most once per cooldown.
    func shouldRequestKeyframeNow(now: UInt64, cooldownNs: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard now - lastKeyframeRequestTime > cooldownNs else {
            return false
        }
        lastKeyframeRequestTime = now
        return true
    }
}

/// Whether the renderer should be drawing streamed frames. The render loop reads this every
/// frame from its own thread, so it lives in a small lock box rather than behind the main actor.
private nonisolated final class StreamPresentationState: @unchecked Sendable {
    private let lock = NSLock()
    private var active = false

    func set(_ value: Bool) {
        lock.lock()
        active = value
        lock.unlock()
    }

    func isActive() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return active
    }
}

private nonisolated final class EyeProjectionState: @unchecked Sendable {
    private let lock = NSLock()
    private var fovAngles = SIMD4<Float>(repeating: 0) // angleLeft, angleRight, angleUp, angleDown (radians)
    private var ipd: Float = 0

    func set(fovAngles: SIMD4<Float>, ipd: Float) {
        lock.lock()
        self.fovAngles = fovAngles
        self.ipd = ipd
        lock.unlock()
    }

    func get() -> (fovAngles: SIMD4<Float>, ipd: Float) {
        lock.lock()
        defer { lock.unlock() }
        return (fovAngles, ipd)
    }
}

/// Foveated-encoding (AADT) parameters handed to the fragment shader. Memory layout must match
/// the Metal `FoveationParams` struct. `enabled == 0` is a passthrough.
nonisolated struct FoveationShaderParams {
    var enabled: UInt32 = 0
    var pad: UInt32 = 0
    var centerSize: SIMD2<Float> = SIMD2<Float>(1, 1)
    var centerShift: SIMD2<Float> = SIMD2<Float>(0, 0)
    var edgeRatio: SIMD2<Float> = SIMD2<Float>(1, 1)
    var eyeSizeRatio: SIMD2<Float> = SIMD2<Float>(1, 1)
}

/// Holds the foveation parameters for the renderer to read each frame. Computed once per
/// connection from the server announce (dynamic reconfiguration is not handled yet).
private nonisolated final class FoveationState: @unchecked Sendable {
    private let lock = NSLock()
    private var params = FoveationShaderParams()

    func set(_ newValue: FoveationShaderParams) {
        lock.lock()
        params = newValue
        lock.unlock()
    }

    func get() -> FoveationShaderParams {
        lock.lock()
        defer { lock.unlock() }
        return params
    }
}

/// Headset contrast-adaptive sharpening strength (0–1) for the renderer, set from the server
/// announce. 0 = off.
private nonisolated final class PostFXState: @unchecked Sendable {
    private let lock = NSLock()
    private var sharpen: Float = 0

    func setSharpen(_ value: Float) {
        lock.lock()
        sharpen = value
        lock.unlock()
    }

    func sharpenValue() -> Float {
        lock.lock()
        defer { lock.unlock() }
        return sharpen
    }
}

@MainActor
@Observable
final class AppModel {
    private static let directServerHostPreferenceKey = "visionOSDirectServerHost"
    /// IPv4 address of the last server this client decoded video from, by either path.
    private static let lastStreamingServerPreferenceKey = "visionOSLastStreamingServer"
    #if targetEnvironment(simulator)
    /// The simulator shares the Mac's network stack, where the runtime itself owns the loopback
    /// ports the link's relay would bind.
    private static let usesPeerLink = false
    #else
    private static let usesPeerLink = true
    #endif
    enum ConnectionState {
        case disconnected
        case discovering
        case ready
        case connecting
        case streaming
    }

    enum ImmersiveSpaceState {
        case closed
        case inTransition
        case open
    }

    struct StreamStats {
        var packetsReceived: UInt32 = 0
        var framesDelivered: UInt32 = 0
        var framesDropped: UInt32 = 0
        var totalFramesSeen: UInt32 = 0
        var decodeErrors: Int = 0
        var deliveryFps: Double = 0
    }

    let immersiveSpaceID = "ImmersiveSpace"
    let controlWindowID = "ControlWindow"

    struct PresentationActions {
        let openImmersiveSpace: OpenImmersiveSpaceAction
        let dismissImmersiveSpace: DismissImmersiveSpaceAction
        let openWindow: OpenWindowAction
        let dismissWindow: DismissWindowAction
    }

    var immersiveSpaceState = ImmersiveSpaceState.closed
    private(set) var immersivePresentationID: UInt64 = 0
    private var enterAfterClosing = false
    private var retryAutomaticImmersionOnError = false
    private var immersiveOpenRetry: Task<Void, Never>?
    private var trackingStartupNotice: Task<Void, Never>?
    // Owned by AppModel so presentation transitions still execute when the control window is
    // hidden (keepControlWindowVisibleInImmersive == false). Serialized because one state change
    // can trigger multiple sync requests, and overlapping openImmersiveSpace/dismissImmersiveSpace
    // calls leave the space open with nothing driving it.
    private var presentationActions: PresentationActions?
    private var isSynchronizingPresentation = false
    private var presentationSyncPending = false
    private var openControlWindowCount = 0
    private var isRestoringControlWindow = false
    private var isAppInBackground = false
    /// User intent to be in the immersive view, kept separate from `connectionState` so that
    /// exiting the immersive view (Digital Crown) lands on the menu instead of auto re-entering,
    /// and the menu can offer an explicit "Enter" button while still connected.
    var wantsImmersiveSpace = false
    // The menu's settings are kept between launches.
    var autoEnterImmersiveOnConnect = AppModel.storedBool("visionOSAutoEnterImmersive", default: true) {
        didSet { UserDefaults.standard.set(autoEnterImmersiveOnConnect, forKey: "visionOSAutoEnterImmersive") }
    }
    var showHandsInImmersive = AppModel.storedBool("visionOSShowHands", default: true) {
        didSet { UserDefaults.standard.set(showHandsInImmersive, forKey: "visionOSShowHands") }
    }
    /// The open window keeps the app in the foreground when the user leaves the immersive view,
    /// so the stream pauses and resumes instead of disconnecting.
    var keepControlWindowVisibleInImmersive = AppModel.storedBool("visionOSKeepWindowInImmersive", default: true) {
        didSet { UserDefaults.standard.set(keepControlWindowVisibleInImmersive, forKey: "visionOSKeepWindowInImmersive") }
    }

    /// Immersion style for the streamed view.
    enum ImmersionMode: String, CaseIterable {
        /// Opaque video over passthrough; visionOS imposes no room-scale walking limit.
        case mixed
        /// Seated: breaks through to passthrough when you move around.
        case full
    }
    var immersionMode = ImmersionMode(
        rawValue: UserDefaults.standard.string(forKey: "visionOSImmersionMode") ?? ""
    ) ?? .mixed {
        didSet { UserDefaults.standard.set(immersionMode.rawValue, forKey: "visionOSImmersionMode") }
    }

    private static func storedBool(_ key: String, default value: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? value
    }
    private var shouldRestoreControlWindowOnImmersiveClose = false
    var connectionState: ConnectionState = .disconnected
    var discoveredServer: DiscoveredServer?
    private var preservedImmersiveCloseStatusText: String?
    var statusText = "Looking for OXRSys on your Mac…"
    private(set) var routeWarning: String?
    var directServerHost = UserDefaults.standard.string(
        forKey: AppModel.directServerHostPreferenceKey
    ) ?? ""
    var framesDecoded: UInt64 = 0
    var isTrackingActive = false
    /// Per-hand controller state shown in the window, so a dead button path is visible at once.
    enum ControllerIndicator {
        case unpaired
        case paired      // GameController sees it, ARKit has not tracked it yet
        case tracked     // pose streaming, no button or axis seen yet
        case working     // input has arrived from it
    }
    var leftControllerIndicator = ControllerIndicator.unpaired
    var rightControllerIndicator = ControllerIndicator.unpaired
    private(set) var lastControllerPressAt: Date?
    private var previousControllerButtons: UInt32 = 0

    private func updateControllerIndicators(left: VisionControllerState?, right: VisionControllerState?) {
        guard connectionState == .streaming else { return }
        let buttons = (left?.buttonState ?? 0) | (right?.buttonState ?? 0)
        if buttons & ~previousControllerButtons != 0 {
            lastControllerPressAt = .now
        }
        previousControllerButtons = buttons

        let paired = pairedSpatialHands()
        let next = { (current: ControllerIndicator, state: VisionControllerState?, isPaired: Bool) -> ControllerIndicator in
            guard isPaired else { return .unpaired }
            guard let state else { return current == .unpaired ? .paired : current }
            let hasInput = state.buttonState != 0 || state.trigger > 0.1 || state.grip > 0.1 ||
                simd_length(state.thumbstick) > 0.2
            if current == .working || hasInput { return .working }
            return .tracked
        }
        let newLeft = next(leftControllerIndicator, left, paired.left)
        if newLeft != leftControllerIndicator { leftControllerIndicator = newLeft }
        let newRight = next(rightControllerIndicator, right, paired.right)
        if newRight != rightControllerIndicator { rightControllerIndicator = newRight }
    }

    private func resetControllerIndicators() {
        let paired = pairedSpatialHands()
        leftControllerIndicator = paired.left ? .paired : .unpaired
        rightControllerIndicator = paired.right ? .paired : .unpaired
    }

    /// Identifies paired spatial controllers per hand, preferring ARKit accessory chirality and
    /// falling back gracefully when a controller has not resolved yet or omits a "(L)"/"(R)" suffix.
    private func pairedSpatialHands() -> (left: Bool, right: Bool) {
        let spatialControllers = GCController.controllers().filter {
            $0.productCategory == GCProductCategorySpatialController
        }
        guard !spatialControllers.isEmpty else { return (false, false) }

        let tracked = AccessoryControllerTracking.shared.pairedControllers()
        var leftPaired = tracked.left.map { left in spatialControllers.contains { $0 === left } } ?? false
        var rightPaired = tracked.right.map { right in spatialControllers.contains { $0 === right } } ?? false

        var unresolvedCount = 0
        for controller in spatialControllers {
            if controller === tracked.left || controller === tracked.right {
                continue
            }
            let name = controller.vendorName ?? ""
            if Self.vendorNameIndicatesHand(name, isLeft: true) {
                leftPaired = true
            } else if Self.vendorNameIndicatesHand(name, isLeft: false) {
                rightPaired = true
            } else {
                unresolvedCount += 1
            }
        }

        if unresolvedCount > 0 && !leftPaired {
            leftPaired = true
            unresolvedCount -= 1
        }
        if unresolvedCount > 0 && !rightPaired {
            rightPaired = true
        }
        return (leftPaired, rightPaired)
    }

    private static func vendorNameIndicatesHand(_ name: String, isLeft: Bool) -> Bool {
        let lowered = name.lowercased()
        if lowered.contains(isLeft ? "(l)" : "(r)") {
            return true
        }
        let handWord = isLeft ? "left" : "right"
        return lowered.split { !$0.isLetter && !$0.isNumber }.contains(Substring(handWord))
    }
    var stats = StreamStats()
    var showStats = true

    /// Emulate VR controllers from hand tracking (pinch/curl gestures) and, when an Xbox-style
    /// gamepad is connected, from hand pose + gamepad buttons — so controller-only PCVR games are
    /// playable without physical spatial controllers. Off by default.
    var emulateControllers = AppModel.storedBool("visionOSEmulateControllers", default: false) {
        didSet {
            UserDefaults.standard.set(emulateControllers, forKey: "visionOSEmulateControllers")
            trackingManager.setGestureEmulationEnabled(emulateControllers)
            trackingManager.setControllerCompatibilityEnabled(emulateControllers)
        }
    }

    private let discovery = DiscoveryClient()
    private let videoReceiver = VideoReceiver()
    private let trackingSender = TrackingSender()
    private let controlChannel = ControlChannel()
    private let peerLink = PeerToPeerLink()
    private let decoder = VideoDecoder()
    private let latencyReporter = LatencyReporter()
    private let trackingManager = VisionTrackingManager()
    private nonisolated let pixelBufferState = PixelBufferState()
    private nonisolated let keyframeRecoveryState = KeyframeRecoveryState()
    private nonisolated let eyeProjectionState = EyeProjectionState()
    private nonisolated let renderPoseReprojector = RenderPoseReprojector()
    private nonisolated let foveationState = FoveationState()
    private nonisolated let postFXState = PostFXState()

    private var statsTimer: Timer?
    /// When the stream started, so the watchdog can distinguish "video never arrived" from
    /// "video stopped". 0 while disconnected.
    private var connectedAtNs: Int64 = 0
    /// The ClientConnect of the current connection, resent until the first video packet arrives.
    /// UDP can lose it, and until it lands the server never starts streaming. nil once video flows.
    private var pendingClientConnect: ClientConnect?
    private var lastClientConnectSentNs: Int64 = 0
    private var connectedServerName = ""
    /// Address of the current connection, remembered once its first frame decodes.
    private var connectedServerAddress = ""
    private var streamingStatusText = ""
    private var rememberedConnectedServer = false
    /// Cleared on a user-initiated disconnect so we do not immediately rediscover and reconnect.
    private var shouldAutoReconnect = true
    private var autoEnterAfterDiscovery: Bool?
    /// Set when the app left the foreground with a session or search to resume.
    private var resumeDiscoveryOnForeground = false
    private var lastStatsTimeNs: Int64 = 0
    private var lastDeliveredFrames: UInt32 = 0
    // Decoder-progress watchdog: video can keep arriving over the network long after the decode
    // pipeline has died, which reads to the user as a frozen frame with no error anywhere.
    private var lastDecodedFrames: UInt64 = 0
    private var lastDecodeProgressNs: Int64 = 0
    // Packet-arrival liveness, kept separate from frame completion: a lossy link still delivers
    // packets while whole frames fail to reassemble, and that is a very different fault from a
    // server that has gone away.
    private var lastPacketsReceived: UInt32 = 0
    private var lastPacketProgressNs: Int64 = 0
    private let streamPresentationState = StreamPresentationState()
    private let keyframeErrorThreshold = 3
    private let keyframeRequestCooldownNs: UInt64 = 1_000_000_000
    /// After a lost frame the receiver drops everything until a keyframe, so ask again soon if
    /// the request or the keyframe itself is lost.
    private let lossKeyframeRequestCooldownNs: UInt64 = 250_000_000
    private var usesDirectServerAddress = false
    /// Bonjour name of the ready relay and its peer-to-peer interface, when known.
    private var peerLinkServiceName: String?
    private var peerLinkInterfaceName: String?
    /// A runtime advertises the direct link, which may not be ready yet.
    private var peerLinkAdvertised = false
    private var peerLinkUnavailable = false
    /// The current session goes through the direct link's loopback relay.
    private var streamsOverPeerLink = false
    /// Connects to a server found over Wi-Fi unless the direct link finds the runtime first.
    private var pendingWiFiConnect: Task<Void, Never>?
    private var pendingWiFiServer: DiscoveredServer?

    init() {
        // didSet does not run for the stored initial value.
        trackingManager.setGestureEmulationEnabled(emulateControllers)
        trackingManager.setControllerCompatibilityEnabled(emulateControllers)
        trackingManager.onTrackingUpdate = { [weak self] snapshot in
            guard let self else { return }

            var packet = TrackingPacket()
            packet.timestampNs = snapshot.timestampNs
            packet.headPosition = (
                snapshot.position.x,
                snapshot.position.y,
                snapshot.position.z
            )
            packet.headOrientation = (
                snapshot.orientation.imag.x,
                snapshot.orientation.imag.y,
                snapshot.orientation.imag.z,
                snapshot.orientation.real
            )
            // Measured head velocities: the runtime prefers these for its bounded pose
            // prediction over finite-differencing the received poses.
            packet.headLinearVelocity = (
                snapshot.linearVelocity.x,
                snapshot.linearVelocity.y,
                snapshot.linearVelocity.z
            )
            packet.headAngularVelocity = (
                snapshot.angularVelocity.x,
                snapshot.angularVelocity.y,
                snapshot.angularVelocity.z
            )
            if snapshot.linearVelocityValid {
                packet.trackingFlags |= TrackingFlagsValues.headLinearVelocityValid
            }
            if snapshot.angularVelocityValid {
                packet.trackingFlags |= TrackingFlagsValues.headAngularVelocityValid
            }
            let eyeProjection = self.eyeProjectionState.get()
            packet.ipd = eyeProjection.ipd > 0 ? eyeProjection.ipd : 0.064
            if eyeProjection.fovAngles != SIMD4<Float>(repeating: 0) {
                packet.eyeFov = (
                    eyeProjection.fovAngles.x,
                    eyeProjection.fovAngles.y,
                    eyeProjection.fovAngles.z,
                    eyeProjection.fovAngles.w
                )
            }

            var hasHandJointOrientations = false

            if let leftHand = snapshot.leftHand {
                packet.trackingFlags |= TrackingFlagsValues.leftHandActive
                packet.leftControllerPos = (
                    leftHand.wristPosition.x,
                    leftHand.wristPosition.y,
                    leftHand.wristPosition.z
                )
                packet.leftControllerRot = (
                    leftHand.wristRotation.imag.x,
                    leftHand.wristRotation.imag.y,
                    leftHand.wristRotation.imag.z,
                    leftHand.wristRotation.real
                )
                if Self.populateHand(
                    leftHand,
                    joints: &packet.leftHandJoints,
                    orientations: &packet.leftHandJointOrientations,
                    validMask: &packet.leftHandJointValidMask
                ) {
                    hasHandJointOrientations = true
                }
            }

            if let rightHand = snapshot.rightHand {
                packet.trackingFlags |= TrackingFlagsValues.rightHandActive
                packet.rightControllerPos = (
                    rightHand.wristPosition.x,
                    rightHand.wristPosition.y,
                    rightHand.wristPosition.z
                )
                packet.rightControllerRot = (
                    rightHand.wristRotation.imag.x,
                    rightHand.wristRotation.imag.y,
                    rightHand.wristRotation.imag.z,
                    rightHand.wristRotation.real
                )
                if Self.populateHand(
                    rightHand,
                    joints: &packet.rightHandJoints,
                    orientations: &packet.rightHandJointOrientations,
                    validMask: &packet.rightHandJointValidMask
                ) {
                    hasHandJointOrientations = true
                }
            }

            if hasHandJointOrientations {
                packet.trackingFlags |= TrackingFlagsValues.handJointOrientationsValid
            }

            if let leftController = snapshot.leftController {
                packet.trackingFlags |= TrackingFlagsValues.leftControllerActive
                packet.leftControllerPos = (
                    leftController.position.x,
                    leftController.position.y,
                    leftController.position.z
                )
                packet.leftControllerRot = (
                    leftController.orientation.imag.x,
                    leftController.orientation.imag.y,
                    leftController.orientation.imag.z,
                    leftController.orientation.real
                )
                packet.buttonState |= leftController.buttonState
                packet.leftTrigger = leftController.trigger
                packet.leftGrip = leftController.grip
                packet.leftThumbstick = (
                    leftController.thumbstick.x,
                    leftController.thumbstick.y
                )
                // Send the pointer pose only when the controller publishes a distinct aim
                // location; leaving it unset makes the runtime fall back to the grip pose.
                if let aimPos = leftController.aimPosition,
                   let aimRot = leftController.aimOrientation {
                    packet.leftControllerAimPos = (aimPos.x, aimPos.y, aimPos.z)
                    packet.leftControllerAimRot = (
                        aimRot.imag.x, aimRot.imag.y, aimRot.imag.z, aimRot.real
                    )
                }
            }

            if let rightController = snapshot.rightController {
                packet.trackingFlags |= TrackingFlagsValues.rightControllerActive
                packet.rightControllerPos = (
                    rightController.position.x,
                    rightController.position.y,
                    rightController.position.z
                )
                packet.rightControllerRot = (
                    rightController.orientation.imag.x,
                    rightController.orientation.imag.y,
                    rightController.orientation.imag.z,
                    rightController.orientation.real
                )
                packet.buttonState |= rightController.buttonState
                packet.rightTrigger = rightController.trigger
                packet.rightGrip = rightController.grip
                packet.rightThumbstick = (
                    rightController.thumbstick.x,
                    rightController.thumbstick.y
                )
                // Send the pointer pose only when the controller publishes a distinct aim
                // location; leaving it unset makes the runtime fall back to the grip pose.
                if let aimPos = rightController.aimPosition,
                   let aimRot = rightController.aimOrientation {
                    packet.rightControllerAimPos = (aimPos.x, aimPos.y, aimPos.z)
                    packet.rightControllerAimRot = (
                        aimRot.imag.x, aimRot.imag.y, aimRot.imag.z, aimRot.real
                    )
                }
            }

            trackingSender.send(packet)

            Task { @MainActor [weak self] in
                guard let self, self.immersiveSpaceState == .open, self.wantsImmersiveSpace else { return }
                if snapshot.isTracking && self.connectionState == .ready {
                    self.startStreaming()
                }
                self.isTrackingActive = snapshot.isTracking
                self.updateControllerIndicators(left: snapshot.leftController, right: snapshot.rightController)
            }
        }
    }

    /// Apple Vision Pro CompositorServices display refresh rate. Reported directly rather than
    /// echoing `discoveredServer?.refreshRate` (which defaults to 72 Hz on the server and causes
    /// 4:5 cadence judder on Vision Pro's 90 Hz display).
    private static let displayRefreshRateHz = 90

    var refreshRate: Int {
        Self.displayRefreshRateHz
    }

    var directServerHostIsValid: Bool {
        DiscoveryClient.normalizedDirectHost(directServerHost) != nil
    }

    /// Shared with the immersive renderer so device anchors come from one running ARKit
    /// session; two separate world-tracking providers conflict and return nil anchors.
    var sharedWorldTracking: WorldTrackingProvider {
        trackingManager.worldTracking
    }

    func startDiscovery(reconnectReason: String? = nil, autoEnter: Bool? = nil) {
        guard connectionState == .disconnected else { return }
        shouldAutoReconnect = true
        autoEnterAfterDiscovery = autoEnter
        usesDirectServerAddress = false
        if reconnectReason == nil { routeWarning = nil }
        connectionState = .discovering
        discoveredServer = nil
        statusText = reconnectReason.map { "\($0). Looking for the runtime again…" }
            ?? "Looking for OXRSys on your Mac…"

        // Broadcast needs a restricted entitlement on visionOS, so also ask the servers this
        // client already knows directly, once a second for as long as discovery runs.
        var probeHosts: [String] = []
        if let remembered = UserDefaults.standard.string(forKey: Self.lastStreamingServerPreferenceKey) {
            probeHosts.append(remembered)
        }
        if let direct = DiscoveryClient.normalizedDirectHost(directServerHost), !probeHosts.contains(direct) {
            probeHosts.append(direct)
        }
        discovery.start(probeHosts: probeHosts) { [weak self] server in
            Task { @MainActor [weak self] in
                guard let self, self.connectionState == .discovering else { return }
                self.serverFound(server)
            }
        }
        if Self.usesPeerLink {
            if peerLinkInterfaceName != nil {
                discovery.addProbeHost(PeerToPeerLink.relayHost)
            }
            startPeerLink()
        }
    }

    /// Prefers the direct link: a server found over it connects at once, and while a runtime
    /// advertises the link, one found over Wi-Fi waits a short window for the link to find it too.
    private func serverFound(_ server: DiscoveredServer) {
        if Self.usesPeerLink, server.address == PeerToPeerLink.relayHost {
            guard !peerLinkUnavailable else { return }
            connect(to: server)
            return
        }
        guard Self.usesPeerLink, !peerLinkUnavailable else {
            connect(to: server)
            return
        }
        guard pendingWiFiConnect == nil else { return }
        pendingWiFiServer = server
        pendingWiFiConnect = Task { [weak self] in
            guard let self else { return }
            if !self.peerLinkAdvertised {
                try? await Task.sleep(for: .milliseconds(500))
            }
            guard !Task.isCancelled, self.connectionState == .discovering else { return }
            if self.peerLinkAdvertised && !self.peerLinkUnavailable {
                self.statusText = "Found \(server.name). Checking for AWDL…"
                try? await Task.sleep(for: PeerToPeerLink.discoveryPreferenceWindow)
            }
            guard !Task.isCancelled, self.connectionState == .discovering else { return }
            self.connect(to: server)
        }
    }

    private func connect(to server: DiscoveredServer) {
        pendingWiFiConnect?.cancel()
        pendingWiFiConnect = nil
        pendingWiFiServer = nil
        discoveredServer = server
        discovery.stop()
        // Connect as soon as a server appears, like the Android client. Whether we then
        // enter the immersive space is a separate choice (autoEnterImmersiveOnConnect).
        statusText = "Found \(server.name), connecting..."
        connect()
    }

    private func startPeerLink() {
        peerLink.start { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handlePeerLinkEvent(event)
            }
        }
    }

    private func handlePeerLinkEvent(_ event: PeerToPeerLink.Event) {
        guard !usesDirectServerAddress, connectionState == .discovering || streamsOverPeerLink else { return }
        switch event {
        case let .ready(serviceName, interfaceName):
            peerLinkServiceName = serviceName
            peerLinkInterfaceName = interfaceName
            peerLinkUnavailable = false
            routeWarning = nil
            if streamsOverPeerLink {
                streamingStatusText = peerLinkStreamingStatus
            } else if connectionState == .discovering {
                discovery.addProbeHost(PeerToPeerLink.relayHost)
            }
        case .directUnavailable:
            peerLinkUnavailable = true
            routeWarning = Self.awdlFallbackWarning
            if let pendingWiFiServer, connectionState == .discovering {
                connect(to: pendingWiFiServer)
            }
        case let .localAddress(address):
            guard connectionState == .discovering else { return }
            discovery.addProbeHost(address)
        case .lost:
            peerLinkServiceName = nil
            peerLinkInterfaceName = nil
            if streamsOverPeerLink {
                handleConnectionLost(reason: "AWDL connection interrupted")
            }
        case let .advertised(advertised):
            peerLinkAdvertised = advertised
            if !advertised { peerLinkUnavailable = false }
        }
    }

    private func stopPeerLink() {
        peerLink.stop()
        peerLinkServiceName = nil
        peerLinkInterfaceName = nil
        peerLinkAdvertised = false
        peerLinkUnavailable = false
    }

    func connectDirect() {
        guard connectionState == .disconnected else { return }
        guard let host = DiscoveryClient.normalizedDirectHost(directServerHost) else {
            statusText = "Enter a valid IPv4 address or hostname without a port"
            return
        }

        directServerHost = host
        UserDefaults.standard.set(host, forKey: Self.directServerHostPreferenceKey)
        usesDirectServerAddress = true
        autoEnterAfterDiscovery = nil
        routeWarning = nil
        connectionState = .discovering
        discoveredServer = nil
        statusText = "Contacting \(host)..."

        discovery.requestServer(at: host) { [weak self] server in
            Task { @MainActor [weak self] in
                guard let self,
                      self.connectionState == .discovering,
                      self.usesDirectServerAddress else { return }
                self.discoveredServer = server
                self.statusText = "Found \(server.name), connecting..."
                self.connect()
            }
        } onError: { [weak self] message in
            Task { @MainActor [weak self] in
                guard let self,
                      self.connectionState == .discovering,
                      self.usesDirectServerAddress else { return }
                self.connectionState = .disconnected
                self.usesDirectServerAddress = false
                self.statusText = message
            }
        }
    }

    func connect() {
        guard let server = discoveredServer else { return }
        let serverAddress = resolvedServerAddress(for: server)
        streamsOverPeerLink = Self.usesPeerLink && serverAddress == PeerToPeerLink.relayHost
        if Self.usesPeerLink && !streamsOverPeerLink && !usesDirectServerAddress {
            let showAwdlFallback = (peerLinkAdvertised || peerLinkUnavailable) &&
                !Self.isLinkLocalIPv4(serverAddress)
            routeWarning = showAwdlFallback ? Self.awdlFallbackWarning : nil
            stopPeerLink()
        }
        connectedServerName = streamsOverPeerLink ? peerLinkServiceName ?? server.name : server.name
        connectedServerAddress = serverAddress
        streamingStatusText = streamsOverPeerLink
            ? peerLinkStreamingStatus
            : "Streaming from \(server.name) via local network (\(serverAddress))"
        discovery.stop()
        connectionState = .ready
        statusText = "\(connectedServerName) found. Enter Immersive to start streaming."

        let autoEnter = autoEnterAfterDiscovery ?? autoEnterImmersiveOnConnect
        autoEnterAfterDiscovery = nil
        if autoEnter {
            if immersiveSpaceState == .closed {
                enterImmersiveSpace(automatically: true)
            } else {
                enterAfterClosing = true
                requestPresentationSync()
            }
        } else if immersiveSpaceState != .closed {
            requestPresentationSync()
        }
    }

    private func startStreaming() {
        guard connectionState == .ready, immersiveSpaceState == .open,
              wantsImmersiveSpace, let server = discoveredServer else { return }
        trackingStartupNotice?.cancel()
        trackingStartupNotice = nil
        let serverAddress = connectedServerAddress
        let refreshRateHz = refreshRate

        connectionState = .connecting
        statusText = "Connecting to \(server.name)..."
        let reprojectionEnabled = server.announce.clientReprojectionMode != ClientReprojectionMode.off.rawValue
        renderPoseReprojector.reset(enabled: reprojectionEnabled)
        latencyReporter.setReprojectionMode(reprojectionEnabled ? .poseWarp : .off)

        let keyframeErrorThreshold = keyframeErrorThreshold
        let keyframeRequestCooldownNs = keyframeRequestCooldownNs
        let lossKeyframeRequestCooldownNs = lossKeyframeRequestCooldownNs
        // Allow 10-bit output surfaces for HEVC Main10 streams; VideoDecoder inspects the HEVC
        // format description / SPS bit depth so 8-bit Main streams still decode directly to 8-bit.
        decoder.setPrefer10Bit(true)
        decoder.configure { [weak self] pixelBuffer, presentationTime in
            guard let self else { return }
            self.keyframeRecoveryState.noteDecodedFrame()
            let decodeTimeNs = VideoReceiver.monotonicNs()
            self.pixelBufferState.set(pixelBuffer,
                                      presentationTimeNs: Self.nanoseconds(from: presentationTime),
                                      decodeTimeNs: decodeTimeNs)

            self.latencyReporter.noteFrameDecoded(
                presentationTimeNs: Self.nanoseconds(from: presentationTime),
                decodeTimeNs: decodeTimeNs,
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
            let now = UInt64(VideoReceiver.monotonicNs())
            if self.keyframeRecoveryState.shouldRequestKeyframe(
                now: now,
                threshold: keyframeErrorThreshold,
                cooldownNs: keyframeRequestCooldownNs
            ) {
                self.controlChannel.requestKeyframe(reason: KeyframeReason.decodeStall.rawValue)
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
        }, onRenderPose: { [weak self] presentationTimeNs, position, orientation in
            let pose = RenderPose(
                position: SIMD3<Float>(position.0, position.1, position.2),
                orientation: simd_quatf(ix: orientation.0, iy: orientation.1, iz: orientation.2, r: orientation.3)
            )
            self?.renderPoseReprojector.note(presentationTimeNs: presentationTimeNs, pose: pose)
        }, onNack: { [weak self] nack in
            self?.controlChannel.sendNack(nack)
        }, onFrameLoss: { [weak self] in
            guard let self else { return }
            if self.keyframeRecoveryState.shouldRequestKeyframeNow(
                now: UInt64(VideoReceiver.monotonicNs()),
                cooldownNs: lossKeyframeRequestCooldownNs
            ) {
                self.controlChannel.requestKeyframe(reason: KeyframeReason.frameLoss.rawValue)
            }
        })

        guard videoPort != nil else {
            let errorMessage = "Couldn’t open the video receiver. Select Enter Immersive to try again."
            disconnect(userInitiated: false, keepSelectedServer: true, statusText: errorMessage)
            preservedImmersiveCloseStatusText = errorMessage
            return
        }

        // The server foveates and 10-bit-encodes only when the client advertises it can decode
        // the result; compute the inverse-warp params from what the server announces it will send.
        foveationState.set(Self.foveationParams(announce: server.announce, enabled: true))
        postFXState.setSharpen(Self.sharpenStrength(from: server.announce))

        // ClientConnect goes out on the control socket, so the server's control messages,
        // including its ServerDisconnect, come back to that socket.
        controlChannel.connect(serverIP: serverAddress, onServerDisconnect: { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleConnectionLost(reason: "The server ended the session")
            }
        }, onHaptics: { command in
            AccessoryControllerTracking.shared.vibrate(command)
        })
        let clientConnect = DiscoveryClient.makeClientConnect(
            deviceName: "OXRSys visionOS",
            refreshRateHz: UInt32(refreshRateHz),
            clientCapabilities: ClientCapabilityFlags.tenBitEncoding | ClientCapabilityFlags.foveatedEncoding |
                ClientCapabilityFlags.controlReplies
        )
        trackingSender.connect(serverIP: serverAddress)
        rememberedConnectedServer = false

        controlChannel.sendClientConnect(clientConnect)
        pendingClientConnect = clientConnect
        lastClientConnectSentNs = VideoReceiver.monotonicNs()
        connectionState = .streaming
        connectedAtNs = lastClientConnectSentNs
        streamPresentationState.set(true)
        startStatsTimer()
        statusText = "Waiting for video from \(connectedServerName)…"
    }

    private var peerLinkStreamingStatus: String {
        if let peerLinkInterfaceName {
            return "Streaming from \(connectedServerName) via AWDL (\(peerLinkInterfaceName))"
        }
        return "Streaming from \(connectedServerName) via AWDL"
    }

    private static let awdlFallbackWarning =
        "AWDL unavailable. If you use Mac Virtual Display, check that it’s connected. OXRSys can connect over your local network."

    /// Re-enter the immersive view from the menu while already connected (server already found).
    func enterImmersiveSpace(automatically: Bool = false) {
        guard connectionState == .ready, immersiveSpaceState == .closed else { return }
        preservedImmersiveCloseStatusText = nil
        immersiveOpenRetry?.cancel()
        immersiveOpenRetry = nil
        retryAutomaticImmersionOnError = automatically
        // Recreate tracking providers before reopening so head tracking resumes — the previous
        // providers stopped when the immersive space closed and can't be re-run.
        trackingManager.prepareForNewSession()
        wantsImmersiveSpace = true
        requestPresentationSync()
    }

    func disconnectAndDismissImmersive() async {
        // Close the space before tearing the session down, and go through the same serialized
        // path as every other transition — dismissing here independently could overlap with a
        // sync already in flight.
        wantsImmersiveSpace = false
        await synchronizePresentationState()
        disconnect()
    }

    func registerPresentationActions(_ actions: PresentationActions) {
        presentationActions = actions
        if presentationSyncPending || needsPresentationSync {
            requestPresentationSync()
        }
    }

    func controlWindowDidAppear(actions: PresentationActions) {
        openControlWindowCount += 1
        isRestoringControlWindow = false
        presentationActions = actions
        // If the control window finished opening only after we already re-entered immersion with
        // the window hidden, dismiss it so it does not linger over the stream.
        if shouldRestoreControlWindowOnImmersiveClose &&
            immersiveSpaceState == .open &&
            shouldBeImmersed &&
            !keepControlWindowVisibleInImmersive {
            actions.dismissWindow(id: controlWindowID)
            return
        }
        shouldRestoreControlWindowOnImmersiveClose = false
        if presentationSyncPending || needsPresentationSync {
            requestPresentationSync()
        }
    }

    func controlWindowDidDisappear() {
        openControlWindowCount = max(0, openControlWindowCount - 1)
        // Keep the status window open during an active immersive session unless the user chose
        // to hide it. Outside immersion (immersiveSpaceState == .closed), closing with X must
        // close cleanly without force-reopening the window.
        guard openControlWindowCount == 0,
              !isAppInBackground,
              immersiveSpaceState != .closed,
              wantsImmersiveSpace,
              connectionState == .streaming || connectionState == .ready,
              keepControlWindowVisibleInImmersive,
              let openWindow = presentationActions?.openWindow else { return }
        isRestoringControlWindow = true
        openWindow(id: controlWindowID)
    }

    private var shouldBeImmersed: Bool {
        wantsImmersiveSpace && (connectionState == .ready || connectionState == .streaming)
    }

    private var needsPresentationSync: Bool {
        shouldBeImmersed ? (immersiveSpaceState == .closed) : (immersiveSpaceState != .closed)
    }

    func requestPresentationSync() {
        if isSynchronizingPresentation {
            presentationSyncPending = true
            return
        }
        Task { @MainActor [weak self] in
            await self?.synchronizePresentationState()
        }
    }

    /// Drives the immersive space and control window from the model's intent (`wantsImmersiveSpace`)
    /// rather than raw connection state, so exiting via the Digital Crown returns to the menu
    /// instead of auto re-entering.
    func synchronizePresentationState() async {
        if isSynchronizingPresentation {
            presentationSyncPending = true
            return
        }
        isSynchronizingPresentation = true
        defer { isSynchronizingPresentation = false }

        repeat {
            presentationSyncPending = false
            await applyPresentationState()
        } while presentationSyncPending
    }

    private func applyPresentationState() async {
        guard let actions = presentationActions else { return }

        if shouldBeImmersed {
            guard immersiveSpaceState == .closed else { return }
            let presentationID = beginImmersivePresentation()
            switch await actions.openImmersiveSpace(id: immersiveSpaceID) {
            case .opened:
                immersiveSpaceDidOpen(presentationID: presentationID)
                // State may have changed while openImmersiveSpace was awaiting (e.g. a
                // disconnect or cancellation); only hide the window if we are still immersed.
                if shouldBeImmersed && immersiveSpaceState == .open {
                    hideControlWindowIfNeeded()
                } else {
                    presentationSyncPending = true
                }
            case .userCancelled:
                immersiveSpaceDidClose(presentationID: presentationID)
            case .error:
                immersiveSpaceOpenFailed(presentationID: presentationID)
            @unknown default:
                immersiveSpaceDidClose(presentationID: presentationID)
            }
        } else {
            guard immersiveSpaceState != .closed else { return }
            let presentationID = immersivePresentationID
            immersiveSpaceState = .inTransition
            // Open the window first: visionOS terminates an app that is left without any scene.
            restoreControlWindowIfNeeded()
            await actions.dismissImmersiveSpace()
            immersiveSpaceDidClose(presentationID: presentationID)
        }
    }

    private func hideControlWindowIfNeeded() {
        guard !keepControlWindowVisibleInImmersive else { return }
        shouldRestoreControlWindowOnImmersiveClose = true
        isRestoringControlWindow = false
        presentationActions?.dismissWindow(id: controlWindowID)
    }

    private func restoreControlWindowIfNeeded() {
        guard !isAppInBackground,
              !isRestoringControlWindow,
              shouldRestoreControlWindowOnImmersiveClose || openControlWindowCount == 0,
              let openWindow = presentationActions?.openWindow else { return }
        shouldRestoreControlWindowOnImmersiveClose = false
        isRestoringControlWindow = true
        openWindow(id: controlWindowID)
    }

    func disconnect(
        userInitiated: Bool = true,
        keepSelectedServer: Bool = false,
        statusText overrideStatusText: String? = nil
    ) {
        if userInitiated {
            shouldAutoReconnect = false
            routeWarning = nil
        }
        preservedImmersiveCloseStatusText = nil
        let hadStream = connectedAtNs != 0
        connectedAtNs = 0
        trackingStartupNotice?.cancel()
        trackingStartupNotice = nil
        immersiveOpenRetry?.cancel()
        immersiveOpenRetry = nil
        retryAutomaticImmersionOnError = false
        enterAfterClosing = false
        pendingClientConnect = nil
        lastDecodedFrames = 0
        lastDecodeProgressNs = 0
        lastPacketsReceived = 0
        lastPacketProgressNs = 0
        streamPresentationState.set(false)
        stopTracking()
        stopStatsTimer()
        videoReceiver.stop()
        trackingSender.disconnect()
        // Let the server end the session now instead of waiting out its tracking timeout, so it
        // returns to discovery and can answer this client's next request immediately.
        if hadStream { controlChannel.sendGoodbye() }
        controlChannel.disconnect()
        decoder.invalidate()
        discovery.stop()
        pendingWiFiConnect?.cancel()
        pendingWiFiConnect = nil
        pendingWiFiServer = nil
        if !keepSelectedServer { streamsOverPeerLink = false }
        // After the goodbye, which the link forwards before it closes. A lost connection keeps the
        // link, which reconnects on its own while discovery runs again.
        if userInitiated {
            stopPeerLink()
        }
        latencyReporter.reset()

        wantsImmersiveSpace = false
        connectionState = keepSelectedServer ? .ready : .disconnected
        if !keepSelectedServer {
            usesDirectServerAddress = false
            discoveredServer = nil
        }
        framesDecoded = 0
        isTrackingActive = false
        stats = StreamStats()
        lastControllerPressAt = nil
        previousControllerButtons = 0
        resetControllerIndicators()
        if let overrideStatusText {
            statusText = overrideStatusText
        } else if keepSelectedServer {
            statusText = hadStream ? "Enter Immersive to resume streaming." : "Enter Immersive to start streaming."
        } else {
            statusText = "Find your Mac or connect by address"
        }
        pixelBufferState.set(nil, presentationTimeNs: 0, decodeTimeNs: 0)
        keyframeRecoveryState.reset()
        renderPoseReprojector.reset()
        foveationState.set(FoveationShaderParams())
        postFXState.setSharpen(0)
        if immersiveSpaceState != .closed {
            requestPresentationSync()
        }
    }

    /// Foveated-encoding parameters for the fragment shader's inverse warp. Passthrough unless the
    /// server is sending a foveated stream.
    nonisolated func foveationParams() -> FoveationShaderParams {
        foveationState.get()
    }

    /// Current headset sharpening strength (0–1) for the renderer's post-process pass.
    nonisolated func sharpenStrength() -> Float {
        postFXState.sharpenValue()
    }

    /// Sharpening strength (0–1) the server requested via its Home config, carried in the announce
    /// as a percent. Defaults to 0 (off) for older servers that leave the field zero.
    nonisolated private static func sharpenStrength(from announce: ServerAnnounce) -> Float {
        Float(min(announce.clientSharpeningPercent, 100)) / 100.0
    }

    /// Builds the inverse-AADT shader parameters from the server announce so the un-warp matches
    /// the server's encoded layout. Passthrough unless the client opted in and the server is
    /// actually foveating (edge ratios > 1).
    nonisolated private static func foveationParams(announce: ServerAnnounce,
                                                    enabled: Bool) -> FoveationShaderParams {
        var params = FoveationShaderParams()
        let serverFoveating = (announce.serverFeatures & ServerFeatureFlags.foveatedEncoding) != 0
        let edgeX = announce.foveationEdgeRatioX
        let edgeY = announce.foveationEdgeRatioY
        guard enabled, serverFoveating, edgeX > 1, edgeY > 1 else { return params }

        let renderW = Float(max(announce.renderWidth / 2, 1))
        let renderH = Float(max(announce.renderHeight, 1))
        let encodedFullW = announce.encodedWidth > 0 ? announce.encodedWidth : announce.renderWidth
        let encodedFullH = announce.encodedHeight > 0 ? announce.encodedHeight : announce.renderHeight
        let encW = Float(max(encodedFullW / 2, 1))
        let encH = Float(max(encodedFullH, 1))

        func activeRatio(_ target: Float, _ encoded: Float, _ centerSize: Float, _ edgeRatio: Float) -> Float {
            guard target > 0, encoded > 0, edgeRatio > 1 else { return 1 }
            let scale = centerSize + (1 - centerSize) / edgeRatio
            return min(max(scale * target / encoded, 0.0001), 1)
        }

        params.enabled = 1
        params.centerSize = SIMD2<Float>(announce.foveationCenterSizeX, announce.foveationCenterSizeY)
        params.centerShift = SIMD2<Float>(announce.foveationCenterShiftX, announce.foveationCenterShiftY)
        params.edgeRatio = SIMD2<Float>(edgeX, edgeY)
        params.eyeSizeRatio = SIMD2<Float>(
            activeRatio(renderW, encW, announce.foveationCenterSizeX, edgeX),
            activeRatio(renderH, encH, announce.foveationCenterSizeY, edgeY)
        )
        return params
    }

    func requestKeyframe() {
        controlChannel.requestKeyframe()
    }

    /// The app is no longer visible: end the session (sending the goodbye) rather than leave the
    /// server streaming to a client that cannot show it.
    func appDidEnterBackground() {
        isAppInBackground = true
        guard connectionState != .disconnected else { return }
        resumeDiscoveryOnForeground = shouldAutoReconnect
        disconnect(userInitiated: false)
        stopPeerLink()
        statusText = "Paused while in the background"
    }

    /// Back in the foreground: search again, which also asks the remembered server directly.
    func appDidBecomeActive() {
        isAppInBackground = false
        isRestoringControlWindow = false
        if openControlWindowCount == 0 && immersiveSpaceState == .closed && !shouldBeImmersed &&
            shouldRestoreControlWindowOnImmersiveClose {
            restoreControlWindowIfNeeded()
        }
        guard resumeDiscoveryOnForeground else { return }
        resumeDiscoveryOnForeground = false
        startDiscovery()
    }

    func beginImmersivePresentation() -> UInt64 {
        immersivePresentationID &+= 1
        immersiveSpaceState = .inTransition
        return immersivePresentationID
    }

    func immersiveSpaceDidOpen(presentationID: UInt64) {
        guard immersivePresentationID == presentationID else { return }
        retryAutomaticImmersionOnError = false
        immersiveSpaceState = .open
        guard connectionState == .ready, wantsImmersiveSpace else { return }
        statusText = "Starting headset tracking…"
        trackingManager.start()
        #if targetEnvironment(simulator)
        // The simulator can exercise the network session without a physical tracked headset.
        startStreaming()
        #else
        trackingStartupNotice = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled, let self, self.immersivePresentationID == presentationID,
                  self.connectionState == .ready, self.wantsImmersiveSpace else { return }
            self.statusText = "Waiting for headset tracking. Check tracking permission or return to the menu to retry."
        }
        #endif
    }

    func immersiveSpaceDidClose(presentationID: UInt64) {
        guard immersivePresentationID == presentationID, immersiveSpaceState != .closed else { return }
        let shouldReenter = enterAfterClosing
        enterAfterClosing = false
        let preservedStatus = preservedImmersiveCloseStatusText
        preservedImmersiveCloseStatusText = nil
        immersiveSpaceState = .closed
        wantsImmersiveSpace = false
        restoreControlWindowIfNeeded()
        if connectionState == .ready || connectionState == .streaming {
            disconnect(userInitiated: false, keepSelectedServer: true, statusText: preservedStatus)
            if shouldReenter {
                enterImmersiveSpace(automatically: true)
            }
        }
    }

    func immersiveSpaceOpenFailed(presentationID: UInt64) {
        guard immersivePresentationID == presentationID,
              immersiveSpaceState == .inTransition else { return }
        let shouldRetry = retryAutomaticImmersionOnError && wantsImmersiveSpace
        immersiveSpaceDidClose(presentationID: presentationID)
        guard connectionState == .ready, !wantsImmersiveSpace else { return }
        guard shouldRetry else {
            statusText = "Couldn’t open the immersive view. Select Enter Immersive to try again."
            return
        }
        statusText = "Retrying immersive entry…"
        // After a runtime restart, visionOS may still be releasing the previous space.
        // Retry an automatic request once, and let an explicit cancellation return to the menu.
        immersiveOpenRetry = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self, self.immersivePresentationID == presentationID,
                  self.connectionState == .ready, self.immersiveSpaceState == .closed,
                  !self.wantsImmersiveSpace else { return }
            self.enterImmersiveSpace()
        }
    }

    /// Read by the render loop every frame. False while disconnected or between a dropped
    /// connection and the next one, when the ARKit providers are stopped and there is nothing to
    /// draw — the renderer idles instead of presenting drawables the compositor discards.
    nonisolated func isPresentingStream() -> Bool {
        streamPresentationState.isActive()
    }

    private func stopTracking() {
        trackingManager.stop()
        isTrackingActive = false
    }

    private func startStatsTimer() {
        stopStatsTimer()
        lastStatsTimeNs = VideoReceiver.monotonicNs()
        lastDeliveredFrames = videoReceiver.framesDelivered
        lastDecodedFrames = framesDecoded
        lastDecodeProgressNs = lastStatsTimeNs

        statsTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshStats()
            }
        }
    }

    private func stopStatsTimer() {
        statsTimer?.invalidate()
        statsTimer = nil
    }

    /// Mirrors the Android client's watchdogs: if video never arrives after connecting, or stops
    /// arriving mid-session (the server app quit, the runtime stopped, the link dropped), drop the
    /// connection and go back to discovery instead of sitting on a frozen frame.
    private func checkStreamHealth() {
        guard connectionState == .streaming else { return }
        let now = VideoReceiver.monotonicNs()

        // Is the link alive, independent of whether whole frames are completing? Wi-Fi radio
        // contention drops packets in bursts — losing most of a frame's packets for seconds at a
        // time — and while that lasts no frame reassembles even though the server is streaming
        // normally. Treating that as a dead server tore down a working connection and reconnected
        // straight back into the same conditions, which is worse than riding the loss out.
        let packets = videoReceiver.packetsReceived
        if packets != lastPacketsReceived {
            lastPacketsReceived = packets
            lastPacketProgressNs = now
        }
        // A StreamIdle or ConnectResult from the server also shows the link is alive.
        let replies = controlChannel.serverReplies()
        let linkAlive = (lastPacketProgressNs != 0 && now - lastPacketProgressNs < 2_000_000_000) ||
            replies.answered(withinNs: 2_000_000_000, nowNs: now)

        // Until the first video packet arrives, resend ClientConnect on every 500 ms health tick
        // until the server answers, every 3 s after it refused, and not at all once it accepted.
        // The server treats a repeat from the same address as the same client.
        if let clientConnect = pendingClientConnect {
            if packets != 0 {
                pendingClientConnect = nil
            } else if replies.shouldResendClientConnect(lastSentNs: lastClientConnectSentNs, nowNs: now) {
                controlChannel.sendClientConnect(clientConnect)
                lastClientConnectSentNs = now
            }
        }

        if videoReceiver.framesDelivered == 0 {
            // Bounded: after 10 s without any video or server reply, go back to discovery.
            if connectedAtNs != 0, now - connectedAtNs > 10_000_000_000, !linkAlive,
               !replies.answered(withinNs: 10_000_000_000, nowNs: now) {
                handleConnectionLost(reason: "No video from the server")
            }
            return
        }

        let lastFrameNs = videoReceiver.lastFrameDeliveryTimeNs
        if lastFrameNs != 0, now - lastFrameNs > 2_000_000_000 {
            guard linkAlive else {
                handleConnectionLost(reason: "Server stopped streaming")
                return
            }
            // The app submits no frames, so no keyframe can help.
            if replies.isWaitingForApp(nowNs: now) {
                return
            }
            // Packets are arriving but nothing reassembles: ask for a keyframe so recovery does
            // not have to wait for the server's own interval, and keep the session. Share the
            // decoder's cooldown so a long stall does not send a request on every tick.
            if keyframeRecoveryState.shouldRequestKeyframeNow(
                now: UInt64(now),
                cooldownNs: keyframeRequestCooldownNs
            ) {
                controlChannel.requestKeyframe(reason: KeyframeReason.streamRecovery.rawValue)
            }
            return
        }

        // Video is still arriving but nothing is coming out of the decoder. VideoDecoder rebuilds
        // its own session when VideoToolbox kills it, so allow a few seconds for that to take
        // hold; if frames still never appear the pipeline is wedged and only a fresh connection
        // (new decoder, new ARKit session) recovers it. Without this the headset sat on a frozen
        // frame for as long as the server kept sending.
        if framesDecoded != lastDecodedFrames {
            if !rememberedConnectedServer {
                rememberedConnectedServer = true
                // The relay address says nothing about where the runtime is on Wi-Fi.
                if !streamsOverPeerLink {
                    UserDefaults.standard.set(connectedServerAddress, forKey: Self.lastStreamingServerPreferenceKey)
                }
            }
            lastDecodedFrames = framesDecoded
            lastDecodeProgressNs = now
            return
        }
        if lastDecodeProgressNs != 0, now - lastDecodeProgressNs > 5_000_000_000 {
            handleConnectionLost(reason: "Video stopped decoding")
        }
    }

    /// Tear the session down and start looking for a server again. Distinct from a user-initiated
    /// disconnect, which stays disconnected.
    private func handleConnectionLost(reason: String) {
        guard connectionState == .ready || connectionState == .streaming else { return }
        print("[Connection] lost: \(reason)")
        // A provider or runtime may close the old space before discovery reports the loss.
        // The saved preference still applies to the next session.
        let resumeImmersive = wantsImmersiveSpace || enterAfterClosing || autoEnterImmersiveOnConnect
        disconnect(userInitiated: false)
        statusText = reason
        if shouldAutoReconnect {
            startDiscovery(reconnectReason: reason, autoEnter: resumeImmersive)
        }
    }

    private func refreshStats() {
        checkStreamHealth()
        guard connectionState == .streaming else { return }

        stats.packetsReceived = videoReceiver.packetsReceived
        stats.framesDelivered = videoReceiver.framesDelivered
        stats.framesDropped = videoReceiver.framesDropped
        stats.totalFramesSeen = videoReceiver.totalFramesSeen
        stats.decodeErrors = decoder.totalDecodeErrors

        let now = VideoReceiver.monotonicNs()
        let deltaNs = now - lastStatsTimeNs
        if deltaNs > 0 {
            let deltaFrames = videoReceiver.framesDelivered - lastDeliveredFrames
            stats.deliveryFps = Double(deltaFrames) * 1_000_000_000.0 / Double(deltaNs)
            lastStatsTimeNs = now
            lastDeliveredFrames = videoReceiver.framesDelivered
        }

        // While video has stopped but the session is kept (burst loss), say so. The immersive
        // view shows the same state as a dimmed frame with a pulsing ring.
        let stalled = now - lastDecodeProgressNs > 500_000_000
        statusText = controlChannel.serverReplies().streamStatusText(
            serverName: connectedServerName, nowNs: now, hasDecodedVideo: framesDecoded > 0,
            videoStalled: stalled, streamingStatus: streamingStatusText
        )
    }

    /// The server says the OpenXR app submits no frames, so a stale frame is waiting, not
    /// reconnecting.
    nonisolated func isServerWaitingForApp() -> Bool {
        controlChannel.serverReplies().isWaitingForApp(nowNs: VideoReceiver.monotonicNs())
    }

    nonisolated func currentPixelBuffer() -> CVPixelBuffer? {
        pixelBufferState.get()
    }

    /// The displayed frame and its presentation timestamp, snapshotted together so the renderer
    /// reprojects that exact frame with the render pose that belongs to it.
    nonisolated func currentFrame() -> (pixelBuffer: CVPixelBuffer?, presentationTimeNs: Int64, decodeTimeNs: Int64) {
        pixelBufferState.getWithTimestamp()
    }

    /// Called by the renderer whenever a decoded frame is drawn (fresh or reused), carrying
    /// decode-to-photon latency / frame age and reprojection telemetry for the server's pose
    /// prediction horizon and ABR controller.
    nonisolated func noteFrameDisplayed(
        displayLatencyMs: Double,
        isReusedFrame: Bool = false,
        reprojected: Bool = false,
        usedRenderPoseFallback: Bool = false
    ) {
        latencyReporter.noteFrameDisplayed(
            displayLatencyMs: displayLatencyMs,
            isReusedFrame: isReusedFrame,
            reprojected: reprojected,
            usedRenderPoseFallback: usedRenderPoseFallback,
            nowNs: VideoReceiver.monotonicNs(),
            controlChannel: controlChannel
        )
    }

    /// The head pose the frame with this presentation timestamp was rendered for, along with
    /// whether a recent monotone fallback was used instead of an exact timestamp match.
    nonisolated func selectRenderPose(
        forPresentationTimeNs presentationTimeNs: Int64,
        decodeTimeNs: Int64,
        nowNs: Int64
    ) -> RenderPoseReprojector.Selection? {
        renderPoseReprojector.selectPose(
            forPresentationTimeNs: presentationTimeNs,
            decodeTimeNs: decodeTimeNs,
            nowNs: nowNs,
            isRecovering: decoder.isRecovering
        )
    }

    /// Called when the renderer measures a new display refresh interval.
    func noteDisplayRefreshInterval(nanoseconds: Int64) {
        trackingManager.setSampleInterval(nanoseconds: Int(nanoseconds))
    }

    /// The render pose recorded for exactly this frame regardless of its age, for the
    /// rotation-only warp that keeps a stale frame world-locked.
    nonisolated func exactRenderPose(forPresentationTimeNs presentationTimeNs: Int64) -> RenderPose? {
        renderPoseReprojector.exactPose(forPresentationTimeNs: presentationTimeNs)
    }

    /// Called from the render loop with the device's real per-eye FOV (radians, OpenXR
    /// signed angles) and IPD, forwarded to the runtime so it renders the matching frustum.
    nonisolated func updateEyeProjection(fovAngles: SIMD4<Float>, ipd: Float) {
        eyeProjectionState.set(fovAngles: fovAngles, ipd: ipd)
    }

    private static func isLinkLocalIPv4(_ address: String) -> Bool {
        address.hasPrefix("169.254.")
    }

    private func resolvedServerAddress(for server: DiscoveredServer) -> String {
        if usesDirectServerAddress {
            return server.address
        }
        #if targetEnvironment(simulator)
        return "127.0.0.1"
        #else
        return server.address
        #endif
    }

    nonisolated private static func populateHand(
        _ hand: VisionHandState,
        joints: inout HandJointData,
        orientations: inout HandJointOrientationData,
        validMask: inout UInt32
    ) -> Bool {
        var mask: UInt32 = 0
        for index in 0..<OXRProtocol.handJointCount {
            let bit = UInt32(1) << UInt32(index)
            let isValid = (hand.validMask & bit) != 0 &&
                index < hand.joints.count &&
                index < hand.jointOrientations.count
            if isValid {
                mask |= bit
                let joint = hand.joints[index]
                let radius = index < hand.jointRadii.count ? hand.jointRadii[index] : 0.01
                joints.setJoint(
                    index: index,
                    x: joint.x,
                    y: joint.y,
                    z: joint.z,
                    radius: radius
                )
                orientations.setPackedOrientation(
                    index: index,
                    packed: packSmallestThreeQuaternion(hand.jointOrientations[index])
                )
            } else {
                joints.setJoint(index: index, x: 0, y: 0, z: 0, radius: 0)
                orientations.setPackedOrientation(index: index, packed: 0)
            }
        }
        validMask = mask
        return mask != 0
    }

    nonisolated private static func nanoseconds(from time: CMTime) -> Int64 {
        guard time.isValid else { return 0 }
        return CMTimeConvertScale(time, timescale: 1_000_000_000, method: .default).value
    }
}
