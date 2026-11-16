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

    /// PSVR2 Sense element names, read from the controller's `GCInput` state. Both Sense
    /// controllers publish the SAME unprefixed names — the hand is the device, not the element — so
    /// the mapping is keyed on the hand rather than on "Left …"/"Right …" strings. A name the
    /// hardware does not publish is indistinguishable from an unpressed button (`nil` → released).
    private enum Sense {
        static let buttonA = "Button A"
        static let buttonB = "Button B"
        static let trigger = "Trigger"
        static let grip = "Grip"
        static let thumbstick = "Thumbstick"
        static let menuNames = ["Button Menu", "Button Share", "Button Options"]
    }

    /// The controller's newest input state mapped to `target` for the given hand, or nil when
    /// nothing changed since the last call. nil means "unchanged", never "released": a controller
    /// nobody touches publishes no new state, so the caller keeps its last sample.
    ///
    /// Read through `GCController.input`, not `physicalInputProfile`: buttons read from the profile
    /// on device worked briefly and then stayed released for the rest of the session.
    /// Per-hand because Touch splits its face buttons across the pair: the Sense names both face
    /// buttons A/B on either controller, while Touch calls the left pair X/Y and the right pair A/B.
    /// The packet ORs the two hands together, and the Touch interaction profile only binds `menu` on
    /// one hand, so publishing menu on both never cross-fires.
    static func nextInput(from controller: GCController,
                          isLeftHand: Bool,
                          target: Target = .metaTouch) -> Input? {
        logElementNamesOnce(controller)
        controller.input.inputStateQueueDepth = 1
        guard let state = controller.input.nextInputState() else { return nil }
        let buttons = state.buttons
        let axes = state.axes
        let dpads = state.dpads

        func pressed(_ name: String) -> Bool { buttons[name]?.pressedInput.isPressed ?? false }
        func value(_ name: String) -> Float { buttons[name]?.pressedInput.value ?? 0 }
        func axis(_ name: String) -> Float { axes[name]?.absoluteInput?.value ?? 0 }

        // The Sense publishes its stick three ways at once (a dpad, two axes, and four direction
        // buttons), and not every one carries the live value: the dpad can read a flat zero while
        // the stick is deflected. Take the first source that is actually deflected.
        func thumbstick() -> SIMD2<Float> {
            func deflected(_ v: SIMD2<Float>) -> Bool { simd_length_squared(v) > 0.02 * 0.02 }
            for name in [Sense.thumbstick, isLeftHand ? "Left Thumbstick" : "Right Thumbstick"] {
                if let dpad = dpads[name] {
                    let v = SIMD2(dpad.xAxis.value, dpad.yAxis.value)
                    if deflected(v) { return v }
                }
            }
            let axisValue = SIMD2(axis("Thumbstick X Axis"), axis("Thumbstick Y Axis"))
            if deflected(axisValue) { return axisValue }
            return SIMD2(value("Thumbstick Right") - value("Thumbstick Left"),
                         value("Thumbstick Up") - value("Thumbstick Down"))
        }

        var input = Input()
        input.trigger = value(Sense.trigger)
        input.grip = max(value(Sense.grip), pressed(Sense.grip) ? 1 : 0)
        input.thumbstick = thumbstick()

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
