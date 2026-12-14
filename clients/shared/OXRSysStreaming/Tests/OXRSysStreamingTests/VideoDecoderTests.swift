// SPDX-License-Identifier: MPL-2.0

import CoreMedia
import CoreVideo
import os
import VideoToolbox
import XCTest
@testable import OXRSysStreaming

final class VideoDecoderTests: XCTestCase {
    func testAsyncDecodeErrorIncrementsCountAndNotifiesCallback() {
        let decoder = VideoDecoder()
        let callbackCount = OSAllocatedUnfairLock(initialState: 0)
        decoder.onDecodeError = {
            callbackCount.withLock { $0 += 1 }
        }

        XCTAssertEqual(decoder.totalDecodeErrors, 0)
        XCTAssertFalse(decoder.isRecovering)

        decoder.recordAsyncDecodeError(status: kVTVideoDecoderBadDataErr)
        XCTAssertEqual(decoder.totalDecodeErrors, 1)
        XCTAssertTrue(decoder.isRecovering)
        XCTAssertEqual(callbackCount.withLock { $0 }, 1)

        decoder.recordAsyncDecodeError(status: kVTInvalidSessionErr)
        XCTAssertEqual(decoder.totalDecodeErrors, 2)
        XCTAssertTrue(decoder.isRecovering)
        XCTAssertEqual(callbackCount.withLock { $0 }, 2)
    }

    func testAsyncFatalErrorRebuildsSessionAndPreservesParameterSets() throws {
        let encoded = try Self.makeH264KeyFrameAnnexB()
        let decoder = VideoDecoder()
        let errorCallbacks = OSAllocatedUnfairLock(initialState: 0)
        let decodedFrames = OSAllocatedUnfairLock(initialState: 0)
        let decodedExpectation = expectation(description: "rebuilt session decoded keyframe")

        decoder.onDecodeError = {
            errorCallbacks.withLock { $0 += 1 }
        }
        decoder.configure { _, _ in
            let count = decodedFrames.withLock { current -> Int in
                current += 1
                return current
            }
            if count == 1 {
                decodedExpectation.fulfill()
            }
        }

        // Feed parameter sets only to build the initial VideoToolbox decompression session.
        decoder.decode(nalData: encoded.parameterSets, codec: .h264, presentationTimeNs: 1_000_000)
        XCTAssertTrue(decoder.hasActiveSession)
        XCTAssertEqual(decoder.totalSessionRebuilds, 0)

        // Non-fatal async errors enter recovery without tearing down the session.
        decoder.recordAsyncDecodeError(status: kVTVideoDecoderBadDataErr)
        XCTAssertEqual(decoder.totalSessionRebuilds, 0)
        XCTAssertTrue(decoder.hasActiveSession)
        XCTAssertTrue(decoder.isRecovering)
        XCTAssertEqual(errorCallbacks.withLock { $0 }, 1)

        // Fatal async errors rebuild the session off the callback thread using retained SPS/PPS.
        decoder.recordAsyncDecodeError(status: kVTInvalidSessionErr)
        decoder.waitForPendingSessionWork()
        XCTAssertEqual(decoder.totalSessionRebuilds, 1)
        XCTAssertTrue(decoder.hasActiveSession)
        XCTAssertTrue(decoder.isRecovering)
        XCTAssertEqual(errorCallbacks.withLock { $0 }, 2)

        // A second fatal error within cooldown still notifies recovery without rebuilding again.
        decoder.recordAsyncDecodeError(status: kVTVideoDecoderMalfunctionErr)
        decoder.waitForPendingSessionWork()
        XCTAssertEqual(decoder.totalSessionRebuilds, 1)
        XCTAssertEqual(errorCallbacks.withLock { $0 }, 3)

        // Feeding an IDR slice (without resending SPS/PPS) must decode cleanly on the rebuilt session.
        decoder.decode(nalData: encoded.idrSlice, codec: .h264, presentationTimeNs: 2_000_000)
        wait(for: [decodedExpectation], timeout: 3)
        XCTAssertFalse(decoder.isRecovering)
        decoder.invalidate()
    }

    func testInvalidateClearsCallbacksAndTearsDownSessionCleanly() throws {
        let encoded = try Self.makeH264KeyFrameAnnexB()
        let decoder = VideoDecoder()
        let frameCount = OSAllocatedUnfairLock(initialState: 0)
        let errorCount = OSAllocatedUnfairLock(initialState: 0)

        decoder.configure { _, _ in
            frameCount.withLock { $0 += 1 }
        }
        decoder.onDecodeError = {
            errorCount.withLock { $0 += 1 }
        }

        decoder.decode(nalData: encoded.parameterSets, codec: .h264, presentationTimeNs: 1_000_000)
        XCTAssertTrue(decoder.hasActiveSession)

        decoder.invalidate()
        XCTAssertFalse(decoder.hasActiveSession)
        XCTAssertNil(decoder.onDecodeError)

        // Errors and slices after invalidate must not leak into cleared callbacks.
        decoder.recordAsyncDecodeError(status: kVTVideoDecoderBadDataErr)
        decoder.decode(nalData: encoded.fullAccessUnit, codec: .h264, presentationTimeNs: 2_000_000)
        decoder.invalidate()

        XCTAssertEqual(frameCount.withLock { $0 }, 0)
        XCTAssertEqual(errorCount.withLock { $0 }, 0)
    }

