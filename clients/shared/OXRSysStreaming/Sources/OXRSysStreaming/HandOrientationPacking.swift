// SPDX-License-Identifier: MPL-2.0

import Foundation
import simd

private let smallestThreeMaxAbs: Float = 0.70710678118654752440 // 1 / sqrt(2)
private let smallestThreeQuantMax: Int32 = 511                  // 10-bit signed symmetric [-511, +511]
private let smallestThreeQuantScale: Float = Float(smallestThreeQuantMax) / smallestThreeMaxAbs
private let smallestThreeDequantScale: Float = smallestThreeMaxAbs / Float(smallestThreeQuantMax)

private func encodeSigned10Bit(_ value: Float) -> UInt32 {
    let clamped = min(max(value, -smallestThreeMaxAbs), smallestThreeMaxAbs)
    let rounded = Int32((clamped * smallestThreeQuantScale).rounded(.toNearestOrAwayFromZero))
    let quantized = min(max(rounded, -smallestThreeQuantMax), smallestThreeQuantMax)
    return UInt32(bitPattern: quantized) & 0x3FF
}

private func decodeSigned10Bit(_ bits: UInt32) -> Float {
    let masked = bits & 0x3FF
    let signedValue: Int32 = masked >= 512 ? (Int32(masked) - 1024) : Int32(masked)
    let clamped = min(max(signedValue, -smallestThreeQuantMax), smallestThreeQuantMax)
    return Float(clamped) * smallestThreeDequantScale
}

/// Packs a unit quaternion `(x, y, z, w)` into a 32-bit smallest-three representation matching
/// `oxr::protocol::PackSmallestThreeQuaternion` in `common/HandOrientationPacking.h`.
///
/// Bit layout:
/// - Bits `[31:30]`: `3 - largestIndex` (`x=0, y=1, z=2, w=3`), so identity `(0, 0, 0, 1)` packs to `0`.
/// - Bits `[29:20]`, `[19:10]`, `[9:0]`: three 10-bit two's-complement signed components in `[-511, +511]`
///   covering `[-1/sqrt(2), +1/sqrt(2)]` in ascending `(x, y, z, w)` index order.
public func packSmallestThreeQuaternion(x: Float, y: Float, z: Float, w: Float) -> UInt32 {
    let lenSq = x * x + y * y + z * z + w * w
    guard x.isFinite, y.isFinite, z.isFinite, w.isFinite, lenSq > 1e-12 else {
        return 0
    }

    let invLen = 1.0 / lenSq.squareRoot()
    var components: [Float] = [x * invLen, y * invLen, z * invLen, w * invLen]

    var largestIndex: UInt32 = 0
    var maxAbs = abs(components[0])
    for i in 1..<4 {
        let absVal = abs(components[i])
        if absVal > maxAbs {
            maxAbs = absVal
            largestIndex = UInt32(i)
        }
    }

    // Canonicalize hemisphere so q and -q pack identically and the dropped component is positive.
    if components[Int(largestIndex)] < 0.0 {
        for i in 0..<4 {
            components[i] = -components[i]
        }
    }

    var encoded: (UInt32, UInt32, UInt32) = (0, 0, 0)
    var outIdx = 0
    for i in 0..<4 {
        if UInt32(i) == largestIndex {
            continue
        }
        let bits = encodeSigned10Bit(components[i])
        switch outIdx {
        case 0: encoded.0 = bits
        case 1: encoded.1 = bits
        default: encoded.2 = bits
        }
        outIdx += 1
    }

    let encodedIndex = 3 - largestIndex
    return (encodedIndex << 30) | (encoded.0 << 20) | (encoded.1 << 10) | encoded.2
}

/// Packs a `simd_quatf` into the 32-bit smallest-three wire format.
public func packSmallestThreeQuaternion(_ quaternion: simd_quatf) -> UInt32 {
    let v = quaternion.vector
    return packSmallestThreeQuaternion(x: v.x, y: v.y, z: v.z, w: v.w)
}

/// Unpacks a 32-bit smallest-three packed quaternion into a unit `(x, y, z, w)` tuple.
public func unpackSmallestThreeQuaternion(_ packed: UInt32) -> (x: Float, y: Float, z: Float, w: Float) {
    let largestIndex = 3 - ((packed >> 30) & 0x3)
    let d0 = decodeSigned10Bit(packed >> 20)
    let d1 = decodeSigned10Bit(packed >> 10)
    let d2 = decodeSigned10Bit(packed)

    let sumSq = d0 * d0 + d1 * d1 + d2 * d2
    let largest: Float = sumSq < 1.0 ? (1.0 - sumSq).squareRoot() : 0.0

    let decoded = [d0, d1, d2]
    var components: [Float] = [0, 0, 0, 0]
    var inIdx = 0
    for i in 0..<4 {
        if UInt32(i) == largestIndex {
            components[i] = largest
        } else {
            components[i] = decoded[inIdx]
            inIdx += 1
        }
    }

    let lenSq = components[0] * components[0] + components[1] * components[1] +
                components[2] * components[2] + components[3] * components[3]
    if lenSq > 0.0 {
        let invLen = 1.0 / lenSq.squareRoot()
        return (components[0] * invLen,
                components[1] * invLen,
                components[2] * invLen,
                components[3] * invLen)
    }
    return (0, 0, 0, 1)
}

/// Unpacks a 32-bit smallest-three packed quaternion into a unit `simd_quatf`.
public func unpackSmallestThreeQuaternionSIMD(_ packed: UInt32) -> simd_quatf {
    let q = unpackSmallestThreeQuaternion(packed)
    return simd_quatf(ix: q.x, iy: q.y, iz: q.z, r: q.w)
}
