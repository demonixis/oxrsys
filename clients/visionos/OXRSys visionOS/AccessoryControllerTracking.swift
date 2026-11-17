// SPDX-License-Identifier: MPL-2.0

import ARKit
import GameController

/// Spatial controllers (PlayStation VR2 Sense): ARKit accessory tracking for where each one is,
/// GameController for its input, joined by hand.
///
/// Runs its own ARKitSession for the app's lifetime, as OpenVRLink does, so stream reconnects and
/// immersive-space changes never restart it. It is rebuilt only when a controller connects or
/// disconnects; head and hand tracking run in VisionTrackingManager's session.
final class AccessoryControllerTracking: @unchecked Sendable {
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
    private var updates: Task<Void, Never>?
    private var started = false

    private init() {}

    @MainActor
    func start() {
        guard !started, AccessoryTrackingProvider.isSupported else { return }
        started = true
        for name in [Notification.Name.GCControllerDidConnect, .GCControllerDidDisconnect] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.trackConnectedControllers()
            }
        }
        trackConnectedControllers()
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

    /// Runs accessory tracking again with the spatial controllers connected now.
    private func trackConnectedControllers() {
        updates?.cancel()
        let spatial = GCController.controllers().filter {
            $0.productCategory == GCProductCategorySpatialController
        }
        updates = Task { [weak self] in
            guard let self else { return }
            let statuses = await session.requestAuthorization(for: AccessoryTrackingProvider.requiredAuthorizations)
            for (type, status) in statuses {
                print("[ControllerTracking] Authorization \(type): \(status)")
            }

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
            lock.withLock {
                self.provider = accessories.isEmpty ? nil : provider
                self.controllers = controllers
                anchors = [nil, nil]
            }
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
            for await update in provider.anchorUpdates {
                guard let hand = Self.hand(of: update.anchor.accessory) else { continue }
                lock.withLock {
                    anchors[hand] = update.event == .removed ? nil : update.anchor
                }
            }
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
