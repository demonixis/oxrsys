// SPDX-License-Identifier: MPL-2.0

import CoreGraphics
import ImageIO
import simd
import XCTest
@testable import OXRSysSimulator

final class HandPoseMathTests: XCTestCase {
    private func assertValidUnitQuaternion(_ q: simd_quatf, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(q.vector.x.isFinite, file: file, line: line)
        XCTAssertTrue(q.vector.y.isFinite, file: file, line: line)
        XCTAssertTrue(q.vector.z.isFinite, file: file, line: line)
        XCTAssertTrue(q.vector.w.isFinite, file: file, line: line)
        XCTAssertEqual(simd_length(q.vector), 1, accuracy: 1e-5, file: file, line: line)
        XCTAssertEqual(simd_determinant(simd_float3x3(q)), 1, accuracy: 1e-5, file: file, line: line)
    }

    private func assertIdentity(_ q: simd_quatf, file: StaticString = #filePath, line: UInt = #line) {
        assertValidUnitQuaternion(q, file: file, line: line)
        XCTAssertEqual(q.imag.x, 0, accuracy: 1e-5, file: file, line: line)
        XCTAssertEqual(q.imag.y, 0, accuracy: 1e-5, file: file, line: line)
        XCTAssertEqual(q.imag.z, 0, accuracy: 1e-5, file: file, line: line)
        XCTAssertEqual(abs(q.real), 1, accuracy: 1e-5, file: file, line: line)
    }

    func testNeutralRightAndLeftHandsProduceProperOpenXRIdentityBasis() {
        // Right hand held palm-down pointing away (-Z): index is left (-X), little is right (+X).
        let rightQ = HandPoseMath.buildRotation(
            wrist: SIMD3<Float>(0, 0, 0),
            middleTip: SIMD3<Float>(0, 0, -0.18),
            indexMCP: SIMD3<Float>(-0.04, 0, -0.09),
            littleMCP: SIMD3<Float>(0.04, 0, -0.09),
            isLeft: false
        )
        assertIdentity(rightQ)

        // Left hand held palm-down pointing away (-Z): index is right (+X), little is left (-X).
        let leftQ = HandPoseMath.buildRotation(
            wrist: SIMD3<Float>(0, 0, 0),
            middleTip: SIMD3<Float>(0, 0, -0.18),
            indexMCP: SIMD3<Float>(0.04, 0, -0.09),
            littleMCP: SIMD3<Float>(-0.04, 0, -0.09),
            isLeft: true
        )
        assertIdentity(leftQ)
    }

    func testRotatedHandProducesValidOrthonormalQuaternion() {
        let q = HandPoseMath.buildRotation(
            wrist: SIMD3<Float>(0.1, 1.2, -0.3),
            middleTip: SIMD3<Float>(0.1, 1.38, -0.35),
            indexMCP: SIMD3<Float>(0.05, 1.29, -0.32),
            littleMCP: SIMD3<Float>(0.13, 1.28, -0.31),
            isLeft: false
        )
        assertValidUnitQuaternion(q)
    }

    func testDegenerateAndNonFiniteLandmarksReturnIdentityWithoutNaN() {
        let samePoint = SIMD3<Float>(0.2, 1.0, -0.5)

        // All joints collapsed to the same fallback point.
        assertIdentity(HandPoseMath.buildRotation(
            wrist: samePoint,
            middleTip: samePoint,
            indexMCP: samePoint,
            littleMCP: samePoint,
            isLeft: false
        ))

        // indexMCP and littleMCP collapsed to the same fallback point.
        assertIdentity(HandPoseMath.buildRotation(
            wrist: SIMD3<Float>(0, 0, 0),
            middleTip: SIMD3<Float>(0, 0, -0.18),
            indexMCP: samePoint,
            littleMCP: samePoint,
            isLeft: true
        ))

        // Collinear across and forward vectors (zero cross product).
        assertIdentity(HandPoseMath.buildRotation(
            wrist: SIMD3<Float>(0, 0, 0),
            middleTip: SIMD3<Float>(0, 0, -0.2),
            indexMCP: SIMD3<Float>(0, 0, -0.05),
            littleMCP: SIMD3<Float>(0, 0, -0.15),
            isLeft: false
        ))

        // Non-finite inputs.
        assertIdentity(HandPoseMath.buildRotation(
            wrist: SIMD3<Float>(.nan, 0, 0),
            middleTip: SIMD3<Float>(0, 0, -0.2),
            indexMCP: SIMD3<Float>(-0.04, 0, -0.1),
            littleMCP: SIMD3<Float>(0.04, 0, -0.1),
            isLeft: false
        ))
        assertIdentity(HandPoseMath.buildRotation(
            wrist: SIMD3<Float>(0, 0, 0),
            middleTip: SIMD3<Float>(0, .infinity, -0.2),
            indexMCP: SIMD3<Float>(-0.04, 0, -0.1),
            littleMCP: SIMD3<Float>(0.04, 0, -0.1),
            isLeft: true
        ))

        // Zero quaternion sanitization.
        assertIdentity(HandPoseMath.safeNormalize(simd_quatf(ix: 0, iy: 0, iz: 0, r: 0)))
        assertIdentity(HandPoseMath.safeNormalize(simd_quatf(ix: .nan, iy: 0, iz: 0, r: 1)))
    }

