// SPDX-License-Identifier: MPL-2.0

import ARKit
import Foundation
import GameController
import OXRSysStreaming
import QuartzCore
import simd
import Spatial

/// Orientation correction for emulated (hand-derived) controller poses. The hand frame points
/// +Z toward the fingertips, opposite the OpenXR grip pose's forward (−Z), so an uncorrected
/// controller can appear to point the wrong way. `.meta` applies the flip that matches Touch.
enum ControllerOrientationLayout: String, CaseIterable, Sendable {
    case khronos
    case meta

    var correction: simd_quatf {
        switch self {
        case .khronos:
            return simd_quatf(ix: 0, iy: 0, iz: 0, r: 1) // identity (raw hand frame)
        case .meta:
            return simd_quatf(angle: .pi, axis: SIMD3<Float>(0, 1, 0)) // 180° yaw flip
        }
    }
}

struct VisionHandState: Sendable {
    let wristPosition: SIMD3<Float>
    let wristRotation: simd_quatf
    let joints: [SIMD3<Float>]
}

struct VisionControllerState: Sendable {
    let position: SIMD3<Float>
    let orientation: simd_quatf
    let buttonState: UInt32
    let trigger: Float
    let grip: Float
    let thumbstick: SIMD2<Float>
    /// Pointer ("aim") pose, when the accessory publishes a distinct aim location. nil leaves the
    /// packet's aim fields unset so the runtime falls back to the grip pose.
    var aimPosition: SIMD3<Float>? = nil
    var aimOrientation: simd_quatf? = nil
}

private struct TrackedControllerPose {
    let position: SIMD3<Float>
    let orientation: simd_quatf
    var aimPosition: SIMD3<Float>?
    var aimOrientation: simd_quatf?
}

struct VisionTrackingSnapshot: Sendable {
    var position: SIMD3<Float> = .zero
    var orientation: simd_quatf = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    /// Measured head velocities (world frame, m/s and rad/s) from consecutive ARKit samples.
    /// The runtime prefers these over its own finite differencing of received UDP poses for
    /// bounded pose prediction; angular velocity uses the pre-multiply convention it applies.
    var linearVelocity: SIMD3<Float> = .zero
    var angularVelocity: SIMD3<Float> = .zero
    var linearVelocityValid = false
    var angularVelocityValid = false
    var timestampNs: Int64 = 0
    var isTracking = false
    var leftHand: VisionHandState?
    var rightHand: VisionHandState?
    var leftController: VisionControllerState?
    var rightController: VisionControllerState?
}

final class VisionTrackingManager: @unchecked Sendable {
    // ARKit sessions and data providers are single-use: once a provider stops (e.g. the
    // immersive space closes) the same instance can't be re-run — it returns no anchors.
    // These are recreated by `prepareForNewSession()` before each (re)entry so reconnecting
    // gets live tracking instead of a permanently-stopped provider.
    private var session = ARKitSession()
    private(set) var worldTracking = WorldTrackingProvider()
    private var handTracking = HandTrackingProvider()
    private let queue = DispatchQueue(label: "oxr.visionos.tracking", qos: .userInteractive)

    // Bumped on every teardown. An in-flight `runSession` captures the generation it started
    // under and re-checks it after each await, so a session start that was superseded by a
    // reconnect can never run its stale provider array against the new session.
    private var sessionGeneration: UInt64 = 0
    private var runTask: Task<Void, Never>?
    private var sampleTimer: DispatchSourceTimer?
    /// Tracking sample period: the display's measured refresh interval once the renderer has
    /// reported it, 90 Hz until then. Read and written on `queue`.
    private var sampleIntervalNs = 11_111_111
    private var running = false
    /// The last head pose sent, repeated while ARKit has no device anchor (the immersive view is
    /// paused) so the server keeps the session instead of timing the headset out.
    private var lastSnapshot: VisionTrackingSnapshot?
    private var accessoryTrackingProvider: Any?
    private var accessoryAnchorLogCounter = 0
    // Last logged input signature per hand ([0]=left, [1]=right), so presses print on change
    // rather than on a timer that would usually miss them.
    private var lastLoggedControllerInput: [String] = ["", ""]
    /// Each hand's last controller input; a controller publishes a new state only when it changes.
    private var lastControllerInput = [SpatialControllerSupport.Input(), SpatialControllerSupport.Input()]
    private var lastTrackedControllerPose: [TrackedControllerPose?] = [nil, nil]
    /// The spatial controllers the running accessory provider was built from, or nil while a
    /// session start is still building it. A different set means a controller paired or left.
    private var trackedSpatialControllers: [GCController]?
    // Accessory anchors from the provider's async update stream, kept fresh per hand ([0]=left,
    // [1]=right). AccessoryTrackingProvider.latestAnchors does NOT update with the controller — it
    // returns the anchor captured at connect — so (unlike hand tracking) the live pose must come
    // from consuming anchorUpdates and predicting the stored anchor to the frame time.
    private let accessoryAnchorLock = NSLock()
    private var storedAccessoryAnchors: [AccessoryAnchor?] = [nil, nil]
    private var accessoryConsumeTask: Task<Void, Never>?
    private var lastHeadOrientation: simd_quatf?

