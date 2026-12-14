// SPDX-License-Identifier: MPL-2.0

// HandPoseMath.swift — Cross-platform hand orientation and Vision coordinate math.

import CoreGraphics
import ImageIO
import simd

enum HandPoseMath {
    static let identityQuaternion = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private static let minLengthSquared: Float = 1e-8

    /// Maps an iOS interface orientation raw value (`UIInterfaceOrientation`) to the rear camera's
    /// EXIF orientation for Vision. The rear camera sensor is natively upright in landscape-right
    /// (home button / charging port on the right).
    static func exifOrientation(
        interfaceOrientationRaw: Int,
        fallback: CGImagePropertyOrientation = .up
    ) -> CGImagePropertyOrientation {
        switch interfaceOrientationRaw {
        case 1: // UIInterfaceOrientation.portrait
            return .right
        case 2: // UIInterfaceOrientation.portraitUpsideDown
            return .left
        case 3: // UIInterfaceOrientation.landscapeRight (home button on right)
            return .up
        case 4: // UIInterfaceOrientation.landscapeLeft (home button on left)
            return .down
        default:
            return fallback
        }
    }

    /// Maps a `UIDeviceOrientation` raw value to the rear camera's EXIF orientation for Vision.
    /// Note that `UIDeviceOrientation.landscapeLeft` corresponds to `UIInterfaceOrientation.landscapeRight`.
    static func exifOrientation(
        deviceOrientationRaw: Int,
        fallback: CGImagePropertyOrientation = .up
    ) -> CGImagePropertyOrientation {
        switch deviceOrientationRaw {
        case 1: // UIDeviceOrientation.portrait
            return .right
        case 2: // UIDeviceOrientation.portraitUpsideDown
            return .left
        case 3: // UIDeviceOrientation.landscapeLeft (home button on right)
            return .up
        case 4: // UIDeviceOrientation.landscapeRight (home button on left)
            return .down
        default:
            return fallback
        }
    }

    /// Converts a normalized Vision coordinate (bottom-left origin in the oriented image) back to
    /// raw sensor pixel coordinates (top-left origin matching `ARCamera.intrinsics` and `imageResolution`).
    static func visionToPixel(
        _ point: CGPoint,
        imageSize: CGSize,
        orientation: CGImagePropertyOrientation
    ) -> CGPoint {
        switch orientation {
        case .up:
            return CGPoint(
                x: point.x * imageSize.width,
                y: (1.0 - point.y) * imageSize.height
            )
        case .down:
            return CGPoint(
                x: (1.0 - point.x) * imageSize.width,
                y: point.y * imageSize.height
            )
        case .right:
            return CGPoint(
                x: (1.0 - point.y) * imageSize.width,
                y: (1.0 - point.x) * imageSize.height
            )
        case .left:
            return CGPoint(
                x: point.y * imageSize.width,
                y: point.x * imageSize.height
            )
        default:
            return CGPoint(
                x: point.x * imageSize.width,
                y: (1.0 - point.y) * imageSize.height
            )
        }
    }

    /// Builds a right-handed (`det = +1`) OpenXR wrist orientation quaternion (`-Z` distal, `+Y`
    /// dorsal, `+X = +Y × +Z`) from world-space landmarks. Returns identity if any input or
    /// intermediate basis vector is degenerate or non-finite.
    static func buildRotation(
        wrist: SIMD3<Float>,
        middleTip: SIMD3<Float>,
        indexMCP: SIMD3<Float>,
        littleMCP: SIMD3<Float>,
        isLeft: Bool
    ) -> simd_quatf {
        guard let zAxis = safeNormalize(wrist - middleTip) else {
            return identityQuaternion
        }
        let rawRight = isLeft ? (indexMCP - littleMCP) : (littleMCP - indexMCP)
        guard let approxRight = safeNormalize(rawRight) else {
            return identityQuaternion
        }
        guard let yAxis = safeNormalize(simd_cross(zAxis, approxRight)),
              let xAxis = safeNormalize(simd_cross(yAxis, zAxis)) else {
            return identityQuaternion
        }

        let quaternion = simd_quatf(simd_float3x3(columns: (xAxis, yAxis, zAxis)))
        return safeNormalize(quaternion)
    }

    static func safeNormalize(_ vector: SIMD3<Float>) -> SIMD3<Float>? {
        guard vector.x.isFinite, vector.y.isFinite, vector.z.isFinite else { return nil }
        let lengthSquared = simd_length_squared(vector)
        guard lengthSquared.isFinite, lengthSquared > minLengthSquared else { return nil }
        return vector / lengthSquared.squareRoot()
    }

    static func safeNormalize(_ quaternion: simd_quatf) -> simd_quatf {
        let v = quaternion.vector
        guard v.x.isFinite, v.y.isFinite, v.z.isFinite, v.w.isFinite else {
            return identityQuaternion
        }
        let lengthSquared = simd_length_squared(v)
        guard lengthSquared.isFinite, lengthSquared > minLengthSquared else {
            return identityQuaternion
        }
        return simd_quatf(vector: v / lengthSquared.squareRoot())
    }
}
