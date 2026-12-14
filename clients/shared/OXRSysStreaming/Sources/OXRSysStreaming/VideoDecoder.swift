// SPDX-License-Identifier: MPL-2.0

// Hardware H.264/H.265 decoding via VideoToolbox.
// Takes reassembled NAL unit data from VideoReceiver, outputs CVPixelBuffer.

import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

public final class VideoDecoder: @unchecked Sendable {
    public typealias OnFrame = @Sendable (CVPixelBuffer, CMTime) -> Void

    private let lock = NSLock()
    private let sessionQueue = DispatchQueue(label: "oxr.video.decoder.session", qos: .userInitiated)
    private static let sessionQueueKey = DispatchSpecificKey<UInt8>()
    fileprivate var session: VTDecompressionSession?
    fileprivate var formatDesc: CMFormatDescription?
    fileprivate var onFrame: OnFrame?
    fileprivate var onDecodeErrorCallback: (@Sendable () -> Void)?

    private var activeCodec: VideoCodec = .h265
    private var sessionGeneration: UInt64 = 1
    private var vps: Data?
    private var sps: Data?
    private var pps: Data?
    private var paramSetsReady = false
    private var prefer10Bit = false
    // After a decode error, inter frames reference data we no longer have, so decoding them
    // smears corruption forward. Drop VCL slices until a keyframe (IRAP/IDR) arrives while nudging
    // the server for one — turning packet loss into a brief clean freeze instead of a green smear.
    private var awaitingKeyframe = false

    private var sliceCount: Int = 0
    private var decodeErrorCount: Int = 0
    private var sessionRebuildCount: Int = 0
    // When the last dead decompression session was rebuilt. A dead session fails every frame, so
    // without a cooldown the recovery below would run at the full frame rate.
    private var lastSessionRebuildNs: Int64 = 0
    private static let sessionRebuildCooldownNs: Int64 = 500_000_000
    public var totalDecodeErrors: Int { locked { decodeErrorCount } }
    public var isRecovering: Bool { locked { awaitingKeyframe } }
    internal var hasActiveSession: Bool { locked { session != nil } }
    internal var totalSessionRebuilds: Int { locked { sessionRebuildCount } }

    /// Called on decode errors (from VT callback thread) for keyframe recovery.
    public var onDecodeError: (@Sendable () -> Void)? {
        get { locked { onDecodeErrorCallback } }
        set { locked { onDecodeErrorCallback = newValue } }
    }

    public init() {
        sessionQueue.setSpecific(key: Self.sessionQueueKey, value: 1)
    }

    deinit {
        invalidate()
    }

    /// Requests a 10-bit VideoToolbox output surface when the decoded HEVC stream is >8-bit
    /// (e.g. Main10). 8-bit HEVC Main and H.264 streams remain on the standard 8-bit output path.
    public func setPrefer10Bit(_ value: Bool) {
        locked { prefer10Bit = value }
    }

    public func configure(callback: @escaping OnFrame) {
        locked { onFrame = callback }
    }

    /// Compatibility path for existing H.265-only callers.
    public func decode(nalData: Data, presentationTimeNs: Int64) {
        decode(nalData: nalData, codec: .h265, presentationTimeNs: presentationTimeNs)
    }

    /// Feed a raw H.264/H.265 byte stream (may contain multiple NAL units with start codes).
    public func decode(nalData: Data, codec: VideoCodec, presentationTimeNs: Int64) {
        guard codec == .h265 || codec == .h264 else {
            print("[VideoDecoder] Dropping unsupported codec \(codec.logName) (\(codec.rawValue))")
            invokeDecodeErrorCallback()
            return
        }

        switchCodecIfNeeded(codec)

        let nalUnits = splitNalUnits(nalData)
        for nal in nalUnits {
            guard !nal.isEmpty else { continue }
            if codec == .h265 {
                decodeH265Nal(nal, presentationTimeNs: presentationTimeNs)
            } else {
                decodeH264Nal(nal, presentationTimeNs: presentationTimeNs)
            }
        }
    }