    private var headVelocityEstimator = TrackingVelocityEstimator()

    // Controller emulation from hands / gamepad. All access is on `queue` (with sampleTracking).
    private var gestureEmulator = HandGestureEmulator()
    private var gestureEmulationEnabled = false
    // Compatibility mode: hand poses + a connected gamepad (e.g. Xbox) emulate Touch controllers.
    // Takes priority over gesture emulation when a gamepad is present.
    private var controllerCompatibilityEnabled = false
    private var controllerLayout: ControllerOrientationLayout = .meta

    var onTrackingUpdate: (@Sendable (VisionTrackingSnapshot) -> Void)?

    /// One-time launch probe, logged via NSLog (unified log, so it can be streamed off the device
    /// without an Xcode debug session) to show the spatial-controller failure stage directly:
    /// whether accessory tracking is supported at all, and whether GameController surfaces the
    /// Sense controllers as spatial. Runs at app launch — no streaming/immersive flow required.
    nonisolated(unsafe) private static var launchDiagnosticsStarted = false
    static func logLaunchDiagnostics() {
        guard !launchDiagnosticsStarted else { return }
        launchDiagnosticsStarted = true
        func dump(_ tag: String) {
            let all = GCController.controllers()
            NSLog("[SpatialDiag] \(tag): GCController.controllers()=\(all.count)")
            for c in all {
                var spatial = false
                if #available(visionOS 26.0, *) { spatial = c.productCategory == GCProductCategorySpatialController }
                NSLog("[SpatialDiag]   '\(c.vendorName ?? "?")' category='\(c.productCategory)' spatial=\(spatial)")
            }
        }
        if #available(visionOS 26.0, *) {
            NSLog("[SpatialDiag] AccessoryTrackingProvider.isSupported=\(AccessoryTrackingProvider.isSupported)")
        } else {
            NSLog("[SpatialDiag] visionOS < 26: accessory tracking unavailable")
        }
        // visionOS 27 added GCSpatialAccessory, a separate GCDevice class with its own discovery
        // array and its own connect/disconnect notifications. If spatial controllers now surface
        // there instead of in GCController.controllers(), every lookup keyed on GCController goes
        // quiet — no accessory provider, no tracking, no buttons — with nothing logged, because an
        // empty controller list is indistinguishable from "nothing is paired". Dump both lists so
        // one run says which side the hardware is actually on.
        func dumpSpatial(_ tag: String) {
            guard #available(visionOS 27.0, *) else { return }
            let accessories = GCSpatialAccessory.spatialAccessories
            NSLog("[SpatialDiag] \(tag): GCSpatialAccessory.spatialAccessories=\(accessories.count)")
            for accessory in accessories {
                NSLog("[SpatialDiag]   '\(accessory.vendorName ?? "?")' productCategory='\(accessory.productCategory)' input=\(accessory.input != nil)")
            }
        }

