// SPDX-License-Identifier: MPL-2.0

import simd
import XCTest
@testable import OXRSysSimulator
import OXRSysStreaming

final class SimulatorInputManagerTests: XCTestCase {
    private func forwardVector(from packet: TrackingPacket) -> SIMD3<Float> {
        let q = simd_quatf(
            ix: packet.headOrientation.0,
            iy: packet.headOrientation.1,
            iz: packet.headOrientation.2,
            r: packet.headOrientation.3
        )
        return q.act(SIMD3<Float>(0, 0, -1))
    }

    func testJoystickAxesInvertsSwiftUIScreenYAndClampsToUnitCircle() {
        // Dragging up in SwiftUI produces negative translation.height; joystick Y must be +1.
        let up = SimulatorInputManager.joystickAxes(translationX: 0, translationY: -55, radius: 55)
        XCTAssertEqual(up.x, 0, accuracy: 1e-5)
        XCTAssertEqual(up.y, 1, accuracy: 1e-5)

        let down = SimulatorInputManager.joystickAxes(translationX: 0, translationY: 55, radius: 55)
        XCTAssertEqual(down.x, 0, accuracy: 1e-5)
        XCTAssertEqual(down.y, -1, accuracy: 1e-5)

        let right = SimulatorInputManager.joystickAxes(translationX: 55, translationY: 0, radius: 55)
        XCTAssertEqual(right.x, 1, accuracy: 1e-5)
        XCTAssertEqual(right.y, 0, accuracy: 1e-5)

        // Over-radius diagonal drag clamps length to 1 while keeping UP positive.
        let upRight = SimulatorInputManager.joystickAxes(translationX: 100, translationY: -100, radius: 55)
        let expected = Float(1.0 / sqrt(2.0))
        XCTAssertEqual(upRight.x, expected, accuracy: 1e-5)
        XCTAssertEqual(upRight.y, expected, accuracy: 1e-5)
        XCTAssertEqual(hypot(upRight.x, upRight.y), 1, accuracy: 1e-5)

        // Degenerate or non-finite parameters fail safely without NaN.
        let zeroRadius = SimulatorInputManager.joystickAxes(translationX: 10, translationY: -10, radius: 0)
        XCTAssertEqual(zeroRadius.x, 0)
        XCTAssertEqual(zeroRadius.y, 0)

        let nanDrag = SimulatorInputManager.joystickAxes(translationX: .nan, translationY: .infinity, radius: 55)
        XCTAssertEqual(nanDrag.x, 0)
        XCTAssertEqual(nanDrag.y, 0)
    }

    func testMoveJoystickUpMovesForwardMatchingKeyW() {
        let joystickInput = SimulatorInputManager()
        let upAxes = SimulatorInputManager.joystickAxes(translationX: 0, translationY: -55, radius: 55)
        joystickInput.setMoveJoystick(upAxes.x, upAxes.y)
        joystickInput.update(deltaTime: 0.5)
        let joystickPacket = joystickInput.buildTrackingPacket()

        let keyboardInput = SimulatorInputManager()
        keyboardInput.onKeyDown(13) // W
        keyboardInput.update(deltaTime: 0.5)
        let keyboardPacket = keyboardInput.buildTrackingPacket()

        XCTAssertLessThan(joystickPacket.headPosition.2, -0.5)
        XCTAssertEqual(joystickPacket.headPosition.0, keyboardPacket.headPosition.0, accuracy: 1e-5)
        XCTAssertEqual(joystickPacket.headPosition.1, keyboardPacket.headPosition.1, accuracy: 1e-5)
        XCTAssertEqual(joystickPacket.headPosition.2, keyboardPacket.headPosition.2, accuracy: 1e-5)

        // Dragging down moves backward (+Z), matching S.
        let downInput = SimulatorInputManager()
        let downAxes = SimulatorInputManager.joystickAxes(translationX: 0, translationY: 55, radius: 55)
        downInput.setMoveJoystick(downAxes.x, downAxes.y)
        downInput.update(deltaTime: 0.5)
        XCTAssertGreaterThan(downInput.buildTrackingPacket().headPosition.2, 0.5)

        // Dragging right strafes right (+X), matching D.
        let rightInput = SimulatorInputManager()
        let rightAxes = SimulatorInputManager.joystickAxes(translationX: 55, translationY: 0, radius: 55)
        rightInput.setMoveJoystick(rightAxes.x, rightAxes.y)
        rightInput.update(deltaTime: 0.5)
        XCTAssertGreaterThan(rightInput.buildTrackingPacket().headPosition.0, 0.5)
    }

