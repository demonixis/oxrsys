// SPDX-License-Identifier: MPL-2.0

import ARKit
import CompositorServices
import CoreVideo
import Metal
import OXRSysStreaming
import os
import simd

nonisolated private enum ImmersiveRendererConstants {
    // 2, not 3: the CompositorServices frame clock is the real pacer, so a third in-flight buffer
    // only lets the CPU drift an extra frame ahead — pure added latency (~1 frame, ~11 ms @ 90 Hz)
    // with no throughput gain for a video blit. Drop to 2 to shave that frame.
    static let maxBuffersInFlight = 2
    // Keep a late GPU from blocking the compositor render executor for seconds. A timeout only
    // skips this iteration; the same fence is checked again before another frame is acquired.
    static let gpuWaitTimeoutMS: UInt64 = 10
    // The assumed scene depth for reprojection, shared by the depth-buffer clear (compositor
    // positional warp) and the shader's planar translation warp so the two can never disagree.
    static let reprojectionPlaneDistance: Float = 2.0
}

extension LayerRenderer.Clock.Instant {
    nonisolated var timeInterval: TimeInterval {
        let components = LayerRenderer.Clock.Instant.epoch.duration(to: self).components
        let nanoseconds = TimeInterval(components.attoseconds / 1_000_000_000)
        return TimeInterval(components.seconds) + (nanoseconds / TimeInterval(NSEC_PER_SEC))
    }
}

final class ImmersiveRendererTaskExecutor: TaskExecutor {
    private let queue = DispatchQueue(label: "oxr.visionos.immersive-render", qos: .userInteractive)

    func enqueue(_ job: UnownedJob) {
        queue.async {
            job.runSynchronously(on: self.asUnownedSerialExecutor())
        }
    }

    nonisolated func asUnownedSerialExecutor() -> UnownedTaskExecutor {
        UnownedTaskExecutor(ordinary: self)
    }

    static let shared = ImmersiveRendererTaskExecutor()
}