    public func invalidate() {
        let oldSession = locked { () -> VTDecompressionSession? in
            sessionGeneration = nextGenerationLocked()
            onFrame = nil
            onDecodeErrorCallback = nil
            return resetDecoderStateLocked()
        }
        if let oldSession {
            Self.teardownSession(oldSession)
        }
        drainSessionQueue()
    }

    private func decodeH265Nal(_ nal: Data, presentationTimeNs: Int64) {
        guard nal.count > 2 else { return }
        let nalType = (nal[0] >> 1) & 0x3F

        switch nalType {
        case 32:
            let changed = locked { () -> Bool in
                guard vps != nal else { return false }
                vps = nal
                paramSetsReady = false
                return true
            }
            if changed { print("[VideoDecoder/H.265] Got VPS (\(nal.count) bytes)") }
        case 33:
            let changed = locked { () -> Bool in
                guard sps != nal else { return false }
                sps = nal
                paramSetsReady = false
                return true
            }
            if changed { print("[VideoDecoder/H.265] Got SPS (\(nal.count) bytes)") }
        case 34:
            let shouldCreateSession = locked { () -> Bool in
                if pps != nal {
                    pps = nal
                    paramSetsReady = false
                    return true
                }
                return !paramSetsReady
            }
            if shouldCreateSession {
                print("[VideoDecoder/H.265] Got PPS (\(nal.count) bytes)")
                tryCreateFormatDescription()
            }
        case 0...31:
            // IRAP (16-23: BLA/IDR/CRA) are independently decodable random-access points.
            let isIrap = nalType >= 16 && nalType <= 23
            if shouldDropWhileRecovering(isKeyframe: isIrap) {
                invokeDecodeErrorCallback() // keep nudging for a keyframe (cooldown rate-limits)
            } else {
                decodeSlice(nal, codec: .h265, presentationTimeNs: presentationTimeNs)
            }
        default:
            break
        }
    }

    private func decodeH264Nal(_ nal: Data, presentationTimeNs: Int64) {
        let nalType = nal[0] & 0x1F

        switch nalType {
        case 7:
            let changed = locked { () -> Bool in
                guard sps != nal else { return false }
                sps = nal
                paramSetsReady = false
                return true
            }
            if changed { print("[VideoDecoder/H.264] Got SPS (\(nal.count) bytes)") }
        case 8:
            let shouldCreateSession = locked { () -> Bool in
                if pps != nal {
                    pps = nal
                    paramSetsReady = false
                    return true
                }
                return !paramSetsReady
            }
            if shouldCreateSession {
                print("[VideoDecoder/H.264] Got PPS (\(nal.count) bytes)")
                tryCreateFormatDescription()
            }
        case 1, 5:
            // H.264 IDR (type 5) is the random-access keyframe; type 1 is a non-IDR (inter) slice.
            if shouldDropWhileRecovering(isKeyframe: nalType == 5) {
                invokeDecodeErrorCallback() // keep nudging for a keyframe (cooldown rate-limits)
            } else {
                decodeSlice(nal, codec: .h264, presentationTimeNs: presentationTimeNs)
            }
        default:
            break
        }
    }

    /// While recovering from a decode error, drop inter slices until a keyframe arrives. Clears the
    /// recovering state on the keyframe so normal decoding resumes. Returns true if this slice
    /// should be dropped.
    private func shouldDropWhileRecovering(isKeyframe: Bool) -> Bool {
        locked { () -> Bool in
            guard awaitingKeyframe else { return false }
            if isKeyframe {
                awaitingKeyframe = false
                return false
            }
            return true
        }
    }

