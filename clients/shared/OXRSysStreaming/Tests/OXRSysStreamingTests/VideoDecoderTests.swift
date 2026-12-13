// SPDX-License-Identifier: MPL-2.0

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

    func testDeinitInvalidatesCleanly() {
        var decoder: VideoDecoder? = VideoDecoder()
        decoder?.recordAsyncDecodeError(status: kVTVideoDecoderBadDataErr)
        XCTAssertEqual(decoder?.totalDecodeErrors, 1)
        decoder = nil
        XCTAssertNil(decoder)
    }
}
