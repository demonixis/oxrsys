// SPDX-License-Identifier: MPL-2.0

import ARKit
import CoreHaptics
import GameController
import OXRSysStreaming

/// Spatial controllers (PlayStation VR2 Sense): ARKit accessory tracking for where each one is,
/// GameController for its input, joined by hand.
///
/// Runs its own ARKitSession, as OpenVRLink does. It is rebuilt when a controller connects or
/// disconnects, and whenever VisionTrackingManager starts a new head-tracking session: poses from
/// a session started before the current immersive space opened are relative to an older origin,
/// which put the controllers meters away from the head after a stream reconnect.
nonisolated final class AccessoryControllerTracking: @unchecked Sendable {
    static let shared = AccessoryControllerTracking()

    struct HandController {
        let provider: AccessoryTrackingProvider
        let anchor: AccessoryAnchor
        let controller: GCController?
    }

    private let session = ARKitSession()
    private let lock = NSLock()
    private var provider: AccessoryTrackingProvider?
    // [0] = left, [1] = right.
    private var anchors: [AccessoryAnchor?] = [nil, nil]
    private var controllers: [GCController?] = [nil, nil]
    @MainActor private var updates: Task<Void, Never>?
    // One haptics engine and active pattern player per hand, created on first pulse and dropped
    // when the system stops the engine or controllers reconnect.
    private var engines: [CHHapticEngine?] = [nil, nil]
    private var activePlayers: [CHHapticPatternPlayer?] = [nil, nil]
    @MainActor private var started = false

    private init() {}

    @MainActor
    func start() {
        guard !started, AccessoryTrackingProvider.isSupported else { return }
        started = true
        for name in [Notification.Name.GCControllerDidConnect, .GCControllerDidDisconnect] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.trackConnectedControllers()
                }
            }
        }
        trackConnectedControllers()
    }

    /// Runs accessory tracking again so its poses share the origin of a head-tracking session that
    /// has just started.
    @MainActor
    func restart() {
        guard started else { return }
        trackConnectedControllers()
    }

    /// Plays a server haptics command on that hand's controller, or stops active vibration when
    /// `amplitude <= 0` (`xrStopHapticFeedback`). Core Haptics has sharpness where OpenXR has a
    /// frequency: 0 at 50 Hz and below, 1 at 300 Hz and above, and neutral 0.5 when frequency is 0
    /// (`XR_FREQUENCY_UNSPECIFIED`). A zero duration is OpenXR's shortest pulse.
    func vibrate(_ command: HapticsCommand) {
        let hand = Int(command.hand)
        guard hand < 2 else { return }
        guard command.amplitude.isFinite, command.amplitude > 0 else {
            stopActivePlayer(forHand: hand)
            return
        }

        let (existingEngine, controller) = lock.withLock {
            (engines[hand], controllers[hand])
        }

        let engine: CHHapticEngine
        if let existingEngine {
            engine = existingEngine
        } else {
            guard let created = controller?.haptics?.createEngine(withLocality: .default) else {
                return
            }
            created.stoppedHandler = { [weak self, weak created] _ in
                guard let created else { return }
                self?.forgetEngine(created, forHand: hand)
            }
            created.resetHandler = { [weak self, weak created] in
                guard let created else { return }
                self?.forgetEngine(created, forHand: hand)
            }
            guard (try? created.start()) != nil else { return }
            let installed = lock.withLock { () -> CHHapticEngine? in
                guard controllers[hand] === controller else { return nil }
                if let current = engines[hand] {
                    return current
                }
                engines[hand] = created
                return created
            }
            guard let installed else {
                created.stop(completionHandler: nil)
                return
            }
            if installed !== created {
                created.stop(completionHandler: nil)
            }
            engine = installed
        }

        let sharpness: Float = (command.frequency.isFinite && command.frequency > 0)
            ? max(0, min(1, (command.frequency - 50) / 250))
            : 0.5
        let seconds = (command.durationMs.isFinite && command.durationMs > 0)
            ? TimeInterval(command.durationMs) / 1000
            : 0.02
        let event = CHHapticEvent(eventType: .hapticContinuous, parameters: [
            CHHapticEventParameter(parameterID: .hapticIntensity, value: min(1, command.amplitude)),
            CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness),
        ], relativeTime: 0, duration: seconds)
        guard let pattern = try? CHHapticPattern(events: [event], parameters: []),
              let player = try? engine.makePlayer(with: pattern) else {
            forgetEngine(engine, forHand: hand)
            return
        }
        let (installed, previousPlayer) = lock.withLock { () -> (Bool, CHHapticPatternPlayer?) in
            guard engines[hand] === engine else { return (false, nil) }
            let previous = activePlayers[hand]
            activePlayers[hand] = player
            return (true, previous)
        }
        guard installed else { return }
        try? previousPlayer?.stop(atTime: CHHapticTimeImmediate)
        guard (try? player.start(atTime: CHHapticTimeImmediate)) != nil else {
            forgetEngine(engine, forHand: hand)
            return
        }
    }

    private func stopActivePlayer(forHand hand: Int) {
        let player = lock.withLock { () -> CHHapticPatternPlayer? in
            let current = activePlayers[hand]
            activePlayers[hand] = nil
            return current
        }
        try? player?.stop(atTime: CHHapticTimeImmediate)
    }

    private func forgetEngine(_ engine: CHHapticEngine, forHand hand: Int) {
        lock.withLock {
            if engines[hand] === engine {
                engines[hand] = nil
                activePlayers[hand] = nil
            }
        }
    }

    /// The provider, the newest anchor and the GameController for one hand, or nil when no
    /// controller is tracked for it.
    func current(isLeftHand: Bool) -> HandController? {
        let hand = isLeftHand ? 0 : 1
        return lock.withLock {
            guard let provider, let anchor = anchors[hand] else { return nil }
            return HandController(provider: provider, anchor: anchor, controller: controllers[hand])
        }
    }

    /// Spatial controllers currently resolved to left/right hands via ARKit accessory chirality.
    func pairedControllers() -> (left: GCController?, right: GCController?) {
        lock.withLock { (controllers[0], controllers[1]) }
    }

    /// Runs accessory tracking again with the spatial controllers connected now.
    @MainActor
    private func trackConnectedControllers() {
        updates?.cancel()
        updates = nil
        let spatial = GCController.controllers().filter {
            $0.productCategory == GCProductCategorySpatialController
        }
        // Do not request Accessory Tracking authorization until a spatial controller is actually
        // connected, so launch without spatial controllers does not show an unprompted permission
        // sheet. When the last spatial controller disconnects, clear state and stop the session.
        guard !spatial.isEmpty else {
            let (hadProvider, oldEngines) = lock.withLock { () -> (Bool, [CHHapticEngine?]) in
                let hadProvider = self.provider != nil
                self.provider = nil
                self.controllers = [nil, nil]
                self.anchors = [nil, nil]
                let previous = self.engines
                self.engines = [nil, nil]
                self.activePlayers = [nil, nil]
                return (hadProvider, previous)
            }
            Self.stopEngines(oldEngines)
            if hadProvider {
                print("[ControllerTracking] Tracking 0 controllers")
                session.stop()
            }
            return
        }
        updates = Task { @MainActor [weak self] in
            guard let self else { return }
            let statuses = await session.requestAuthorization(for: AccessoryTrackingProvider.requiredAuthorizations)
            for (type, status) in statuses {
                print("[ControllerTracking] Authorization \(type): \(status)")
            }
            guard !Task.isCancelled else { return }

            var accessories: [Accessory] = []
            var controllers: [GCController?] = [nil, nil]
            for controller in spatial {
                do {
                    let accessory = try await Accessory(device: controller)
                    guard let hand = Self.hand(of: accessory) else { continue }
                    accessories.append(accessory)
                    controllers[hand] = controller
                } catch {
                    print("[ControllerTracking] \(controller.vendorName ?? "Controller") cannot be tracked: \(error)")
                }
            }
            guard !Task.isCancelled else { return }

            let provider = AccessoryTrackingProvider(accessories: accessories)
            let oldEngines = lock.withLock { () -> [CHHapticEngine?] in
                self.provider = accessories.isEmpty ? nil : provider
                self.controllers = controllers
                self.anchors = [nil, nil]
                let previous = self.engines
                self.engines = [nil, nil]
                self.activePlayers = [nil, nil]
                return previous
            }
            Self.stopEngines(oldEngines)
            print("[ControllerTracking] Tracking \(accessories.count) controllers: \(accessories.map(\.name))")
            guard !accessories.isEmpty else {
                session.stop()
                return
            }
            do {
                try await session.run([provider])
            } catch {
                print("[ControllerTracking] Could not start accessory tracking: \(error)")
                return
            }
            guard !Task.isCancelled else { return }
            for await update in provider.anchorUpdates {
                guard !Task.isCancelled else { break }
                guard let hand = Self.hand(of: update.anchor.accessory) else { continue }
                let stillActive = lock.withLock { () -> Bool in
                    guard self.provider === provider else { return false }
                    self.anchors[hand] = update.event == .removed ? nil : update.anchor
                    return true
                }
                if !stillActive { break }
            }
        }
    }

    private static func stopEngines(_ engines: [CHHapticEngine?]) {
        for engine in engines {
            engine?.stop(completionHandler: nil)
        }
    }

    private static func hand(of accessory: Accessory) -> Int? {
        switch accessory.inherentChirality {
        case .left: return 0
        case .right: return 1
        default: return nil
        }
    }
}