    /// VideoToolbox statuses that mean the decompression *session* is dead rather than the data
    /// being bad: the system tore it down because the app lost its foreground/immersive
    /// privilege, its media session was deactivated, or it hit resource pressure. Every later
    /// frame then fails with the same status forever, so dropping to a keyframe cannot help —
    /// only a new session can. Observed in the field as a -12903 storm that ran until the stream
    /// itself stopped, leaving the headset on a frozen frame.
    private static func isSessionFatal(_ status: OSStatus) -> Bool {
        status == kVTInvalidSessionErr || status == kVTVideoDecoderMalfunctionErr
    }

    /// Discard the dead session and rebuild it from the retained parameter sets, then wait for a
    /// keyframe before decoding again. When invoked from a VideoToolbox async callback, tearing
    /// down the old session must happen off the callback thread to avoid deadlocking
    /// `VTDecompressionSessionWaitForAsynchronousFrames`.
    private func rebuildSessionAfterFatalError(
        codec: VideoCodec,
        status: OSStatus,
        fromAsyncCallback: Bool = false
    ) {
        let now = VideoReceiver.monotonicNs()
        let (shouldRebuild, oldSession, rebuildGeneration) = locked { () -> (Bool, VTDecompressionSession?, UInt64) in
            guard lastSessionRebuildNs == 0 || now - lastSessionRebuildNs > Self.sessionRebuildCooldownNs else {
                return (false, nil, sessionGeneration)
            }
            lastSessionRebuildNs = now
            sessionGeneration = nextGenerationLocked()
            sessionRebuildCount += 1
            awaitingKeyframe = true
            let old = session
            // Keep vps/sps/pps — they still describe the stream and the rebuild needs them.
            // Only the session and the format description it was created against are dropped.
            session = nil
            formatDesc = nil
            paramSetsReady = false
            return (true, old, sessionGeneration)
        }
        guard shouldRebuild else {
            invokeDecodeErrorCallback()
            return
        }

        print("[VideoDecoder/\(codec.logName)] Decompression session invalid (\(status)); rebuilding")
        if let oldSession {
            if fromAsyncCallback {
                // Retain `self` until VideoToolbox has drained callbacks for `oldSession` so the
                // unretained callback refCon remains valid through teardown.
                sessionQueue.async { [self] in
                    Self.teardownSession(oldSession)
                    self.tryCreateFormatDescription(expectedGeneration: rebuildGeneration)
                }
            } else {
                Self.teardownSession(oldSession)
                tryCreateFormatDescription(expectedGeneration: rebuildGeneration)
            }
        } else {
            tryCreateFormatDescription(expectedGeneration: rebuildGeneration)
        }
        // Ask the server for an IDR and drop inter slices until it lands, so the fresh session
        // never starts on frames that reference pictures it did not decode.
        invokeDecodeErrorCallback()
    }

    private func switchCodecIfNeeded(_ codec: VideoCodec) {
        let oldSession = locked { () -> VTDecompressionSession? in
            guard activeCodec != codec else { return nil }
            activeCodec = codec
            sessionGeneration = nextGenerationLocked()
            return resetDecoderStateLocked()
        }
        if let oldSession {
            Self.teardownSession(oldSession)
        }
    }

    private static func teardownSession(_ session: VTDecompressionSession) {
        // Must run outside `lock` and outside `session`'s own VT callback thread: drains in-flight
        // async frames before invalidating so stale callbacks cannot outlive teardown or `self`.
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        VTDecompressionSessionInvalidate(session)
    }

    private func drainSessionQueue() {
        guard DispatchQueue.getSpecific(key: Self.sessionQueueKey) == nil else { return }
        sessionQueue.sync {}
    }

    internal func waitForPendingSessionWork() {
        drainSessionQueue()
    }

    private func nextGenerationLocked() -> UInt64 {
        let next = sessionGeneration &+ 1
        return next == 0 ? 1 : next
    }

    private func resetDecoderStateLocked() -> VTDecompressionSession? {
        let oldSession = session
        session = nil
        formatDesc = nil
        vps = nil
        sps = nil
        pps = nil
        paramSetsReady = false
        awaitingKeyframe = false
        sliceCount = 0
        decodeErrorCount = 0
        lastSessionRebuildNs = 0
        return oldSession
    }