    func testLookJoystickUpPitchesUpMatchingKeyArrowUp() {
        let joystickInput = SimulatorInputManager()
        let upAxes = SimulatorInputManager.joystickAxes(translationX: 0, translationY: -55, radius: 55)
        joystickInput.setLookJoystick(upAxes.x, upAxes.y)
        joystickInput.update(deltaTime: 0.2)
        let joystickForward = forwardVector(from: joystickInput.buildTrackingPacket())

        let arrowInput = SimulatorInputManager()
        arrowInput.onKeyDown(126) // Arrow Up
        arrowInput.update(deltaTime: 0.2)
        let arrowForward = forwardVector(from: arrowInput.buildTrackingPacket())

        XCTAssertGreaterThan(joystickForward.y, 0.3)
        XCTAssertGreaterThan(arrowForward.y, 0.3)

        // Dragging down looks down (negative forward.y), matching Arrow Down.
        let downInput = SimulatorInputManager()
        let downAxes = SimulatorInputManager.joystickAxes(translationX: 0, translationY: 55, radius: 55)
        downInput.setLookJoystick(downAxes.x, downAxes.y)
        downInput.update(deltaTime: 0.2)
        XCTAssertLessThan(forwardVector(from: downInput.buildTrackingPacket()).y, -0.3)

        // Dragging right turns right (positive forward.x), matching Arrow Right.
        let rightInput = SimulatorInputManager()
        let rightAxes = SimulatorInputManager.joystickAxes(translationX: 55, translationY: 0, radius: 55)
        rightInput.setLookJoystick(rightAxes.x, rightAxes.y)
        rightInput.update(deltaTime: 0.2)
        XCTAssertGreaterThan(forwardVector(from: rightInput.buildTrackingPacket()).x, 0.3)
    }

    func testMouseLookBehaviorRemainsUnchanged() {
        let input = SimulatorInputManager()
        input.onMouseMotion(deltaX: 100, deltaY: -100)
        input.update(deltaTime: 0.016)
        // Uncaptured mouse must not rotate the view.
        let uncapturedForward = forwardVector(from: input.buildTrackingPacket())
        XCTAssertEqual(uncapturedForward.x, 0, accuracy: 1e-5)
        XCTAssertEqual(uncapturedForward.y, 0, accuracy: 1e-5)

        input.setMouseCaptured(true)
        // macOS NSEvent: negative deltaY is moving mouse UP -> look up (+y); positive deltaX is right -> look right (+x).
        input.onMouseMotion(deltaX: 100, deltaY: -100)
        input.update(deltaTime: 0.016)
        let capturedForward = forwardVector(from: input.buildTrackingPacket())
        XCTAssertGreaterThan(capturedForward.x, 0.1)
        XCTAssertGreaterThan(capturedForward.y, 0.1)
    }

    func testNonFiniteJoystickInputsAndResetAreSafe() {
        let input = SimulatorInputManager()
        input.setMoveJoystick(.nan, .infinity)
        input.setLookJoystick(-.infinity, .nan)
        input.update(deltaTime: 0.1)

        let packet = input.buildTrackingPacket()
        XCTAssertTrue(packet.headPosition.0.isFinite)
        XCTAssertTrue(packet.headPosition.1.isFinite)
        XCTAssertTrue(packet.headPosition.2.isFinite)
        XCTAssertTrue(packet.headOrientation.0.isFinite)
        XCTAssertTrue(packet.headOrientation.1.isFinite)
        XCTAssertTrue(packet.headOrientation.2.isFinite)
        XCTAssertTrue(packet.headOrientation.3.isFinite)

        input.setMoveJoystick(1, 1)
        input.resetJoysticks()
        input.update(deltaTime: 0.5)
        let afterReset = input.buildTrackingPacket()
        XCTAssertEqual(afterReset.headPosition.0, 0, accuracy: 1e-5)
        XCTAssertEqual(afterReset.headPosition.2, 0, accuracy: 1e-5)
    }
}