    func testDeinitInvalidatesCleanly() {
        var decoder: VideoDecoder? = VideoDecoder()
        decoder?.recordAsyncDecodeError(status: kVTVideoDecoderBadDataErr)
        XCTAssertEqual(decoder?.totalDecodeErrors, 1)
        decoder = nil
        XCTAssertNil(decoder)
    }

    private struct EncodedH264KeyFrame {
        let parameterSets: Data
        let idrSlice: Data
        var fullAccessUnit: Data { parameterSets + idrSlice }
    }

    private static func makeH264KeyFrameAnnexB() throws -> EncodedH264KeyFrame {
        var compressionSession: VTCompressionSession?
        let createStatus = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: 64,
            height: 64,
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &compressionSession
        )
        guard createStatus == noErr, let compressionSession else {
            throw XCTSkip("H.264 VideoToolbox encoder unavailable (\(createStatus))")
        }
        defer { VTCompressionSessionInvalidate(compressionSession) }

        VTSessionSetProperty(compressionSession, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(compressionSession, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTCompressionSessionPrepareToEncodeFrames(compressionSession)

        var pixelBuffer: CVPixelBuffer?
        let pbStatus = CVPixelBufferCreate(
            kCFAllocatorDefault,
            64,
            64,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            nil,
            &pixelBuffer
        )
        guard pbStatus == kCVReturnSuccess, let pixelBuffer else {
            throw XCTSkip("Could not allocate test pixel buffer (\(pbStatus))")
        }

        let captured = OSAllocatedUnfairLock<EncodedH264KeyFrame?>(initialState: nil)
        let encodeStatus = VTCompressionSessionEncodeFrame(
            compressionSession,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: CMTime(value: 1, timescale: 90),
            duration: .invalid,
            frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary,
            infoFlagsOut: nil
        ) { status, _, sampleBuffer in
            guard status == noErr, let sampleBuffer,
                  let format = CMSampleBufferGetFormatDescription(sampleBuffer),
                  let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }

            let startCode = Data([0x00, 0x00, 0x00, 0x01])
            var paramData = Data()
            var paramCount = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &paramCount,
                nalUnitHeaderLengthOut: nil
            )
            for index in 0..<paramCount {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format,
                    parameterSetIndex: index,
                    parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                ) == noErr, let ptr, size > 0 {
                    paramData.append(startCode)
                    paramData.append(ptr, count: size)
                }
            }

            var lengthAtOffset = 0
            var totalLength = 0
            var rawPtr: UnsafeMutablePointer<CChar>?
            guard CMBlockBufferGetDataPointer(
                dataBuffer,
                atOffset: 0,
                lengthAtOffsetOut: &lengthAtOffset,
                totalLengthOut: &totalLength,
                dataPointerOut: &rawPtr
            ) == kCMBlockBufferNoErr, let rawPtr, totalLength > 4 else { return }

            var sliceData = Data()
            var offset = 0
            while offset + 4 <= totalLength {
                let nalLen = rawPtr.advanced(by: offset).withMemoryRebound(to: UInt8.self, capacity: 4) { bytes in
                    (Int(bytes[0]) << 24) | (Int(bytes[1]) << 16) | (Int(bytes[2]) << 8) | Int(bytes[3])
                }
                offset += 4
                guard nalLen > 0, offset + nalLen <= totalLength else { break }
                sliceData.append(startCode)
                rawPtr.advanced(by: offset).withMemoryRebound(to: UInt8.self, capacity: nalLen) { bytes in
                    sliceData.append(bytes, count: nalLen)
                }
                offset += nalLen
            }

            let finalParamData = paramData
            let finalSliceData = sliceData
            if !finalParamData.isEmpty && !finalSliceData.isEmpty {
                captured.withLock {
                    $0 = EncodedH264KeyFrame(parameterSets: finalParamData, idrSlice: finalSliceData)
                }
            }
        }
        guard encodeStatus == noErr else {
            throw XCTSkip("H.264 encode failed (\(encodeStatus))")
        }
        VTCompressionSessionCompleteFrames(compressionSession, untilPresentationTimeStamp: .invalid)

        guard let result = captured.withLock({ $0 }) else {
            throw XCTSkip("H.264 encoder produced no sample buffer")
        }
        return result
    }
}