actor ImmersiveRenderer {
    private let layerRenderer: LayerRenderer
    private unowned let appModel: AppModel
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let worldTracking: WorldTrackingProvider
    private let textureCache: CVMetalTextureCache
    private let pipelineState: MTLRenderPipelineState
    private let endFrameEvent: MTLSharedEvent

    private var committedFrameIndex: UInt64 = UInt64(ImmersiveRendererConstants.maxBuffersInFlight)
    private var lastMeasuredPresentationNs: Int64 = 0
    private var stalePolicy = StaleFramePolicy()
    private var refreshEstimator = DisplayRefreshEstimator()
    private var didLogProjection = false

    /// Per-eye reprojection data for the fragment shader: the rotation from the current-eye frame
    /// into the render-eye frame, plus that eye's frustum tangents.
    struct ReprojData {
        var rot: simd_float3x3        // current-eye → render-eye rotation (R_render⁻¹ · R_current)
        var tangents: SIMD4<Float>    // (left, right, up, down) positive tangent magnitudes
        var translation: SIMD3<Float> // (current − render) eye position in the render-eye frame, ÷ plane distance
    }

    /// Normalized video-range conversion constants consumed by the Metal shader:
    /// (luma offset, luma scale, chroma center, chroma scale).
    struct VideoColorParams {
        var range: SIMD4<Float>
    }

    /// Post-processing parameters (sharpening, stale-frame presentation). Layout matches Metal
    /// `PostFXParams`; the shader derives the sharpening tap size from the video texture itself.
    struct PostFXParams {
        var sharpen: Float = 0 // 0 = off
        var brightness: Float = 1
        var staleFrame: Float = 0 // 1 = rotation-only stale frame
        var stallPulse: Float = 0 // 0 = no reconnecting indicator
    }

    init(layerRenderer: LayerRenderer, appModel: AppModel, worldTracking: WorldTrackingProvider) {
        self.layerRenderer = layerRenderer
        self.appModel = appModel
        self.worldTracking = worldTracking
        self.device = layerRenderer.device
        self.commandQueue = layerRenderer.device.makeCommandQueue()!

        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        self.textureCache = cache!

        let library = device.makeDefaultLibrary()!
        let pipelineDescriptor = MTLRenderPipelineDescriptor()
        pipelineDescriptor.label = "VisionStereoPipeline"
        pipelineDescriptor.vertexFunction = library.makeFunction(name: "stereoImmersiveVertex")
        pipelineDescriptor.fragmentFunction = library.makeFunction(name: "stereoImmersiveFragment")
        pipelineDescriptor.colorAttachments[0].pixelFormat = layerRenderer.configuration.colorFormat
        pipelineDescriptor.depthAttachmentPixelFormat = layerRenderer.configuration.depthFormat
        pipelineDescriptor.maxVertexAmplificationCount =
            layerRenderer.configuration.layout == .layered ? max(layerRenderer.properties.viewCount, 1) : 1
        self.pipelineState = try! device.makeRenderPipelineState(descriptor: pipelineDescriptor)

        self.endFrameEvent = device.makeSharedEvent()!
        self.endFrameEvent.signaledValue = committedFrameIndex
    }

    @MainActor
    static func startRenderLoop(_ layerRenderer: LayerRenderer, appModel: AppModel, worldTracking: WorldTrackingProvider) {
        let presentationID = appModel.immersivePresentationID
        Task(executorPreference: ImmersiveRendererTaskExecutor.shared) {
            let renderer = ImmersiveRenderer(layerRenderer: layerRenderer, appModel: appModel, worldTracking: worldTracking)
            await renderer.renderLoop(presentationID: presentationID)
        }
    }

    private func renderLoop(presentationID: UInt64) async {
        while true {
            if layerRenderer.state == .invalidated {
                await MainActor.run {
                    appModel.immersiveSpaceDidClose(presentationID: presentationID)
                }
                return
            }

            if layerRenderer.state == .paused {
                await MainActor.run {
                    guard appModel.immersivePresentationID == presentationID, appModel.wantsImmersiveSpace else { return }
                    appModel.immersiveSpaceState = .inTransition
                }
                layerRenderer.waitUntilRunning()
                guard layerRenderer.state == .running else { continue }
                await MainActor.run {
                    guard appModel.immersivePresentationID == presentationID, appModel.wantsImmersiveSpace else { return }
                    appModel.immersiveSpaceState = .open
                    // References may have been dropped while the view was hidden.
                    appModel.requestKeyframe()
                }
                continue
            }

            // Nothing is streaming: the connection dropped and the ARKit providers were stopped,
            // but the immersive space is still open. Every frame here would query a stopped
            // provider, get no device anchor and present a drawable the compositor discards —
            // which is how the client ended up spinning the GPU at full rate against a dead
            // session, logging "this drawable won't be presented" indefinitely. Idle until a
            // stream comes back (or the space is dismissed and the layer is invalidated).
            guard appModel.isPresentingStream() else {
                lastMeasuredPresentationNs = 0
                stalePolicy = StaleFramePolicy()
                try? await Task.sleep(for: .milliseconds(50))
                continue
            }

            autoreleasepool {
                renderFrame()
            }
        }
    }

    private func renderFrame() {
        guard endFrameEvent.wait(
            untilSignaledValue: committedFrameIndex - UInt64(ImmersiveRendererConstants.maxBuffersInFlight),
            timeoutMS: ImmersiveRendererConstants.gpuWaitTimeoutMS
        ) else {
            return
        }
        // Compositor Services owns a finite frame pool. Do not acquire a frame until the GPU slot
        // is reusable, because returning after queryNextFrame() can strand that frame in the pool.
        guard let frame = layerRenderer.queryNextFrame() else { return }

        frame.startUpdate()
        frame.endUpdate()

        guard let timing = frame.predictTiming() else { return }
        LayerRenderer.Clock().wait(until: timing.optimalInputTime)

        guard let commandBuffer = commandQueue.makeCommandBuffer() else { return }

        let drawables = frame.queryDrawables()
        guard !drawables.isEmpty else { return }

        // Tracking can be unavailable for the first frames while ARKit starts. A nil anchor is a
        // supported Compositor Services mode: the frame is still presented, but without the
        // compositor's predicted-pose adjustment. Most importantly, every queried drawable still
        // completes its normal encode/present lifecycle instead of being stranded in the pool.
        let presentationTime = drawables[0].frameTiming.presentationTime.timeInterval
        let deviceAnchor = worldTracking.queryDeviceAnchor(atTimestamp: presentationTime)

        // Keep head tracking sampled at the display's actual refresh rate.
        if let interval = refreshEstimator.update(presentationNs: Int64(presentationTime * 1_000_000_000)) {
            let appModel = appModel
            Task { @MainActor in
                appModel.noteDisplayRefreshInterval(nanoseconds: interval)
            }
        }

        frame.startSubmission()
        for (drawableIndex, drawable) in drawables.enumerated() {
            render(drawable: drawable, deviceAnchor: deviceAnchor, commandBuffer: commandBuffer,
                   isFirstDrawable: drawableIndex == 0)
        }

        committedFrameIndex += 1
        commandBuffer.encodeSignalEvent(endFrameEvent, value: committedFrameIndex)
        commandBuffer.commit()
        frame.endSubmission()
    }

    private func render(drawable: LayerRenderer.Drawable,
                        deviceAnchor: DeviceAnchor?,
                        commandBuffer: MTLCommandBuffer,
                        isFirstDrawable: Bool) {
        let presentationTime = drawable.frameTiming.presentationTime.timeInterval
        drawable.deviceAnchor = deviceAnchor

        publishEyeProjection(drawable)

        // Pair the displayed frame with the render pose it was drawn for, and reproject it into
        // the live head pose — rotation exactly, translation against the shared depth plane. The
        // compositor still does its small predicted→actual pass via deviceAnchor; this handles
        // the larger render-pose→now delta (the full pipeline latency).
        let frame = appModel.currentFrame()
        let currentPose = deviceAnchor.map {
            (position: headPosition(from: $0), orientation: headOrientation(from: $0))
        }
        let nowNs = Int64(presentationTime * 1_000_000_000)
        let renderPoseSelection = appModel.selectRenderPose(
            forPresentationTimeNs: frame.presentationTimeNs,
            decodeTimeNs: frame.decodeTimeNs,
            nowNs: nowNs
        )
        // A frame that has stayed on screen too long (a Wi-Fi burst, a stalled decoder) is kept
        // world-locked by a rotation-only warp against its own render pose, then dimmed.
        let exactPose = appModel.exactRenderPose(forPresentationTimeNs: frame.presentationTimeNs)
        let frameAgeNs: Int64? = frame.pixelBuffer != nil && frame.decodeTimeNs > 0
            ? max(nowNs - frame.decodeTimeNs, 0)
            : nil
        let presentation = stalePolicy.decide(frameAgeNs: frameAgeNs,
                                              hasFullPose: renderPoseSelection != nil,
                                              hasExactPose: exactPose != nil)
        let reprojResult: (data: [ReprojData], applied: Bool)
        switch presentation.warp {
        case .full:
            reprojResult = reprojectionData(drawable: drawable, currentPose: currentPose,
                                            renderPose: renderPoseSelection?.pose, rotationOnly: false)
        case .rotationOnly:
            reprojResult = reprojectionData(drawable: drawable, currentPose: currentPose,
                                            renderPose: exactPose, rotationOnly: true)
        case .none:
            reprojResult = reprojectionData(drawable: drawable, currentPose: currentPose,
                                            renderPose: nil, rotationOnly: false)
        }
        var reprojData = reprojResult.data

        // Measure decode-to-photon latency on first display, and report displayed frame age,
        // stale reuses, reprojection count, and pose fallbacks once per display refresh so the
        // server's prediction horizon and ABR controller observe real presentation health.
        if isFirstDrawable {
            if frame.pixelBuffer != nil, frame.presentationTimeNs != 0, frame.decodeTimeNs > 0 {
                let isReusedFrame = frame.presentationTimeNs == lastMeasuredPresentationNs
                if !isReusedFrame {
                    lastMeasuredPresentationNs = frame.presentationTimeNs
                }
                let displayLatencyMs = Double(nowNs - frame.decodeTimeNs) / 1_000_000.0
                let usedRenderPoseFallback = !isReusedFrame &&
                    presentation.warp == .full &&
                    (renderPoseSelection?.usedFallback == true)
                appModel.noteFrameDisplayed(
                    displayLatencyMs: displayLatencyMs,
                    isReusedFrame: isReusedFrame,
                    reprojected: isReusedFrame && reprojResult.applied,
                    usedRenderPoseFallback: usedRenderPoseFallback
                )
            } else if frame.pixelBuffer == nil {
                lastMeasuredPresentationNs = 0
            }
        }

        // Bind color params unconditionally (default 8-bit) so the fragment shader never reads an
        // unbound buffer(1) on frames that draw before the first decoded pixel buffer arrives.
        var colorParams = VideoColorParams(range: SIMD4<Float>(16.0 / 255.0, 255.0 / 219.0,
                                                               128.0 / 255.0, 255.0 / 224.0))
        var lumaTexture: MTLTexture?
        var chromaTexture: MTLTexture?
        if let pixelBuffer = frame.pixelBuffer {
            let is10Bit = CVPixelBufferGetPixelFormatType(pixelBuffer) ==
                kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            if is10Bit {
                // 10-bit bi-planar samples occupy the high 10 bits of each 16-bit Metal channel.
                // Use their exact normalized code values instead of approximating them as 8-bit.
                colorParams.range = SIMD4<Float>(4096.0 / 65535.0, 65535.0 / 56064.0,
                                                 32768.0 / 65535.0, 65535.0 / 57344.0)
            }
            let lumaFormat: MTLPixelFormat = is10Bit ? .r16Unorm : .r8Unorm
            let chromaFormat: MTLPixelFormat = is10Bit ? .rg16Unorm : .rg8Unorm
            if let luma = makeTexture(from: pixelBuffer, plane: 0, format: lumaFormat),
               let chroma = makeTexture(from: pixelBuffer, plane: 1, format: chromaFormat) {
                lumaTexture = luma
                chromaTexture = chroma
            }
        }

        // Foveation inverse-warp params (passthrough unless the server is foveating). Static per
        // connection; bound every frame so the shader's buffer(2) is always populated.
        var fovParams = appModel.foveationParams()

        // Post-process (contrast-adaptive sharpening); sharpen == 0 is a passthrough. A stale
        // frame is dimmed, and a stalled stream shows a ring pulsing once a second unless the
        // server says it is only waiting for the app.
        var postfx = PostFXParams(sharpen: appModel.sharpenStrength())
        postfx.brightness = presentation.brightness
        postfx.staleFrame = presentation.warp == .rotationOnly ? 1 : 0
        if presentation.showsStallIndicator && !appModel.isServerWaitingForApp() {
            let phase = Float(nowNs % 1_000_000_000) / 1_000_000_000
            postfx.stallPulse = 0.35 + 0.35 * (1 + sin(phase * 2 * .pi)) / 2
        }

        func encodeStereoDraw(
            on encoder: MTLRenderCommandEncoder,
            baseEyeIndex: UInt32,
            lumaTexture: MTLTexture,
            chromaTexture: MTLTexture
        ) {
            var eyeIndex = baseEyeIndex
            encoder.setVertexBytes(&eyeIndex, length: MemoryLayout<UInt32>.stride, index: 0)
            encoder.setFragmentBytes(&reprojData,
                                     length: MemoryLayout<ReprojData>.stride * reprojData.count,
                                     index: 0)
            encoder.setFragmentTexture(lumaTexture, index: 0)
            encoder.setFragmentTexture(chromaTexture, index: 1)
            encoder.setFragmentBytes(&colorParams,
                                     length: MemoryLayout<VideoColorParams>.stride,
                                     index: 1)
            encoder.setFragmentBytes(&fovParams,
                                     length: MemoryLayout<FoveationShaderParams>.stride,
                                     index: 2)
            encoder.setFragmentBytes(&postfx,
                                     length: MemoryLayout<PostFXParams>.stride,
                                     index: 3)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }

        if layerRenderer.configuration.layout == .layered {
            if let colorTexture = drawable.colorTextures.first,
               let depthTexture = drawable.depthTextures.first {
                let renderPassDescriptor = makeRenderPassDescriptor(
                    drawable: drawable,
                    colorTexture: colorTexture,
                    depthTexture: depthTexture,
                    slice: 0,
                    loadAction: .clear,
                    rasterizationRateMap: drawable.rasterizationRateMaps.first,
                    viewIndex: 0
                )
                renderPassDescriptor.renderTargetArrayLength = drawable.views.count

                if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) {
                    encoder.label = "Vision Stereo Encoder (Layered)"
                    // Skip drawing before the first decoded frame (or if texture creation fails)
                    // so Metal never executes the fragment shader with unbound textures; the pass
                    // loadAction already clears the target to opaque black.
                    if let lumaTexture, let chromaTexture {
                        encoder.setRenderPipelineState(pipelineState)

                        let viewports = drawable.views.map { $0.textureMap.viewport }
                        encoder.setViewports(viewports)

                        if drawable.views.count > 1 {
                            var viewMappings = drawable.views.enumerated().map { index, view in
                                MTLVertexAmplificationViewMapping(
                                    viewportArrayIndexOffset: UInt32(index),
                                    renderTargetArrayIndexOffset: UInt32(view.textureMap.sliceIndex)
                                )
                            }
                            encoder.setVertexAmplificationCount(viewports.count, viewMappings: &viewMappings)
                        }

                        encodeStereoDraw(
                            on: encoder,
                            baseEyeIndex: 0,
                            lumaTexture: lumaTexture,
                            chromaTexture: chromaTexture
                        )
                    }
                    encoder.endEncoding()
                }
            }
        } else {
            // Dedicated (or per-view) fallback: render each view into its mapped color/depth
            // texture and array slice without vertex amplification.
            var clearedTargets = Set<Int>()
            for (viewIndex, view) in drawable.views.enumerated() {
                let textureIndex = view.textureMap.textureIndex
                let sliceIndex = view.textureMap.sliceIndex
                guard textureIndex < drawable.colorTextures.count,
                      textureIndex < drawable.depthTextures.count else {
                    continue
                }

                let targetKey = (textureIndex << 16) | sliceIndex
                let loadAction: MTLLoadAction = clearedTargets.insert(targetKey).inserted ? .clear : .load
                let rateMap = textureIndex < drawable.rasterizationRateMaps.count
                    ? drawable.rasterizationRateMaps[textureIndex]
                    : nil
                let renderPassDescriptor = makeRenderPassDescriptor(
                    drawable: drawable,
                    colorTexture: drawable.colorTextures[textureIndex],
                    depthTexture: drawable.depthTextures[textureIndex],
                    slice: sliceIndex,
                    loadAction: loadAction,
                    rasterizationRateMap: rateMap,
                    viewIndex: viewIndex
                )

                if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) {
                    encoder.label = "Vision Stereo Encoder (View \(viewIndex))"
                    if let lumaTexture, let chromaTexture {
                        encoder.setRenderPipelineState(pipelineState)
                        encoder.setViewport(view.textureMap.viewport)
                        encodeStereoDraw(
                            on: encoder,
                            baseEyeIndex: UInt32(viewIndex),
                            lumaTexture: lumaTexture,
                            chromaTexture: chromaTexture
                        )
                    }
                    encoder.endEncoding()
                }
            }
        }

        drawable.encodePresent(commandBuffer: commandBuffer)
    }

    private func makeRenderPassDescriptor(drawable: LayerRenderer.Drawable,
                                          colorTexture: MTLTexture,
                                          depthTexture: MTLTexture,
                                          slice: Int,
                                          loadAction: MTLLoadAction,
                                          rasterizationRateMap: MTLRasterizationRateMap?,
                                          viewIndex: Int) -> MTLRenderPassDescriptor {
        let renderPassDescriptor = MTLRenderPassDescriptor()
        renderPassDescriptor.colorAttachments[0].texture = colorTexture
        renderPassDescriptor.colorAttachments[0].slice = slice
        renderPassDescriptor.colorAttachments[0].loadAction = loadAction
        renderPassDescriptor.colorAttachments[0].storeAction = .store
        renderPassDescriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        // visionOS reprojects each presented frame using drawable.deviceAnchor + the depth buffer,
        // which is the only client-side compensation for head *translation* (up/down/sway). Clear
        // depth to a ~2 m head-locked plane so the compositor applies that parallax and translation
        // feels responsive rather than lagging the full round-trip. The tradeoff is some "swim" on
        // content far from 2 m; the real fix is streaming a real depth buffer (6DOF timewarp).
        let clip = drawable.computeProjection(viewIndex: viewIndex)
            * SIMD4<Float>(0, 0, -ImmersiveRendererConstants.reprojectionPlaneDistance, 1)
        renderPassDescriptor.depthAttachment.texture = depthTexture
        renderPassDescriptor.depthAttachment.slice = slice
        renderPassDescriptor.depthAttachment.loadAction = loadAction
        renderPassDescriptor.depthAttachment.storeAction = .store
        renderPassDescriptor.depthAttachment.clearDepth = clip.w != 0 ? Double(clip.z / clip.w) : 0
        renderPassDescriptor.rasterizationRateMap = rasterizationRateMap
        return renderPassDescriptor
    }

    /// Frustum tangents (left, right, up, down; positive magnitudes — the same order the
    /// deprecated `view.tangents` used) derived from the drawable's projection matrix.
    /// The matrix maps view space looking down -Z with w_clip = -z (the depth-clear code
    /// already depends on this convention working on device), so the NDC edge conditions
    /// A·tR - C = 1, A·tL + C = 1, B·tU - D = 1, B·tD + D = 1 invert to the forms below,
    /// with A = P00, B = P11, C = P20, D = P21.
    private func frustumTangents(drawable: LayerRenderer.Drawable, viewIndex: Int) -> SIMD4<Float> {
        let p = drawable.computeProjection(viewIndex: viewIndex)
        let left = (1 - p.columns.2.x) / p.columns.0.x
        let right = (1 + p.columns.2.x) / p.columns.0.x
        let up = (1 + p.columns.2.y) / p.columns.1.y
        let down = (1 - p.columns.2.y) / p.columns.1.y
        return SIMD4<Float>(left, right, up, down)
    }

    /// Builds per-eye reprojection data: the rotation mapping a current-eye ray into the render
    /// pose's eye frame, that eye's frustum tangents, and the eye-position delta for the planar
    /// translation warp. Identity rotation + zero translation (no render pose yet, or no head
    /// motion since the frame was rendered) is an exact passthrough. `rotationOnly` keeps the
    /// rotation and drops all translation, for stale frames.
    private func reprojectionData(drawable: LayerRenderer.Drawable,
                                  currentPose: (position: SIMD3<Float>, orientation: simd_quatf)?,
                                  renderPose: RenderPose?,
                                  rotationOnly: Bool) -> (data: [ReprojData], applied: Bool) {
        let viewCount = max(drawable.views.count, 1)
        var data: [ReprojData] = (0..<viewCount).map { index in
            let tangents = index < drawable.views.count
                ? frustumTangents(drawable: drawable, viewIndex: index)
                : SIMD4<Float>(1, 1, 1, 1)
            return ReprojData(rot: matrix_identity_float3x3, tangents: tangents, translation: .zero)
        }

        guard let currentPose, let renderPose,
              rotationOnly || renderPose.canReproject(from: RenderPose(
                position: currentPose.position, orientation: currentPose.orientation
              )) else {
            return (data, false)
        }

        // dir_render = (R_render⁻¹ · R_current) · dir_current, so the shader finds which texel of
        // the server-rendered frame each live output ray maps to.
        let rotQuat = simd_normalize(renderPose.orientation.inverse * currentPose.orientation)
        let rot = simd_float3x3(rotQuat)
        if rotationOnly {
            for index in data.indices {
                data[index].rot = rot
            }
            return (data, true)
        }

        // Head translation since the frame was rendered, expressed in the render-eye frame. For a
        // point assumed at the reprojection plane distance d along the current ray, the render-eye
        // position is rot·dir·d + Δ, so the shader adds Δ/d to the rotated ray.
        let headDelta = currentPose.position - renderPose.position
        let baseDelta = renderPose.orientation.inverse.act(headDelta)

        for index in data.indices {
            var eyeDelta = baseDelta
            if index < drawable.views.count {
                // Rotation-induced eye translation (the eye orbits the head by its IPD lever arm).
                let c = drawable.views[index].transform.columns.3
                let eyeOffset = SIMD3<Float>(c.x, c.y, c.z)
                eyeDelta += rot * eyeOffset - eyeOffset
            }
            data[index].rot = rot
            data[index].translation = eyeDelta / ImmersiveRendererConstants.reprojectionPlaneDistance
        }
        return (data, true)
    }

    /// Head position (world) from a device anchor's transform.
    private func headPosition(from anchor: DeviceAnchor) -> SIMD3<Float> {
        let t = anchor.originFromAnchorTransform.columns.3
        return SIMD3<Float>(t.x, t.y, t.z)
    }

    /// Head orientation (world-from-head) from a device anchor's transform.
    private func headOrientation(from anchor: DeviceAnchor) -> simd_quatf {
        let m = anchor.originFromAnchorTransform
        return simd_quatf(simd_float3x3(
            SIMD3<Float>(m.columns.0.x, m.columns.0.y, m.columns.0.z),
            SIMD3<Float>(m.columns.1.x, m.columns.1.y, m.columns.1.z),
            SIMD3<Float>(m.columns.2.x, m.columns.2.y, m.columns.2.z)
        ))
    }

    /// Sends the device's real per-eye FOV (radians, OpenXR signed angles) and IPD so the
    /// runtime renders the matching frustum instead of its symmetric fallback FOV. The
    /// projection-derived tangents are positive magnitudes in (left, right, up, down) order,
    /// so negate the left and down components to produce OpenXR's signed XrFovf angles.
    private func publishEyeProjection(_ drawable: LayerRenderer.Drawable) {
        guard let leftView = drawable.views.first else { return }
        let t = frustumTangents(drawable: drawable, viewIndex: 0)
        let fovAngles = SIMD4<Float>(-atan(t.x), atan(t.y), atan(t.z), -atan(t.w))

        let leftEye = leftView.transform.columns.3
        let rightEye = (drawable.views.count > 1 ? drawable.views[1] : leftView).transform.columns.3
        let dx = rightEye.x - leftEye.x, dy = rightEye.y - leftEye.y, dz = rightEye.z - leftEye.z
        let ipd = (dx * dx + dy * dy + dz * dz).squareRoot()

        if !didLogProjection {
            didLogProjection = true
            print("[ProjDiag] L.tangents=(\(t.x), \(t.y), \(t.z), \(t.w))")
            if drawable.views.count > 1 {
                let rt = frustumTangents(drawable: drawable, viewIndex: 1)
                print("[ProjDiag] R.tangents=(\(rt.x), \(rt.y), \(rt.z), \(rt.w))")
            }
            print("[ProjDiag] fovAngles(rad)=(\(fovAngles.x), \(fovAngles.y), \(fovAngles.z), \(fovAngles.w)) ipd=\(ipd)")
        }

        appModel.updateEyeProjection(fovAngles: fovAngles, ipd: ipd)
    }

    private func makeTexture(from pixelBuffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat) -> MTLTexture? {
        let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, plane)
        let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, plane)

        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            textureCache,
            pixelBuffer,
            nil,
            format,
            width,
            height,
            plane,
            &cvTexture
        )
        guard status == kCVReturnSuccess, let cvTexture else {
            return nil
        }
        return CVMetalTextureGetTexture(cvTexture)
    }
}