        dump("launch")
        dumpSpatial("launch")
        NotificationCenter.default.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { _ in dump("didConnect") }
        NotificationCenter.default.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { _ in dump("didDisconnect") }
        if #available(visionOS 27.0, *) {
            NotificationCenter.default.addObserver(forName: .GCSpatialAccessoryDidConnect, object: nil, queue: .main) { _ in dumpSpatial("spatialDidConnect") }
            NotificationCenter.default.addObserver(forName: .GCSpatialAccessoryDidDisconnect, object: nil, queue: .main) { _ in dumpSpatial("spatialDidDisconnect") }
        }
    }

    /// Enable hand-gesture controller emulation (pinch/curl → buttons/trigger/grip, wrist → pose).
    func setGestureEmulationEnabled(_ enabled: Bool) {
        queue.async { [self] in gestureEmulationEnabled = enabled }
    }

    /// Enable hands+gamepad compatibility mode (hand pose + gamepad buttons emulate Touch).
    func setControllerCompatibilityEnabled(_ enabled: Bool) {
        queue.async { [self] in controllerCompatibilityEnabled = enabled }
    }

    /// Select the emulated-controller orientation layout.
    func setControllerLayout(_ layout: ControllerOrientationLayout) {
        queue.async { [self] in controllerLayout = layout }
    }

    func start() {
        queue.async { [self] in
            guard !running else { return }
            running = true

            let generation = sessionGeneration
            runTask = Task { [weak self] in
                await self?.runSession(generation: generation)
            }

            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            timer.schedule(deadline: .now(), repeating: .nanoseconds(sampleIntervalNs), leeway: .microseconds(500))
            timer.setEventHandler { [weak self] in
                self?.sampleTracking()
            }
            sampleTimer = timer
            timer.resume()
        }
    }

    /// Sample tracking once per display refresh: visionOS changes the rate on its own.
    func setSampleInterval(nanoseconds: Int) {
        queue.async { [self] in
            guard nanoseconds != sampleIntervalNs else { return }
            sampleIntervalNs = nanoseconds
            sampleTimer?.schedule(deadline: .now(), repeating: .nanoseconds(nanoseconds), leeway: .microseconds(500))
            print("[VisionTracking] Sampling every \(Double(nanoseconds) / 1_000_000) ms")
        }
    }

    func stop() {
        queue.async { [self] in
            guard running else { return }
            tearDownLocked()
            print("[VisionTracking] Stopped")
        }
    }

    /// Recreate the ARKit session and data providers so the next `start()` runs on fresh,
    /// runnable instances. ARKit providers are single-use — reusing a stopped provider yields
    /// no anchors (no tracking) until the app is relaunched. Call on the main thread before
    /// (re)opening the immersive space so the renderer captures the new world-tracking provider.
    func prepareForNewSession() {
        queue.sync { [self] in
            tearDownLocked()
            session = ARKitSession()
            worldTracking = WorldTrackingProvider()
            handTracking = HandTrackingProvider()
        }
    }

    /// Stop the running session and cancel work. Must be called on `queue`.
    private func tearDownLocked() {
        running = false
        lastSnapshot = nil
        sessionGeneration &+= 1
        sampleTimer?.cancel()
        sampleTimer = nil
        runTask?.cancel()
        runTask = nil
        session.stop()
        accessoryConsumeTask?.cancel()
        accessoryConsumeTask = nil
        accessoryTrackingProvider = nil
        accessoryAnchorLock.lock()
        storedAccessoryAnchors = [nil, nil]
        accessoryAnchorLock.unlock()
        lastHeadOrientation = nil
        lastLoggedControllerInput = ["", ""]
        lastControllerInput = [SpatialControllerSupport.Input(), SpatialControllerSupport.Input()]
        lastTrackedControllerPose = [nil, nil]
        trackedSpatialControllers = nil
        SpatialControllerSupport.resetDiagnostics()
        headVelocityEstimator.reset()
        gestureEmulator.reset()
    }

    private func runSession(generation: UInt64) async {
        do {
            guard let (session, providers) = try await makeProviders(generation: generation) else {
                print("[VisionTracking] Discarding superseded session start")
                return
            }
            try await session.run(providers)
            guard isCurrent(generation) else {
                print("[VisionTracking] Discarding superseded session start")
                return
            }
            print("[VisionTracking] Started")
            if #available(visionOS 26.0, *) {
                let accessoryProvider = queue.sync { () -> AccessoryTrackingProvider? in
                    guard sessionGeneration == generation else { return nil }
                    return accessoryTrackingProvider as? AccessoryTrackingProvider
                }
                if let accessoryProvider {
                    let task: Task<Void, Never> = Task { [weak self] in
                        await self?.consumeAccessoryAnchors(accessoryProvider)
                    }
                    queue.sync {
                        guard sessionGeneration == generation else { return task.cancel() }
                        accessoryConsumeTask = task
                    }
                }
            }
        } catch {
            print("[VisionTracking] Failed to start: \(error)")
        }
    }

    private func isCurrent(_ generation: UInt64) -> Bool {
        queue.sync { sessionGeneration == generation }
    }

    /// Builds the provider set for one session start. Returns nil once a teardown has superseded
    /// this start: requesting authorization and constructing `Accessory(device:)` both suspend for
    /// long enough that a disconnect/reconnect can recreate the session and providers underneath
    /// us, and running the stale array against the new session leaves a dead provider inside a
    /// live one — which showed up as hand tracking reporting "provider is not running" for a whole
    /// session while world and accessory tracking worked.
    private func makeProviders(generation: UInt64) async throws
        -> (session: ARKitSession, providers: [any DataProvider])?
    {
        let snapshot = queue.sync { () -> (ARKitSession, WorldTrackingProvider, HandTrackingProvider)? in
            guard sessionGeneration == generation else { return nil }
            return (session, worldTracking, handTracking)
        }
        guard let (session, worldTracking, handTracking) = snapshot else { return nil }

        let authorizationTypes = Set(
            WorldTrackingProvider.requiredAuthorizations +
            (HandTrackingProvider.isSupported ? HandTrackingProvider.requiredAuthorizations : []) +
            accessoryAuthorizationTypes()
        )

        if !authorizationTypes.isEmpty {
            let statuses = await session.requestAuthorization(for: Array(authorizationTypes))
            for (type, status) in statuses {
                print("[VisionTracking] Authorization \(type): \(status)")
            }
        }
        guard isCurrent(generation) else { return nil }

        var providers: [any DataProvider] = [worldTracking]

        if HandTrackingProvider.isSupported {
            providers.append(handTracking)
        }

        if #available(visionOS 26.0, *),
           AccessoryTrackingProvider.isSupported,
           let accessoryProvider = await makeAccessoryTrackingProvider() {
            guard isCurrent(generation) else { return nil }
            queue.sync { accessoryTrackingProvider = accessoryProvider }
            providers.append(accessoryProvider)
        } else {
            guard isCurrent(generation) else { return nil }
            queue.sync { accessoryTrackingProvider = nil }
        }

        return (session, providers)
    }

    private func accessoryAuthorizationTypes() -> [ARKitSession.AuthorizationType] {
        if #available(visionOS 26.0, *), AccessoryTrackingProvider.isSupported {
            return AccessoryTrackingProvider.requiredAuthorizations
        }
        return []
    }

    private static func spatialControllers() -> [GCController] {
        GCController.controllers().filter { $0.productCategory == GCProductCategorySpatialController }
    }

    /// The accessory provider list is fixed when the session runs, so a controller that pairs or
    /// leaves mid-session needs the session run again with a rebuilt provider. World and hand
    /// tracking keep running. Must be called on `queue`.
    private func rerunSessionIfControllersChanged() {
        guard AccessoryTrackingProvider.isSupported,
              let tracked = trackedSpatialControllers,
              Set(Self.spatialControllers().map(ObjectIdentifier.init)) != Set(tracked.map(ObjectIdentifier.init))
        else { return }
        print("[VisionTracking] Spatial controllers changed; rebuilding accessory tracking")
        trackedSpatialControllers = nil
        accessoryConsumeTask?.cancel()
        accessoryConsumeTask = nil
        accessoryAnchorLock.lock()
        storedAccessoryAnchors = [nil, nil]
        accessoryAnchorLock.unlock()
        let generation = sessionGeneration
        runTask = Task { [weak self] in
            await self?.runSession(generation: generation)
        }
    }

    @available(visionOS 26.0, *)
    private func makeAccessoryTrackingProvider() async -> AccessoryTrackingProvider? {
        // Only spatial controllers (e.g. PSVR2 Sense) can be tracked as accessories; a regular
        // gamepad (Xbox) is not one, and Accessory(device:) would just throw for it.
        let controllers = Self.spatialControllers()
        queue.sync { trackedSpatialControllers = controllers }
        print("[VisionTracking] spatial controllers detected: \(controllers.count) "
              + "\(controllers.map { $0.vendorName ?? "?" })")
        guard !controllers.isEmpty else { return nil }

        var accessories: [Accessory] = []
        accessories.reserveCapacity(controllers.count)

        for controller in controllers {
            do {
                accessories.append(try await Accessory(device: controller))
            } catch {
                print("[VisionTracking] Failed to create accessory for controller \(controller.vendorName ?? "Unknown"): \(error)")
            }
        }

        guard !accessories.isEmpty else { return nil }
        print("[VisionTracking] Tracking \(accessories.count) accessory controllers")
        return AccessoryTrackingProvider(accessories: accessories)
    }

    /// Keep a fresh anchor per hand from the provider's async update stream. Required because
    /// `latestAnchors` does not update for accessories — without this the controller pose freezes
    /// at the connect pose. sampleTracking predicts these stored anchors to the frame time.
    @available(visionOS 26.0, *)
    private func consumeAccessoryAnchors(_ provider: AccessoryTrackingProvider) async {
        for await update in provider.anchorUpdates {
            let anchor = update.anchor
            guard let chirality = controllerHandedness(for: anchor) else { continue }
            let hand: Int
            switch chirality {
            case .left: hand = 0
            case .right: hand = 1
            default: continue
            }
            accessoryAnchorLock.lock()
            storedAccessoryAnchors[hand] = (update.event == .removed) ? nil : anchor
            accessoryAnchorLock.unlock()
        }
    }

    private func sampleTracking() {
        guard running else { return }
        rerunSessionIfControllersChanged()
        let timestamp = CACurrentMediaTime()
        guard let deviceAnchor = worldTracking.queryDeviceAnchor(atTimestamp: timestamp) else {
            headVelocityEstimator.reset()
            if let last = lastSnapshot {
                // Head pose only: no velocities, and no controllers or hands, whose missing
                // active flags keep the runtime's last valid poses.
                var held = VisionTrackingSnapshot(position: last.position, orientation: last.orientation)
                held.timestampNs = Int64(timestamp * 1_000_000_000)
                onTrackingUpdate?(held)
            }
            return
        }

        let transform = deviceAnchor.originFromAnchorTransform
        let position = SIMD3<Float>(
            transform.columns.3.x,
            transform.columns.3.y,
            transform.columns.3.z
        )

        let rotationMatrix = simd_float3x3(
            SIMD3<Float>(transform.columns.0.x, transform.columns.0.y, transform.columns.0.z),
            SIMD3<Float>(transform.columns.1.x, transform.columns.1.y, transform.columns.1.z),
            SIMD3<Float>(transform.columns.2.x, transform.columns.2.y, transform.columns.2.z)
        )

        let orientation = stabilized(
            simd_quatf(rotationMatrix),
            previous: lastHeadOrientation
        )
        lastHeadOrientation = orientation

        // Measure head velocity from consecutive ARKit samples on this steady timer — a far
        // cleaner signal than the server finite-differencing poses off jittery UDP arrival.
        let measuredVelocity = headVelocityEstimator.update(
            position: position, orientation: orientation, timestamp: timestamp,
            isTracking: deviceAnchor.isTracked
        )
        let linearVelocity = measuredVelocity?.linearVelocity ?? .zero
        let angularVelocity = measuredVelocity?.angularVelocity ?? .zero

        var snapshot = VisionTrackingSnapshot(
            position: position,
            orientation: orientation,
            linearVelocity: linearVelocity,
            angularVelocity: angularVelocity,
            linearVelocityValid: measuredVelocity != nil,
            angularVelocityValid: measuredVelocity != nil,
            timestampNs: Int64(timestamp * 1_000_000_000),
            isTracking: deviceAnchor.isTracked
        )

        let handAnchors = handTracking.latestAnchors
        if let leftHandAnchor = handAnchors.leftHand {
            snapshot.leftHand = makeHandState(from: leftHandAnchor)
        }
        if let rightHandAnchor = handAnchors.rightHand {
            snapshot.rightHand = makeHandState(from: rightHandAnchor)
        }

        if #available(visionOS 26.0, *),
           let accessoryProvider = accessoryTrackingProvider as? AccessoryTrackingProvider {
            accessoryAnchorLock.lock()
            let stored = storedAccessoryAnchors
            accessoryAnchorLock.unlock()

            // Predict each fresh anchor to the frame's timestamp (the instant the head pose is
            // queried for). The pose itself is read live via accessoryTransform().
            // Only a tracked anchor can be predicted; visionOS rejects an untracked one with
            // "A tracked input anchor must be supplied" on every sample, which floods the log
            // whenever a controller is set down or occluded. Fall back to the stored anchor.
            func predicted(_ anchor: AccessoryAnchor) -> AccessoryAnchor? {
                guard anchor.isTracked else { return nil }
                return accessoryProvider.predictAnchor(for: anchor, at: timestamp)
            }

            var leftPredicted = false
            if let leftAnchor = stored[0] {
                let prediction = predicted(leftAnchor)
                leftPredicted = prediction != nil
                snapshot.leftController = makeControllerState(from: prediction ?? leftAnchor, isLeftHand: true)
            }
            if let rightAnchor = stored[1] {
                snapshot.rightController = makeControllerState(from: predicted(rightAnchor) ?? rightAnchor, isLeftHand: false)
            }

            // Button/axis diagnostics, printed on change so a press is caught between the 2 s
            // pose logs. Poses streaming while every value here stays zero would place the break
            // in the input read rather than anywhere downstream.
            logControllerInputChange(snapshot.leftController, isLeftHand: true)
            logControllerInputChange(snapshot.rightController, isLeftHand: false)

            accessoryAnchorLogCounter += 1
            if accessoryAnchorLogCounter % 180 == 1 {  // ~2 s; a CHANGING Lpos means it is tracking
                let lp = snapshot.leftController?.position
                let state = stored[0].map { "\($0.trackingState) isTracked=\($0.isTracked)" } ?? "no-anchor"
                print("[VisionTracking] accessory L: \(state) predicted=\(leftPredicted) "
                      + "Lpos=\(lp.map { String(format: "(%.2f, %.2f, %.2f)", $0.x, $0.y, $0.z) } ?? "nil")")
            }
        }

        // Fill controllers for hands without a physical spatial controller. Compatibility mode
        // (hand pose + gamepad buttons) wins when a gamepad is connected; otherwise fall back to
        // gesture emulation. The hand skeleton is still sent alongside.
        let compatGamepad = controllerCompatibilityEnabled ? connectedGamepad() : nil
        if let compatGamepad {
            if snapshot.leftController == nil, let leftHand = snapshot.leftHand {
                snapshot.leftController = applyLayout(makeCompatibilityController(hand: leftHand, gamepad: compatGamepad, isLeft: true))
            }
            if snapshot.rightController == nil, let rightHand = snapshot.rightHand {
                snapshot.rightController = applyLayout(makeCompatibilityController(hand: rightHand, gamepad: compatGamepad, isLeft: false))
            }
        } else if gestureEmulationEnabled {
            if snapshot.leftController == nil, let leftHand = snapshot.leftHand {
                snapshot.leftController = applyLayout(gestureEmulator.emulate(from: leftHand, chirality: .left))
            }
            if snapshot.rightController == nil, let rightHand = snapshot.rightHand {
                snapshot.rightController = applyLayout(gestureEmulator.emulate(from: rightHand, chirality: .right))
            }
        }

        lastSnapshot = snapshot
        onTrackingUpdate?(snapshot)
    }

    /// Applies the selected orientation-layout correction to an emulated controller's pose.
    private func applyLayout(_ state: VisionControllerState) -> VisionControllerState {
        let corrected = simd_normalize(state.orientation * controllerLayout.correction)
        return VisionControllerState(
            position: state.position,
            orientation: corrected,
            buttonState: state.buttonState,
            trigger: state.trigger,
            grip: state.grip,
            thumbstick: state.thumbstick
        )
    }

    /// First connected non-spatial gamepad (e.g. an Xbox controller) for compatibility mode.
    /// Spatial controllers are skipped — they are handled by the accessory-tracking path.
    private func connectedGamepad() -> GCExtendedGamepad? {
        for controller in GCController.controllers() {
            if #available(visionOS 26.0, *),
               controller.productCategory == GCProductCategorySpatialController {
                continue
            }
            if let gamepad = controller.extendedGamepad {
                return gamepad
            }
        }
        return nil
    }

    /// Emulates one Touch controller: 6DOF pose from the hand wrist, inputs from the gamepad.
    /// Left gets X/Y + menu + left stick/trigger/bumper; right gets A/B + right stick/trigger/bumper.
    private func makeCompatibilityController(hand: VisionHandState,
                                             gamepad: GCExtendedGamepad,
                                             isLeft: Bool) -> VisionControllerState {
        var buttons: UInt32 = 0
        let trigger: Float
        let grip: Float
        let thumbstick: SIMD2<Float>

        if isLeft {
            if gamepad.buttonX.isPressed { buttons |= ButtonFlags.x }
            if gamepad.buttonY.isPressed { buttons |= ButtonFlags.y }
            if gamepad.buttonMenu.isPressed || gamepad.buttonOptions?.isPressed == true {
                buttons |= ButtonFlags.menu
            }
            trigger = gamepad.leftTrigger.value
            grip = gamepad.leftShoulder.value
            thumbstick = SIMD2<Float>(gamepad.leftThumbstick.xAxis.value,
                                      gamepad.leftThumbstick.yAxis.value)
        } else {
            if gamepad.buttonA.isPressed { buttons |= ButtonFlags.a }
            if gamepad.buttonB.isPressed { buttons |= ButtonFlags.b }
            trigger = gamepad.rightTrigger.value
            grip = gamepad.rightShoulder.value
            thumbstick = SIMD2<Float>(gamepad.rightThumbstick.xAxis.value,
                                      gamepad.rightThumbstick.yAxis.value)
        }

        return VisionControllerState(
            position: hand.wristPosition,
            orientation: hand.wristRotation,
            buttonState: buttons,
            trigger: trigger,
            grip: grip,
            thumbstick: thumbstick
        )
    }

    private func stabilized(_ orientation: simd_quatf, previous: simd_quatf?) -> simd_quatf {
        let normalized = simd_normalize(orientation)
        guard let previous else { return normalized }
        return simd_dot(previous.vector, normalized.vector) < 0 ? simd_quatf(vector: -normalized.vector) : normalized
    }

    private func makeHandState(from anchor: HandAnchor) -> VisionHandState? {
        guard anchor.isTracked, let skeleton = anchor.handSkeleton else { return nil }

        let worldFromWrist = anchor.originFromAnchorTransform
        let wristPosition = worldFromWrist.translation

        let joints = makeJointArray(from: anchor, skeleton: skeleton, wristPosition: wristPosition)
        guard joints.count == 26 else { return nil }

        let wristRotation = makeWristRotation(
            wristPosition: wristPosition,
            indexBase: joints[7],
            littleBase: joints[22],
            middleTip: joints[15],
            chirality: anchor.chirality
        )

        return VisionHandState(
            wristPosition: wristPosition,
            wristRotation: wristRotation,
            joints: joints
        )
    }

    private func makeJointArray(from anchor: HandAnchor, skeleton: HandSkeleton, wristPosition: SIMD3<Float>) -> [SIMD3<Float>] {
        func worldPosition(_ name: HandSkeleton.JointName) -> SIMD3<Float> {
            let joint = skeleton.joint(name)
            let worldFromJoint = anchor.originFromAnchorTransform * joint.anchorFromJointTransform
            return worldFromJoint.translation
        }

        func midpoint(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> SIMD3<Float> {
            (a + b) * 0.5
        }

        let indexKnuckle = worldPosition(.indexFingerKnuckle)
        let middleKnuckle = worldPosition(.middleFingerKnuckle)
        let ringKnuckle = worldPosition(.ringFingerKnuckle)
        let littleKnuckle = worldPosition(.littleFingerKnuckle)

        return [
            midpoint(wristPosition, middleKnuckle),
            wristPosition,
            worldPosition(.thumbKnuckle),
            worldPosition(.thumbIntermediateBase),
            worldPosition(.thumbIntermediateTip),
            worldPosition(.thumbTip),
            midpoint(wristPosition, indexKnuckle),
            indexKnuckle,
            worldPosition(.indexFingerIntermediateBase),
            worldPosition(.indexFingerIntermediateTip),
            worldPosition(.indexFingerTip),
            midpoint(wristPosition, middleKnuckle),
            middleKnuckle,
            worldPosition(.middleFingerIntermediateBase),
            worldPosition(.middleFingerIntermediateTip),
            worldPosition(.middleFingerTip),
            midpoint(wristPosition, ringKnuckle),
            ringKnuckle,
            worldPosition(.ringFingerIntermediateBase),
            worldPosition(.ringFingerIntermediateTip),
            worldPosition(.ringFingerTip),
            midpoint(wristPosition, littleKnuckle),
            littleKnuckle,
            worldPosition(.littleFingerIntermediateBase),
            worldPosition(.littleFingerIntermediateTip),
            worldPosition(.littleFingerTip),
        ]
    }

    private func makeWristRotation(
        wristPosition: SIMD3<Float>,
        indexBase: SIMD3<Float>,
        littleBase: SIMD3<Float>,
        middleTip: SIMD3<Float>,
        chirality: HandAnchor.Chirality
    ) -> simd_quatf {
        let forward = simd_normalize(middleTip - wristPosition)
        let sign: Float = chirality == .left ? -1 : 1
        let across = simd_normalize(indexBase - littleBase) * sign
        let up = simd_normalize(simd_cross(across, forward))
        let right = simd_normalize(simd_cross(forward, up))

        if !forward.allFinite || !across.allFinite || !up.allFinite || !right.allFinite {
            return simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
        }

        return simd_quatf(simd_float3x3(columns: (right, up, forward)))
    }

    @available(visionOS 26.0, *)
    private func controllerHandedness(for anchor: AccessoryAnchor) -> Accessory.Chirality? {
        if let held = anchor.heldChirality {
            return held
        }
        let inherent = anchor.accessory.inherentChirality
        return inherent == .unspecified ? nil : inherent
    }

    @available(visionOS 26.0, *)
    /// The controller's LIVE pose.
    ///
    /// `AccessoryAnchor` is a value snapshot: `originFromAnchorTransform` is frozen at the instant
    /// the anchor was produced, so re-reading it every frame yields a pose that snaps once and then
    /// never moves. `coordinateSpace(for:)` resolves against the provider's live tracking state at
    /// call time, which is what actually follows the controller. Prefer `.grip` (where the hand
    /// holds it — the frame an OpenXR grip pose wants); fall back to the snapshot for an accessory
    /// that publishes no grip location.
    private func accessoryTransform(_ anchor: AccessoryAnchor) -> simd_float4x4 {
        if anchor.accessory.locations.contains(.grip) {
            return anchor.coordinateSpace(for: .grip, correction: .rendered)
                .ancestorFromSpaceTransformFloat().matrix
        }
        return anchor.originFromAnchorTransform
    }

    /// The controller's LIVE aim (pointer) pose, when the accessory publishes one. Resolved through
    /// `coordinateSpace(for:)` like the grip pose so it tracks instead of freezing. Returns nil when
    /// the accessory has no distinct aim location, which leaves the packet's aim fields unset so the
    /// runtime keeps using the grip pose.
    @available(visionOS 26.0, *)
    private func accessoryAimTransform(_ anchor: AccessoryAnchor) -> simd_float4x4? {
        guard anchor.accessory.locations.contains(.aim) else { return nil }
        return anchor.coordinateSpace(for: .aim, correction: .rendered)
            .ancestorFromSpaceTransformFloat().matrix
    }

    /// The LIVE `GCController` for this hand.
    ///
    /// `anchor.accessory.source` captures the controller that existed when the `Accessory` was
    /// created. A controller that drops and reconnects — which is exactly what happens across a
    /// stream rejoin — comes back as a NEW `GCController`, leaving that captured reference stale.
    /// Its `physicalInputProfile` then reports everything released, which shows up as "tracking
    /// still works but the buttons are dead". Resolve against the currently connected controllers
    /// instead: prefer the accessory's own device while it is still connected, then fall back to
    /// the connected spatial controller for this hand.
    @available(visionOS 26.0, *)
    private func liveController(for anchor: AccessoryAnchor, isLeftHand: Bool) -> GCController? {
        let connected = GCController.controllers()
        if case let .device(device) = anchor.accessory.source,
           let controller = device as? GCController,
           connected.contains(where: { $0 === controller }) {
            return controller
        }

        let spatial = connected.filter { $0.productCategory == GCProductCategorySpatialController }
        // The Sense pair distinguishes itself with an "(L)"/"(R)" suffix; fall back to the sole
        // spatial controller when only one is connected.
        let suffix = isLeftHand ? "(L)" : "(R)"
        if let match = spatial.first(where: { ($0.vendorName ?? "").hasSuffix(suffix) }) {
            return match
        }
        return spatial.count == 1 ? spatial.first : nil
    }

    private func logControllerInputChange(_ state: VisionControllerState?, isLeftHand: Bool) {
        guard let state else { return }
        let signature = String(format: "buttons=0x%04X trigger=%.2f grip=%.2f stick=(%.2f, %.2f)",
                               state.buttonState, state.trigger, state.grip,
                               state.thumbstick.x, state.thumbstick.y)
        let index = isLeftHand ? 0 : 1
        guard lastLoggedControllerInput[index] != signature else { return }
        lastLoggedControllerInput[index] = signature
        print("[InputDiag] \(isLeftHand ? "L" : "R") \(signature)")
    }

    /// nil until the hand's controller has been tracked once. Only a tracked anchor moves the pose:
    /// an untracked anchor's coordinate space does not resolve to a real location (a controller
    /// turned on mid-session reported one near the floor origin), so it keeps the hand's last
    /// tracked pose while its input stays live.
    private func makeControllerState(from anchor: AccessoryAnchor, isLeftHand: Bool) -> VisionControllerState? {
        let hand = isLeftHand ? 0 : 1
        if anchor.isTracked {
            let transform = accessoryTransform(anchor)
            // Apply the target profile's grip-convention correction (identity until tuned on-device).
            let orientation = simd_normalize(
                simd_quatf(transform.rotationMatrix)
                * SpatialControllerSupport.gripCorrection(isLeftHand: isLeftHand))
            var pose = TrackedControllerPose(position: transform.translation, orientation: orientation)
            if let aim = accessoryAimTransform(anchor) {
                pose.aimPosition = aim.translation
                pose.aimOrientation = simd_normalize(simd_quatf(aim.rotationMatrix))
            }
            lastTrackedControllerPose[hand] = pose
        }

        // PSVR2 Sense buttons/trigger/grip/thumbstick, mapped to Meta Touch (Quest 2) per hand.
        if let controller = liveController(for: anchor, isLeftHand: isLeftHand) {
            if let next = SpatialControllerSupport.nextInput(from: controller, isLeftHand: isLeftHand) {
                lastControllerInput[hand] = next
            }
        } else {
            lastControllerInput[hand] = SpatialControllerSupport.Input()
        }
        let input = lastControllerInput[hand]

        guard let pose = lastTrackedControllerPose[hand] else { return nil }
        var state = VisionControllerState(
            position: pose.position,
            orientation: pose.orientation,
            buttonState: input.buttons,
            trigger: input.trigger,
            grip: input.grip,
            thumbstick: input.thumbstick
        )
        state.aimPosition = pose.aimPosition
        state.aimOrientation = pose.aimOrientation
        return state
    }
}

private extension simd_float4x4 {
    var translation: SIMD3<Float> {
        SIMD3<Float>(columns.3.x, columns.3.y, columns.3.z)
    }

    var rotationMatrix: simd_float3x3 {
        simd_float3x3(
            SIMD3<Float>(columns.0.x, columns.0.y, columns.0.z),
            SIMD3<Float>(columns.1.x, columns.1.y, columns.1.z),
            SIMD3<Float>(columns.2.x, columns.2.y, columns.2.z)
        )
    }
}

private extension SIMD3 where Scalar == Float {
    var allFinite: Bool {
        x.isFinite && y.isFinite && z.isFinite
    }
}