    /// Creates a decompression session that outputs the given Metal-compatible pixel format.
    /// Returns the session and the creation status so callers can fall back to another format.
    private func makeDecompressionSession(
        formatDescription fmt: CMFormatDescription,
        pixelFormat: OSType
    ) -> (VTDecompressionSession?, OSStatus) {
        let decoderAttrs: [String: Any] = [
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat
        ]

        // Prefer the hardware decoder — always present on Apple silicon — so a real-time stream is
        // never paced by a software decoder. `Enable` (not `Require`) still permits a fallback
        // rather than failing session creation on a configuration that lacks one.
        let decoderSpec: [String: Any] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder as String: true
        ]

        var outputCallback = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: decompressionCallback,
            decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque()
        )

        var newSession: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: fmt,
            decoderSpecification: decoderSpec as CFDictionary,
            imageBufferAttributes: decoderAttrs as CFDictionary,
            outputCallback: &outputCallback,
            decompressionSessionOut: &newSession
        )

        // Low-latency decode: tell VideoToolbox latency matters more than throughput so it does not
        // batch or hold frames. Never combine with MaximizePowerEfficiency (undefined behavior).
        if status == noErr, let session = newSession {
            VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        }
        return (newSession, status)
    }

    private func tryCreateFormatDescription(expectedGeneration: UInt64? = nil) {
        let snapshot = locked { () -> (VideoCodec, Data?, Data, Data, UInt64)? in
            if let expectedGeneration, sessionGeneration != expectedGeneration {
                return nil
            }
            guard let currentSps = sps, let currentPps = pps else { return nil }
            if activeCodec == .h265 {
                guard let currentVps = vps else { return nil }
                return (activeCodec, currentVps, currentSps, currentPps, sessionGeneration)
            }
            return (activeCodec, nil, currentSps, currentPps, sessionGeneration)
        }
        guard let (codec, currentVps, currentSps, currentPps, generation) = snapshot else { return }

        var fmt: CMFormatDescription?
        let status: OSStatus
        if codec == .h265, let currentVps {
            status = currentVps.withUnsafeBytes { vpsPtr in
                currentSps.withUnsafeBytes { spsPtr in
                    currentPps.withUnsafeBytes { ppsPtr in
                        var ptrs: [UnsafePointer<UInt8>] = [
                            vpsPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                            spsPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                            ppsPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                        ]
                        var szs = [currentVps.count, currentSps.count, currentPps.count]
                        return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 3,
                            parameterSetPointers: &ptrs,
                            parameterSetSizes: &szs,
                            nalUnitHeaderLength: 4,
                            extensions: nil,
                            formatDescriptionOut: &fmt
                        )
                    }
                }
            }
        } else {
            status = currentSps.withUnsafeBytes { spsPtr in
                currentPps.withUnsafeBytes { ppsPtr in
                    var ptrs: [UnsafePointer<UInt8>] = [
                        spsPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                        ppsPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    ]
                    var szs = [currentSps.count, currentPps.count]
                    return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 2,
                        parameterSetPointers: &ptrs,
                        parameterSetSizes: &szs,
                        nalUnitHeaderLength: 4,
                        formatDescriptionOut: &fmt
                    )
                }
            }
        }

        guard status == noErr, let fmt else {
            print("[VideoDecoder/\(codec.logName)] Failed to create format description: \(status)")
            return
        }

        let canKeepExistingSession = locked { () -> Bool in
            if let existingFmt = formatDesc, session != nil,
               CMFormatDescriptionEqual(existingFmt, otherFormatDescription: fmt) {
                paramSetsReady = true
                return true
            }
            return false
        }
        if canKeepExistingSession {
            return
        }

        // Use a 10-bit output surface only when the client opted in AND the HEVC stream itself
        // is >8-bit (detected from the format description / SPS bit depth). 8-bit HEVC Main streams
        // decode directly to 8-bit surfaces without a failed 10-bit session retry or 2x bandwidth,
        // while Main10 still keeps an 8-bit fallback if VideoToolbox refuses 10-bit output.
        let streamIs10Bit = codec == .h265 && Self.isHEVC10BitStream(formatDescription: fmt, sps: currentSps)
        let want10Bit = locked { prefer10Bit && streamIs10Bit }
        let candidateFormats: [OSType] = want10Bit
            ? [kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
               kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
            : [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]

        var newSession: VTDecompressionSession?
        var chosenFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        var lastStatus: OSStatus = noErr
        for pixelFormat in candidateFormats {
            let (created, status) = makeDecompressionSession(formatDescription: fmt, pixelFormat: pixelFormat)
            if let created {
                newSession = created
                chosenFormat = pixelFormat
                break
            }
            lastStatus = status
            print("[VideoDecoder/\(codec.logName)] Decompression session unavailable for pixel format '\(pixelFormat)' (\(status)); trying next")
        }

        guard let newSession else {
            print("[VideoDecoder/\(codec.logName)] Failed to create decompression session: \(lastStatus)")
            return
        }

        let (installed, sessionToTeardown) = locked { () -> (Bool, VTDecompressionSession?) in
            guard sessionGeneration == generation, activeCodec == codec else {
                // invalidate(), switchCodecIfNeeded(), or another rebuild superseded this creation.
                return (false, newSession)
            }
            let oldSession = session
            session = newSession
            formatDesc = fmt
            paramSetsReady = true
            sliceCount = 0
            decodeErrorCount = 0
            return (true, oldSession)
        }
        if let sessionToTeardown {
            Self.teardownSession(sessionToTeardown)
        }
        guard installed else { return }

        let dim = CMVideoFormatDescriptionGetDimensions(fmt)
        let bitLabel = chosenFormat == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ? "10-bit" : "8-bit"
        print("[VideoDecoder/\(codec.logName)] Decoder session created - \(dim.width)x\(dim.height) (\(bitLabel))")
    }

    private func decodeSlice(_ nalUnit: Data, codec: VideoCodec, presentationTimeNs: Int64) {
        let snapshot = locked { () -> (VTDecompressionSession, CMFormatDescription, Int, UInt64)? in
            guard activeCodec == codec, let session, let formatDesc else {
                return nil
            }
            sliceCount += 1
            return (session, formatDesc, sliceCount, sessionGeneration)
        }
        guard let (session, formatDesc, sliceNumber, generation) = snapshot else {
            let nalType = nalTypeDescription(nalUnit, codec: codec)
            let hasSeenSlices = locked { sliceCount > 0 }
            if !hasSeenSlices {
                print("[VideoDecoder/\(codec.logName)] Dropping slice - no session yet (NAL type \(nalType))")
            }
            return
        }

        let totalSize = 4 + nalUnit.count
        guard let rawBuffer = malloc(totalSize) else { return }
        let buf = rawBuffer.assumingMemoryBound(to: UInt8.self)

        let len = UInt32(nalUnit.count).bigEndian
        withUnsafeBytes(of: len) { src in
            buf.initialize(from: src.baseAddress!.assumingMemoryBound(to: UInt8.self), count: 4)
        }
        nalUnit.copyBytes(to: buf + 4, count: nalUnit.count)

        var blockBuffer: CMBlockBuffer?
        let bbStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: rawBuffer,
            blockLength: totalSize,
            blockAllocator: kCFAllocatorMalloc,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: totalSize,
            flags: 0,
            blockBufferOut: &blockBuffer
        )

        guard bbStatus == kCMBlockBufferNoErr, let blockBuffer else {
            free(rawBuffer)
            return
        }

        let pts = CMTime(value: Int64(presentationTimeNs), timescale: 1_000_000_000)
        var timingInfo = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )

        var sampleSize = totalSize
        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timingInfo,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )

        guard sbStatus == noErr, let sampleBuffer else { return }

        let decodeFlags: VTDecodeFrameFlags = [._EnableAsynchronousDecompression]
        var infoFlags: VTDecodeInfoFlags = []
        let frameRefcon = UnsafeMutableRawPointer(bitPattern: UInt(truncatingIfNeeded: generation))
        let decStatus = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: decodeFlags,
            frameRefcon: frameRefcon,
            infoFlagsOut: &infoFlags
        )

        let nalType = nalTypeDescription(nalUnit, codec: codec)
        if decStatus != noErr {
            let errorCount = locked { () -> Int? in
                guard sessionGeneration == generation else { return nil }
                decodeErrorCount += 1
                return decodeErrorCount
            }
            guard let errorCount else { return }
            if errorCount <= 5 || errorCount % 100 == 0 {
                print("[VideoDecoder/\(codec.logName)] DecodeFrame error: \(decStatus) (slice #\(sliceNumber), NAL type \(nalType), \(nalUnit.count) bytes)")
            }
            if Self.isSessionFatal(decStatus) {
                rebuildSessionAfterFatalError(codec: codec, status: decStatus)
            } else {
                invokeDecodeErrorCallback()
            }
        } else if sliceNumber <= 3 || sliceNumber % 200 == 0 {
            print("[VideoDecoder/\(codec.logName)] Decoded slice #\(sliceNumber) - NAL type \(nalType), \(nalUnit.count) bytes")
        }
    }

    private func splitNalUnits(_ data: Data) -> [Data] {
        // Scan for Annex-B start codes directly over the frame's bytes instead of first copying the
        // whole frame into a [UInt8] array. Each emitted NAL is copied out exactly once into an
        // owned, 0-based Data — so callers can index nal[0] and param sets can be retained safely —
        // which removes one full-frame heap copy and the per-byte bounds checking on the hot path.
        let count = data.count
        guard count > 0 else { return [] }

        var units = [Data]()
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            var i = 0
            var nalStart = -1

            while i < count - 2 {
                let isFourByte = (i < count - 3 && raw[i] == 0 && raw[i + 1] == 0 &&
                                  raw[i + 2] == 0 && raw[i + 3] == 1)
                let isThreeByte = !isFourByte && (raw[i] == 0 && raw[i + 1] == 0 && raw[i + 2] == 1)

                if isThreeByte || isFourByte {
                    if nalStart >= 0 {
                        units.append(Data(bytes: base + nalStart, count: i - nalStart))
                    }
                    let startCodeLen = isFourByte ? 4 : 3
                    nalStart = i + startCodeLen
                    i += startCodeLen
                } else {
                    i += 1
                }
            }

            if nalStart >= 0 && nalStart < count {
                units.append(Data(bytes: base + nalStart, count: count - nalStart))
            }
        }

        // No start codes found → treat the whole buffer as a single NAL.
        if units.isEmpty {
            return [data]
        }
        return units
    }

    /// Determines whether an HEVC stream requires a >8-bit output surface by inspecting CoreMedia's
    /// format description bit-depth extension first and falling back to parsing the HEVC SPS RBSP.
    static func isHEVC10BitStream(formatDescription: CMFormatDescription, sps: Data) -> Bool {
        if let bitsPerComponent = CMFormatDescriptionGetExtension(
            formatDescription,
            extensionKey: kCMFormatDescriptionExtension_BitsPerComponent
        ) as? NSNumber, bitsPerComponent.intValue > 0 {
            return bitsPerComponent.intValue > 8
        }
        return hevcSpsIs10Bit(sps)
    }

    /// Parses an HEVC SPS NAL unit (ITU-T H.265 Section 7.3.2.2.1) to determine whether
    /// `bit_depth_luma_minus8` or `bit_depth_chroma_minus8` indicates a >8-bit stream.
    static func hevcSpsIs10Bit(_ sps: Data) -> Bool {
        // Need 2-byte HEVC NAL header + at least the profile_tier_level header.
        guard sps.count > 4 else { return false }
        let nalType = (sps[sps.startIndex] >> 1) & 0x3F
        guard nalType == 33 else { return false }

        // Strip Annex-B emulation prevention bytes (0x00 0x00 0x03 -> 0x00 0x00) after the 2-byte header.
        var rbsp: [UInt8] = []
        rbsp.reserveCapacity(sps.count - 2)
        var zeroCount = 0
        for byte in sps.dropFirst(2) {
            if zeroCount >= 2 && byte == 0x03 {
                zeroCount = 0
                continue
            }
            rbsp.append(byte)
            zeroCount = (byte == 0) ? (zeroCount + 1) : 0
        }

        var reader = HevcBitReader(bytes: rbsp)
        guard reader.skipBits(4), // sps_video_parameter_set_id
              let maxSubLayersMinus1 = reader.readBits(3),
              reader.skipBits(1) // sps_temporal_id_nesting_flag
        else { return false }

        // profile_tier_level(1, sps_max_sub_layers_minus1)
        guard reader.skipBits(3), // general_profile_space(2) + general_tier_flag(1)
              let generalProfileIdc = reader.readBits(5),
              reader.skipBits(32 + 48 + 8) // compatibility + constraint flags + general_level_idc
        else { return false }

        let subLayerCount = Int(maxSubLayersMinus1)
        if subLayerCount > 0 {
            var subLayerProfilePresent: [Bool] = []
            var subLayerLevelPresent: [Bool] = []
            subLayerProfilePresent.reserveCapacity(subLayerCount)
            subLayerLevelPresent.reserveCapacity(subLayerCount)
            for _ in 0..<subLayerCount {
                guard let profileFlag = reader.readBits(1),
                      let levelFlag = reader.readBits(1) else {
                    return generalProfileIdc == 2
                }
                subLayerProfilePresent.append(profileFlag != 0)
                subLayerLevelPresent.append(levelFlag != 0)
            }
            if subLayerCount < 8 {
                guard reader.skipBits((8 - subLayerCount) * 2) else {
                    return generalProfileIdc == 2
                }
            }
            for i in 0..<subLayerCount {
                if subLayerProfilePresent[i], !reader.skipBits(88) {
                    return generalProfileIdc == 2
                }
                if subLayerLevelPresent[i], !reader.skipBits(8) {
                    return generalProfileIdc == 2
                }
            }
        }

        guard reader.readUE() != nil, // sps_seq_parameter_set_id
              let chromaFormatIdc = reader.readUE() else {
            return generalProfileIdc == 2
        }
        if chromaFormatIdc == 3, !reader.skipBits(1) { // separate_colour_plane_flag
            return generalProfileIdc == 2
        }
        guard reader.readUE() != nil, // pic_width_in_luma_samples
              reader.readUE() != nil, // pic_height_in_luma_samples
              let conformanceWindowFlag = reader.readBits(1) else {
            return generalProfileIdc == 2
        }
        if conformanceWindowFlag != 0 {
            for _ in 0..<4 {
                guard reader.readUE() != nil else { return generalProfileIdc == 2 }
            }
        }

        guard let bitDepthLumaMinus8 = reader.readUE(),
              let bitDepthChromaMinus8 = reader.readUE() else {
            return generalProfileIdc == 2
        }
        return bitDepthLumaMinus8 > 0 || bitDepthChromaMinus8 > 0
    }

    private struct HevcBitReader {
        private let bytes: [UInt8]
        private var bitOffset: Int = 0

        init(bytes: [UInt8]) {
            self.bytes = bytes
        }

        mutating func readBits(_ count: Int) -> UInt32? {
            guard count >= 0, count <= 32, bitOffset + count <= bytes.count * 8 else { return nil }
            var value: UInt32 = 0
            for _ in 0..<count {
                let byteIndex = bitOffset >> 3
                let bitIndex = 7 - (bitOffset & 7)
                value = (value << 1) | UInt32((bytes[byteIndex] >> bitIndex) & 1)
                bitOffset += 1
            }
            return value
        }

        mutating func skipBits(_ count: Int) -> Bool {
            guard count >= 0, bitOffset + count <= bytes.count * 8 else { return false }
            bitOffset += count
            return true
        }

        mutating func readUE() -> UInt32? {
            var leadingZeros = 0
            while true {
                guard let bit = readBits(1) else { return nil }
                if bit == 1 { break }
                leadingZeros += 1
                if leadingZeros >= 31 { return nil }
            }
            if leadingZeros == 0 { return 0 }
            guard let suffix = readBits(leadingZeros) else { return nil }
            return ((UInt32(1) << UInt32(leadingZeros)) - 1) + suffix
        }
    }

    private func nalTypeDescription(_ nal: Data, codec: VideoCodec) -> String {
        guard let first = nal.first else { return "empty" }
        if codec == .h264 {
            return String(first & 0x1F)
        }
        return String((first >> 1) & 0x3F)
    }

    func recordAsyncDecodeError(status: OSStatus, generation: UInt64? = nil) {
        let snapshot = locked { () -> (Int, VideoCodec)? in
            if let generation, generation != sessionGeneration {
                return nil
            }
            decodeErrorCount += 1
            awaitingKeyframe = true
            return (decodeErrorCount, activeCodec)
        }
        guard let (errorCount, codec) = snapshot else { return }
        if errorCount <= 5 || errorCount % 100 == 0 {
            print("[VideoDecoder/\(codec.logName)] Async decode error: \(status) (error #\(errorCount))")
        }
        if Self.isSessionFatal(status) {
            rebuildSessionAfterFatalError(codec: codec, status: status, fromAsyncCallback: true)
        } else {
            invokeDecodeErrorCallback()
        }
    }

    fileprivate func invokeDecodeErrorCallback() {
        // Enter recovery: drop inter slices until a keyframe so corruption can't propagate.
        let callback = locked { () -> (@Sendable () -> Void)? in
            awaitingKeyframe = true
            return onDecodeErrorCallback
        }
        callback?()
    }

    fileprivate func invokeFrameCallback(
        pixelBuffer: CVPixelBuffer,
        presentationTime: CMTime,
        generation: UInt64? = nil
    ) {
        let callback = locked { () -> OnFrame? in
            if let generation, generation != sessionGeneration {
                return nil
            }
            return onFrame
        }
        callback?(pixelBuffer, presentationTime)
    }

    @discardableResult
    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

public typealias H265Decoder = VideoDecoder

private extension VideoCodec {
    var logName: String {
        switch self {
        case .h264:
            return "H.264"
        case .av1:
            return "AV1"
        case .h265:
            return "H.265"
        }
    }
}

private func decompressionCallback(
    decompressionOutputRefCon: UnsafeMutableRawPointer?,
    sourceFrameRefCon: UnsafeMutableRawPointer?,
    status: OSStatus,
    infoFlags: VTDecodeInfoFlags,
    imageBuffer: CVImageBuffer?,
    presentationTimeStamp: CMTime,
    presentationDuration: CMTime
) {
    guard let refCon = decompressionOutputRefCon else { return }
    let decoder = Unmanaged<VideoDecoder>.fromOpaque(refCon).takeUnretainedValue()
    let frameGeneration = sourceFrameRefCon.map { UInt64(UInt(bitPattern: $0)) }

    guard status == noErr, let pixelBuffer = imageBuffer else {
        if status != noErr {
            decoder.recordAsyncDecodeError(status: status, generation: frameGeneration)
        }
        return
    }

    decoder.invokeFrameCallback(
        pixelBuffer: pixelBuffer,
        presentationTime: presentationTimeStamp,
        generation: frameGeneration
    )
}
