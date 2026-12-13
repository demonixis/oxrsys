// SPDX-License-Identifier: MPL-2.0

import GameController
import OXRSysStreaming
import simd

/// Maps a physically-tracked spatial controller (currently the PSVR2 Sense) onto a target VR
/// controller profile, so the streamed game sees controllers it already understands.
///
/// Kept separate from the tracking plumbing so new *targets* (standard Khronos XR, Oculus) and new
/// *devices* stay additive: each is a small self-contained case here rather than a change threaded
/// through `VisionTrackingManager`. For now the only target is Meta Touch (Quest 2) — the simplest
/// and most widely bound profile — which is what the runtime already advertises for streaming.
enum SpatialControllerSupport {

    /// The controller layout presented to the streamed game. `.standardXR` / `.oculus` slot in
    /// here later without touching the call sites.
    enum Target {
        case metaTouch
    }

    /// Mapped controller input for one hand, in the units the tracking packet carries.
    struct Input {
        var buttons: UInt32 = 0
        var trigger: Float = 0
        var grip: Float = 0
        var thumbstick: SIMD2<Float> = .zero
    }

    /// PSVR2 Sense element names. Both Sense controllers publish the SAME unprefixed names — the hand
    /// is the device, not the element — so the mapping is keyed on the hand rather than on
    /// "Left …"/"Right …" strings. A name the hardware does not publish is indistinguishable from an
    /// unpressed button (`nil` → released).
    private enum Sense {
        static let buttonA = "Button A"
        static let buttonB = "Button B"
        static let trigger = "Trigger"
        static let grip = "Grip"
        static let thumbstick = "Thumbstick"
        static let thumbstickButton = "Thumbstick Button"
        static let menuNames = ["Button Menu", "Button Share", "Button Options"]
    }

    /// The controller's current input mapped to `target` for the given hand.
    ///
    /// Read both the live input snapshot (`input.capture()`) and the physical input profile, as
    /// OpenVRLink does; on the Sense they do not always agree, so each control is taken from
    /// whichever reports it.
    /// Per-hand because Touch splits its face buttons across the pair: the Sense names both face
    /// buttons A/B on either controller, while Touch calls the left pair X/Y and the right pair A/B.
    /// The packet ORs the two hands together, and the Touch interaction profile only binds `menu` on
    /// one hand, so publishing menu on both never cross-fires.
    static func input(from controller: GCController,
                      isLeftHand: Bool,
                      target: Target = .metaTouch) -> Input {
        claimFromSystemGestures(controller)
        logElementNamesOnce(controller)
        let live = controller.input.capture()
        let profile = controller.physicalInputProfile

        func pressed(_ name: String) -> Bool {
            (live.buttons[name]?.pressedInput.isPressed ?? false) || (profile.buttons[name]?.isPressed ?? false)
        }
        /// The one of two readings that is further from rest.
        func stronger(_ a: Float, _ b: Float) -> Float { abs(a) >= abs(b) ? a : b }

        let liveTrigger = live.buttons[Sense.trigger]?.pressedInput.value ?? 0
        let profileTrigger = profile.buttons[Sense.trigger]?.value ?? 0
        let liveStick = SIMD2(live.dpads[Sense.thumbstick]?.xAxis.value ?? 0,
                              live.dpads[Sense.thumbstick]?.yAxis.value ?? 0)
        // The profile has the stick as a pad on some systems and as four direction buttons on others.
        func profileButton(_ name: String) -> Float { profile.buttons[name]?.value ?? 0 }
        let pad = profile.dpads[Sense.thumbstick]
        let profileStick = SIMD2(
            pad?.xAxis.value ?? (profileButton("Thumbstick Right") - profileButton("Thumbstick Left")),
            pad?.yAxis.value ?? (profileButton("Thumbstick Up") - profileButton("Thumbstick Down")))

        var input = Input()
        input.trigger = stronger(liveTrigger, profileTrigger)
        input.grip = pressed(Sense.grip) ? 1 : 0
        input.thumbstick = SIMD2(stronger(liveStick.x, profileStick.x), stronger(liveStick.y, profileStick.y))

        switch target {
        case .metaTouch:
            let lower = pressed(Sense.buttonA)
            let upper = pressed(Sense.buttonB)
            if isLeftHand {
                if lower { input.buttons |= ButtonFlags.x }
                if upper { input.buttons |= ButtonFlags.y }
            } else {
                if lower { input.buttons |= ButtonFlags.a }
                if upper { input.buttons |= ButtonFlags.b }
            }
            if pressed(Sense.thumbstickButton) {
                input.buttons |= isLeftHand ? ButtonFlags.leftThumbstick : ButtonFlags.rightThumbstick
            }
            if Sense.menuNames.contains(where: pressed) { input.buttons |= ButtonFlags.menu }
        }
        return input
    }

    // One-shot per controller: dump every element the device actually publishes. A wrong element
    // name is invisible at runtime (it just reads as released), so this is the ground truth needed
    // to map a new spatial controller correctly.
    nonisolated(unsafe) private static var loggedElementNames = Set<String>()

    /// Re-arm the one-shot dump so a reconnect reports the element names again (a controller that
    /// reconnects is a new device, and its names are what a mapping bug would hinge on).
    static func resetDiagnostics() {
        loggedElementNames.removeAll()
    }

    private static func logElementNamesOnce(_ controller: GCController) {
        let key = controller.vendorName ?? "unknown"
        guard !loggedElementNames.contains(key) else { return }
        loggedElementNames.insert(key)
        let profile = controller.physicalInputProfile
        print("[SpatialDiag] '\(key)'")
        print("[SpatialDiag]   buttons: \(profile.buttons.keys.sorted())")
        print("[SpatialDiag]   axes:    \(profile.axes.keys.sorted())")
        print("[SpatialDiag]   dpads:   \(profile.dpads.keys.sorted())")
        let bound = profile.allElements.filter(\.isBoundToSystemGesture).flatMap(\.aliases).sorted()
        let refused = profile.allElements.filter { $0.preferredSystemGestureState != .disabled }
            .flatMap(\.aliases).sorted()
        print("[SpatialDiag]   system gestures: bound=\(bound) refused=\(refused)")
    }

    /// Asks visionOS not to treat any of the controller's elements as a system gesture. By default
    /// it turns presses into pinches aimed at whatever window the user looks at, so a press while
    /// looking at another app (Mac Virtual Display) or at the stream never reached GameController.
    /// Applied on every read because a reconnected controller comes back with the defaults.
    private static func claimFromSystemGestures(_ controller: GCController) {
        for element in controller.physicalInputProfile.allElements
        where element.preferredSystemGestureState != .disabled {
            element.preferredSystemGestureState = .disabled
        }
    }

    /// Orientation correction applied to the tracked accessory pose to match the target profile's
    /// grip convention. Identity for now: the PSVR2's tracked frame and the Touch grip frame differ,
    /// but the exact offset is only knowable on-device, so this is the single tuning point — return
    /// a fixed rotation here (mirroring the X term per hand if the two controllers need opposite
    /// tilts) once the on-device pose is observed, the same way the Quest client's grip/aim was tuned.
    static func gripCorrection(isLeftHand: Bool, target: Target = .metaTouch) -> simd_quatf {
        simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    }
}