    func testExifOrientationMappingMatchesLandscapeAndPortraitConventions() {
        // UIInterfaceOrientation: 1=portrait, 2=portraitUpsideDown, 3=landscapeRight, 4=landscapeLeft.
        XCTAssertEqual(HandPoseMath.exifOrientation(interfaceOrientationRaw: 3), .up)
        XCTAssertEqual(HandPoseMath.exifOrientation(interfaceOrientationRaw: 4), .down)
        XCTAssertEqual(HandPoseMath.exifOrientation(interfaceOrientationRaw: 1), .right)
        XCTAssertEqual(HandPoseMath.exifOrientation(interfaceOrientationRaw: 2), .left)
        XCTAssertEqual(HandPoseMath.exifOrientation(interfaceOrientationRaw: 0, fallback: .down), .down)

        // UIDeviceOrientation: 3=landscapeLeft (home button right), 4=landscapeRight (home button left).
        XCTAssertEqual(HandPoseMath.exifOrientation(deviceOrientationRaw: 3), .up)
        XCTAssertEqual(HandPoseMath.exifOrientation(deviceOrientationRaw: 4), .down)
        XCTAssertEqual(HandPoseMath.exifOrientation(deviceOrientationRaw: 5, fallback: .up), .up)
    }

    func testVisionToPixelMatchesOrientationTransforms() {
        let size = CGSize(width: 1920, height: 1440)
        let point = CGPoint(x: 0.25, y: 0.75)

        // LandscapeRight (.up): Vision bottom-left -> raw top-left.
        let up = HandPoseMath.visionToPixel(point, imageSize: size, orientation: .up)
        XCTAssertEqual(up.x, 480, accuracy: 1e-4)
        XCTAssertEqual(up.y, 360, accuracy: 1e-4)

        // LandscapeLeft (.down): 180-degree rotated relative to raw sensor.
        let down = HandPoseMath.visionToPixel(point, imageSize: size, orientation: .down)
        XCTAssertEqual(down.x, 1440, accuracy: 1e-4)
        XCTAssertEqual(down.y, 1080, accuracy: 1e-4)

        // Portrait (.right): Vision top-right (1, 1) corresponds to raw top-left (0, 0).
        let portraitTopRight = HandPoseMath.visionToPixel(CGPoint(x: 1, y: 1), imageSize: size, orientation: .right)
        XCTAssertEqual(portraitTopRight.x, 0, accuracy: 1e-4)
        XCTAssertEqual(portraitTopRight.y, 0, accuracy: 1e-4)

        // PortraitUpsideDown (.left): Vision bottom-left (0, 0) corresponds to raw top-left (0, 0).
        let portraitUpsideDownBottomLeft = HandPoseMath.visionToPixel(
            CGPoint(x: 0, y: 0),
            imageSize: size,
            orientation: .left
        )
        XCTAssertEqual(portraitUpsideDownBottomLeft.x, 0, accuracy: 1e-4)
        XCTAssertEqual(portraitUpsideDownBottomLeft.y, 0, accuracy: 1e-4)
    }
}
