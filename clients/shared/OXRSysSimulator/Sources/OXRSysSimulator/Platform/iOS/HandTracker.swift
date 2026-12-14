// SPDX-License-Identifier: MPL-2.0

#if os(iOS)
// HandTracker.swift — Detects hand joints via Vision on ARKit frames.

import ARKit
import os
import UIKit
import Vision

struct DetectedHand: Sendable {
    let isLeft: Bool
    let joints: [SIMD3<Float>]
    let wristPosition: SIMD3<Float>
    let wristRotation: simd_quatf
}

final class HandTracker: @unchecked Sendable {
    private struct State: Sendable {
        var frameCounter = 0
        var isProcessing = false
        var latestHands: [DetectedHand] = []
        // Rear camera sensor is natively upright in landscape-right (home button on right).
        var exifOrientation: CGImagePropertyOrientation = .up
    }

    private let request = VNDetectHumanHandPoseRequest()
    private let visionQueue = DispatchQueue(label: "oxr.vision.hands", qos: .userInitiated)
    private let state = OSAllocatedUnfairLock(initialState: State())
    private var orientationObserver: NSObjectProtocol?

    static let minConfidence: Float = 0.25
    static let wristToMCPMeters: Float = 0.10
    static let detectionInterval = 4

    init() {
        request.maximumHandCount = 2
        orientationObserver = NotificationCenter.default.addObserver(
            forName: UIDevice.orientationDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshOrientation()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                Task { @MainActor [weak self] in
                    self?.refreshOrientation()
                }
            }
        }
        Task { @MainActor [weak self] in
            self?.refreshOrientation()
        }
    }

    deinit {
        if let orientationObserver {
            NotificationCenter.default.removeObserver(orientationObserver)
        }
    }

    @MainActor
    func refreshOrientation() {
        let current = state.withLock { $0.exifOrientation }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let interfaceOrientation = (
            scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        )?.effectiveGeometry.interfaceOrientation ?? .unknown

        let resolved: CGImagePropertyOrientation
        if interfaceOrientation != .unknown {
            resolved = HandPoseMath.exifOrientation(
                interfaceOrientationRaw: interfaceOrientation.rawValue,
                fallback: current
            )
        } else {
            resolved = HandPoseMath.exifOrientation(
                deviceOrientationRaw: UIDevice.current.orientation.rawValue,
                fallback: current
            )
        }
        state.withLock { $0.exifOrientation = resolved }
    }

    func reset() {
        state.withLock { state in
            state.frameCounter = 0
            state.latestHands = []
        }
    }

    func detect(frame: ARFrame) -> [DetectedHand] {
        let (shouldRun, cachedHands, orientation) = state.withLock { state -> (Bool, [DetectedHand], CGImagePropertyOrientation) in
            state.frameCounter += 1
            guard state.frameCounter % HandTracker.detectionInterval == 0,
                  !state.isProcessing else {
                return (false, state.latestHands, state.exifOrientation)
            }
            state.isProcessing = true
            return (true, state.latestHands, state.exifOrientation)
        }
        guard shouldRun else { return cachedHands }

        let pixelBuffer = frame.capturedImage
        let intrinsics = frame.camera.intrinsics
        let camTransform = frame.camera.transform
        let imageSize = frame.camera.imageResolution

        visionQueue.async { [weak self] in
            guard let self else { return }
            let hands = self.runVision(
                pixelBuffer: pixelBuffer,
                intrinsics: intrinsics,
                camTransform: camTransform,
                imageSize: imageSize,
                orientation: orientation
            )
            self.state.withLock { state in
                state.latestHands = hands
                state.isProcessing = false
            }
        }

        return cachedHands
    }

    private func runVision(
        pixelBuffer: CVPixelBuffer,
        intrinsics: simd_float3x3,
        camTransform: simd_float4x4,
        imageSize: CGSize,
        orientation: CGImagePropertyOrientation
    ) -> [DetectedHand] {
        let handler = VNImageRequestHandler(
            cvPixelBuffer: pixelBuffer,
            orientation: orientation,
            options: [:]
        )
        guard (try? handler.perform([request])) != nil,
              let observations = request.results,
              !observations.isEmpty else { return [] }

        return observations.compactMap {
            buildHand(
                from: $0,
                intrinsics: intrinsics,
                camTransform: camTransform,
                imageSize: imageSize,
                orientation: orientation
            )
        }
    }

    private func buildHand(
        from obs: VNHumanHandPoseObservation,
        intrinsics: simd_float3x3,
        camTransform: simd_float4x4,
        imageSize: CGSize,
        orientation: CGImagePropertyOrientation
    ) -> DetectedHand? {
        guard let all = try? obs.recognizedPoints(.all) else { return nil }

        let isLeft: Bool
        if #available(iOS 15, *) {
            isLeft = obs.chirality == .left
        } else {
            isLeft = false
        }

        guard let wristPt = all[.wrist], wristPt.confidence > HandTracker.minConfidence,
              let mcpPt = all[.middleMCP], mcpPt.confidence > HandTracker.minConfidence else {
            return nil
        }

        let fx = intrinsics[0][0]
        let fy = intrinsics[1][1]
        guard fx.isFinite, fy.isFinite, fx > 0, fy > 0 else { return nil }

        let wristPixels = HandPoseMath.visionToPixel(
            wristPt.location,
            imageSize: imageSize,
            orientation: orientation
        )
        let mcpPixels = HandPoseMath.visionToPixel(
            mcpPt.location,
            imageSize: imageSize,
            orientation: orientation
        )
        let pixelDist = simd_length(SIMD2<Float>(
            Float(mcpPixels.x - wristPixels.x),
            Float(mcpPixels.y - wristPixels.y)
        ))
        guard pixelDist.isFinite, pixelDist > 8 else { return nil }
        let depth = HandTracker.wristToMCPMeters * fx / pixelDist
        guard depth.isFinite, depth > 0 else { return nil }

        let joints = buildJoints26(
            all: all,
            depth: depth,
            intrinsics: intrinsics,
            camTransform: camTransform,
            imageSize: imageSize,
            orientation: orientation
        )
        let wristWorld = unproject(
            visionPoint: wristPt.location,
            depth: depth,
            intrinsics: intrinsics,
            camTransform: camTransform,
            imageSize: imageSize,
            orientation: orientation
        )
        let rotation = buildRotation(
            all: all,
            depth: depth,
            intrinsics: intrinsics,
            camTransform: camTransform,
            imageSize: imageSize,
            orientation: orientation,
            wristWorld: wristWorld,
            isLeft: isLeft
        )

        return DetectedHand(
            isLeft: isLeft,
            joints: joints,
            wristPosition: wristWorld,
            wristRotation: rotation
        )
    }

    private func buildJoints26(
        all: [VNHumanHandPoseObservation.JointName: VNRecognizedPoint],
        depth: Float,
        intrinsics: simd_float3x3,
        camTransform: simd_float4x4,
        imageSize: CGSize,
        orientation: CGImagePropertyOrientation
    ) -> [SIMD3<Float>] {
        func joint(_ name: VNHumanHandPoseObservation.JointName) -> SIMD3<Float> {
            wp(
                all[name],
                depth: depth,
                intrinsics: intrinsics,
                camTransform: camTransform,
                imageSize: imageSize,
                orientation: orientation
            )
        }

        let wrist = joint(.wrist)
        func meta(_ name: VNHumanHandPoseObservation.JointName) -> SIMD3<Float> {
            wrist + (joint(name) - wrist) * 0.5
        }
        let middleMCP = joint(.middleMCP)
        let palm = (wrist + middleMCP) * 0.5

        return [
            palm,
            wrist,
            joint(.thumbCMC),
            joint(.thumbMP),
            joint(.thumbIP),
            joint(.thumbTip),
            meta(.indexMCP),
            joint(.indexMCP),
            joint(.indexPIP),
            joint(.indexDIP),
            joint(.indexTip),
            meta(.middleMCP),
            joint(.middleMCP),
            joint(.middlePIP),
            joint(.middleDIP),
            joint(.middleTip),
            meta(.ringMCP),
            joint(.ringMCP),
            joint(.ringPIP),
            joint(.ringDIP),
            joint(.ringTip),
            meta(.littleMCP),
            joint(.littleMCP),
            joint(.littlePIP),
            joint(.littleDIP),
            joint(.littleTip),
        ]
    }

    private func buildRotation(
        all: [VNHumanHandPoseObservation.JointName: VNRecognizedPoint],
        depth: Float,
        intrinsics: simd_float3x3,
        camTransform: simd_float4x4,
        imageSize: CGSize,
        orientation: CGImagePropertyOrientation,
        wristWorld: SIMD3<Float>,
        isLeft: Bool
    ) -> simd_quatf {
        let indexMCP = wp(
            all[.indexMCP],
            depth: depth,
            intrinsics: intrinsics,
            camTransform: camTransform,
            imageSize: imageSize,
            orientation: orientation
        )
        let littleMCP = wp(
            all[.littleMCP],
            depth: depth,
            intrinsics: intrinsics,
            camTransform: camTransform,
            imageSize: imageSize,
            orientation: orientation
        )
        let middleTip = wp(
            all[.middleTip],
            depth: depth,
            intrinsics: intrinsics,
            camTransform: camTransform,
            imageSize: imageSize,
            orientation: orientation
        )

        return HandPoseMath.buildRotation(
            wrist: wristWorld,
            middleTip: middleTip,
            indexMCP: indexMCP,
            littleMCP: littleMCP,
            isLeft: isLeft
        )
    }

    private func wp(
        _ point: VNRecognizedPoint?,
        depth: Float,
        intrinsics: simd_float3x3,
        camTransform: simd_float4x4,
        imageSize: CGSize,
        orientation: CGImagePropertyOrientation
    ) -> SIMD3<Float> {
        guard let point, point.confidence > HandTracker.minConfidence else {
            return unproject(
                visionPoint: CGPoint(x: 0.5, y: 0.5),
                depth: depth,
                intrinsics: intrinsics,
                camTransform: camTransform,
                imageSize: imageSize,
                orientation: orientation
            )
        }

        return unproject(
            visionPoint: point.location,
            depth: depth,
            intrinsics: intrinsics,
            camTransform: camTransform,
            imageSize: imageSize,
            orientation: orientation
        )
    }

    private func unproject(
        visionPoint: CGPoint,
        depth: Float,
        intrinsics: simd_float3x3,
        camTransform: simd_float4x4,
        imageSize: CGSize,
        orientation: CGImagePropertyOrientation
    ) -> SIMD3<Float> {
        let px = HandPoseMath.visionToPixel(
            visionPoint,
            imageSize: imageSize,
            orientation: orientation
        )
        let fx = intrinsics[0][0]
        let fy = intrinsics[1][1]
        let cx = intrinsics[2][0]
        let cy = intrinsics[2][1]

        let xCam = (Float(px.x) - cx) * depth / fx
        let yCam = -(Float(px.y) - cy) * depth / fy
        let camPoint = SIMD4<Float>(xCam, yCam, -depth, 1)

        let world4 = camTransform * camPoint
        return SIMD3<Float>(world4.x, world4.y, world4.z)
    }
}
#endif
